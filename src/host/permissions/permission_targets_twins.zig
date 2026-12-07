//! Twins of the engine tests whose result depends on how the host resolves
//! a call's paths on disk: a symlink, a missing or deleted target, a file
//! made during the batch, a canonical path, the folder whose rules a call
//! brings (D93), the grants a file change's targets bind, or the identity an
//! image is read under. Each runs the engine through `lib.zig` with the host's real
//! resolver filled in, where the libfx test it names runs the engine tests'
//! fake (`src/libfx/agent/runtime/tests/fake_disk.zig`). The list of engine
//! tests, twinned or not and why, is in the L18c-2 map of the libfx plan.

const std = @import("std");
const builtin = @import("builtin");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;
const io_mod = @import("shared").io;
const builtin_context = @import("../../builtins/context.zig");
const permission_targets = @import("permission_targets.zig");
const file_mutation_contract = lib.file_mutation_contract;
const tool_admission = @import("../tools/tool_admission.zig");

const tool_preparation = lib.tool_preparation;
const tool_dispatch = lib.tool_dispatch;
const context_contract = lib.workspace.context_contract;
const test_support = lib.agent_test_support;
const context_fixtures = test_support.context_fixtures;

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;
const CandidateKind = tool_preparation.CandidateKind;
const TerminalKind = tool_preparation.TerminalKind;
const Config = tool_preparation.Config;
const OrdinaryTargetFreshness = tool_preparation.OrdinaryTargetFreshness;
const prepareReadyCall = tool_preparation.prepareReadyCall;
const ordinaryApplicableTargetsFresh = tool_preparation.ordinaryApplicableTargetsFresh;
const ordinaryApplicableTargetFreshnessInScope = tool_preparation.ordinaryApplicableTargetFreshnessInScope;
const lateResolvedApplicableTargets = tool_preparation.lateResolvedApplicableTargets;

const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const PromptFixture = test_support.PromptFixture;
const runFakePrompt = test_support.runFakePrompt;
const toolCall = test_support.toolCall;
const expectBodyContains = test_support.expectBodyContains;
const expectBodyContainsInOrder = test_support.expectBodyContainsInOrder;
const expectBodyNotContains = test_support.expectBodyNotContains;
const CreatedFileScopedContext = context_fixtures.CreatedFileScopedContext;
const EmptyApplicableContext = context_fixtures.EmptyApplicableContext;
const FreshnessApplicableContext = context_fixtures.FreshnessApplicableContext;
const expectReminderOnLastToolResult = context_fixtures.expectReminderOnLastToolResult;
const expectRulesOnLastToolResult = context_fixtures.expectRulesOnLastToolResult;
const expectSameInstructions = context_fixtures.expectSameInstructions;
const lifecycleCallId = context_fixtures.lifecycleCallId;
const expectGrantListsEqual = context_fixtures.expectGrantListsEqual;
const visionApproval = context_fixtures.visionApproval;
const VisionAgentToolRuntime = test_support.VisionAgentToolRuntime;

/// Fills the fake host with the host's own resolution of paths on disk: a
/// call's paths, a file change's targets, and a file's identity.
fn useHostDisk(deps: *FakeAgentRuntimeDeps) void {
    deps.call_target_resolver = permission_targets.resolveCallTargets;
    deps.file_mutation_evaluator = hostEvaluateFileMutation;
    deps.file_identity = hostFileIdentity;
    deps.file_mutation_preparer = tool_admission.prepareFileMutation;
}

fn hostFileIdentity(handle: std.Io.File.Handle, stat: std.Io.File.Stat) anyerror!file_mutation_contract.FileIdentity {
    return permission_targets.fileIdentityOf(handle, stat);
}

fn hostEvaluateFileMutation(
    arena: Allocator,
    root: []const u8,
    input: file_mutation_contract.FileMutationInput,
    permission_mode: types.PermissionMode,
    local_grants: []const types.PermissionGrant,
) anyerror!file_mutation_contract.FileTargetPolicyResult {
    return permission_targets.evaluateFileMutationTargets(arena, root, input, permission_mode, .{}, &.{}, local_grants);
}

const host_resolver_ctx: u8 = 0;

/// The host's preparation of a typed file change, as every host fills
/// `Socket.prepare_file_mutation`.
fn hostPreparer() tool_preparation.FileMutationPreparer {
    return .{ .ctx = @ptrCast(@constCast(&host_resolver_ctx)), .prepare = tool_admission.prepareFileMutation };
}

/// The host's real resolver, as every host fills `Socket.resolve_call_targets`.
fn hostResolver() tool_preparation.TargetResolver {
    return .{ .ctx = @ptrCast(@constCast(&host_resolver_ctx)), .resolve = permission_targets.resolveCallTargets };
}

fn testNoClassification(_: ?*anyopaque, _: Allocator, _: ToolCall) anyerror!?tool_preparation.CallbackTerminal {
    return null;
}

const test_classifiers: tool_preparation.Classifiers = .{
    .idempotent = testNoClassification,
    .validation = testNoClassification,
    .availability = testNoClassification,
};

fn freeApplicableTargets(alloc: Allocator, targets: []context_contract.ApplicableTarget) void {
    for (targets) |target| alloc.free(@constCast(target.path));
    if (targets.len > 0) alloc.free(targets);
}

test "real resolver twin of tool_preparation.zig: a write to the hooks trust file is a terminal whose owner frees its text" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);
    try tmp.dir.createDirPath(std.testing.io, ".fx");
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    try env.put("HOME", home);
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    const tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    const registry = tool_dispatch.Registry{ .tools = &tools };
    var result = try prepareReadyCall(alloc, .{
        .id = "trust",
        .name = "write_file",
        .arguments_json = "{\"path\":\".fx/hooks-trust.json\",\"content\":\"{}\"}",
    }, .{ .tool_registry = registry, .workspace_root = home, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer result.deinit(alloc);
    switch (result) {
        .terminal => |terminal| {
            try std.testing.expectEqual(TerminalKind.file_mutation_failure, terminal.kind);
            try std.testing.expectEqualStrings(
                "the hooks trust file changes only through fx hook trust",
                terminal.model_output.?,
            );
        },
        .candidate => return error.TestExpectedTerminal,
    }
}

test "real resolver twin of tool_preparation.zig: registered candidates expose only authoritative canonical targets" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/build/pkg");
    try tmp.dir.createDirPath(std.testing.io, "workspace/segment::scope");
    {
        var file = try tmp.dir.createFile(std.testing.io, "workspace/build/pkg/existing.txt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "old contents");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const existing_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/build/pkg/existing.txt");
    defer alloc.free(existing_path);
    const build_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/build");
    defer alloc.free(build_path);
    const delimiter_cwd_path = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace/segment::scope",
    );
    defer alloc.free(delimiter_cwd_path);
    const new_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "build/pkg/new.txt" });
    defer alloc.free(new_path);
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.read_file,
        builtin_tools.write_file,
        builtin_tools.edit_file,
        builtin_tools.shell,
    };
    const registry = tool_dispatch.Registry{ .tools = &tools };

    var read = try prepareReadyCall(alloc, .{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"build/pkg/existing.txt\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer read.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), read.candidate.applicable_targets.len);
    try std.testing.expectEqual(context_contract.TargetKind.file, read.candidate.applicable_targets[0].kind);
    try std.testing.expectEqualStrings(existing_path, read.candidate.applicable_targets[0].path);

    var missing = try prepareReadyCall(alloc, .{
        .id = "missing",
        .name = "read_file",
        .arguments_json = "{\"path\":\"build/pkg/missing.txt\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer missing.deinit(alloc);
    try std.testing.expectEqual(
        CandidateKind.legacy_target_resolution,
        missing.candidate.kind,
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        missing.candidate.applicable_targets.len,
    );
    try std.testing.expect(try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "missing", .name = "read_file", .arguments_json = "{\"path\":\"build/pkg/missing.txt\"}" },
        registry,
        hostResolver(),
        workspace,
        &missing.candidate,
    ));

    var command = try prepareReadyCall(alloc, .{
        .id = "command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"cat unrelated/AGENTS.md\",\"cwd\":\"build\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer command.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), command.candidate.applicable_targets.len);
    try std.testing.expectEqual(context_contract.TargetKind.directory, command.candidate.applicable_targets[0].kind);
    try std.testing.expectEqualStrings(build_path, command.candidate.applicable_targets[0].path);

    var delimiter_command = try prepareReadyCall(alloc, .{
        .id = "delimiter-command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"cwd\":\"segment::scope\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer delimiter_command.deinit(alloc);
    try std.testing.expectEqual(
        @as(usize, 1),
        delimiter_command.candidate.applicable_targets.len,
    );
    try std.testing.expectEqual(
        context_contract.TargetKind.directory,
        delimiter_command.candidate.applicable_targets[0].kind,
    );
    try std.testing.expectEqualStrings(
        delimiter_cwd_path,
        delimiter_command.candidate.applicable_targets[0].path,
    );

    var write = try prepareReadyCall(alloc, .{
        .id = "write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"build/pkg/new.txt\",\"content\":\"new contents\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer write.deinit(alloc);
    try std.testing.expectEqualStrings(new_path, write.candidate.applicable_targets[0].path);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(std.testing.io, new_path, .{}));

    var edit = try prepareReadyCall(alloc, .{
        .id = "edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"build/pkg/existing.txt\",\"old_string\":\"old\",\"new_string\":\"new\"}",
    }, .{ .tool_registry = registry, .workspace_root = workspace, .target_resolver = hostResolver(), .file_mutation_preparer = hostPreparer(), .classifiers = test_classifiers });
    defer edit.deinit(alloc);
    try std.testing.expectEqualStrings(existing_path, edit.candidate.applicable_targets[0].path);
    var unchanged_file = try std.Io.Dir.openFileAbsolute(std.testing.io, existing_path, .{});
    defer unchanged_file.close(std.testing.io);
    const unchanged = try io_mod.readFileToEnd(alloc, &unchanged_file, 1024);
    defer alloc.free(unchanged);
    try std.testing.expectEqualStrings("old contents", unchanged);
}

test "real resolver twin of tool_preparation.zig: ordinary applicable target freshness detects retarget and resolution failure" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/old");
    try tmp.dir.createDirPath(std.testing.io, "workspace/new");
    {
        var old_file = try tmp.dir.createFile(std.testing.io, "workspace/old/input.txt", .{});
        defer old_file.close(std.testing.io);
        try old_file.writeStreamingAll(std.testing.io, "old");
        var new_file = try tmp.dir.createFile(std.testing.io, "workspace/new/input.txt", .{});
        defer new_file.close(std.testing.io);
        try new_file.writeStreamingAll(std.testing.io, "new");
    }
    try tmp.dir.symLink(std.testing.io, "old", "workspace/link", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const tools = [_]tool_dispatch.Tool{
        builtin_tools.read_file,
        builtin_tools.shell,
    };
    const config: Config = .{
        .tool_registry = .{ .tools = &tools },
        .workspace_root = workspace,
        .target_resolver = hostResolver(),
        .file_mutation_preparer = hostPreparer(),
        .classifiers = test_classifiers,
    };

    var read = try prepareReadyCall(alloc, .{
        .id = "read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"link/input.txt\"}",
    }, config);
    defer read.deinit(alloc);
    var command = try prepareReadyCall(alloc, .{
        .id = "command",
        .name = "shell",
        .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"cwd\":\"link\"}",
    }, config);
    defer command.deinit(alloc);
    try std.testing.expect(try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"link/input.txt\"}" },
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &read.candidate,
    ));
    try std.testing.expect(try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "command", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"cwd\":\"link\"}" },
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &command.candidate,
    ));
    try tmp.dir.deleteFile(std.testing.io, "workspace/link");
    try tmp.dir.symLink(std.testing.io, "new", "workspace/link", .{ .is_directory = true });
    try std.testing.expectEqual(
        OrdinaryTargetFreshness.target_changed,
        try ordinaryApplicableTargetFreshnessInScope(
            alloc,
            .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"link/input.txt\"}" },
            config.tool_registry,
            hostResolver(),
            config.workspace_root,
            null,
            &read.candidate,
        ),
    );
    try std.testing.expect(!try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"link/input.txt\"}" },
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &read.candidate,
    ));
    try std.testing.expect(!try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "command", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"pwd\",\"cwd\":\"link\"}" },
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &command.candidate,
    ));
    var missing = try prepareReadyCall(alloc, .{
        .id = "missing",
        .name = "read_file",
        .arguments_json = "{\"path\":\"new/input.txt\"}",
    }, config);
    defer missing.deinit(alloc);
    try tmp.dir.deleteFile(std.testing.io, "workspace/new/input.txt");
    try std.testing.expectEqual(
        OrdinaryTargetFreshness.target_unavailable,
        try ordinaryApplicableTargetFreshnessInScope(
            alloc,
            .{ .id = "missing", .name = "read_file", .arguments_json = "{\"path\":\"new/input.txt\"}" },
            config.tool_registry,
            hostResolver(),
            config.workspace_root,
            null,
            &missing.candidate,
        ),
    );
    try std.testing.expect(!try ordinaryApplicableTargetsFresh(
        alloc,
        .{ .id = "missing", .name = "read_file", .arguments_json = "{\"path\":\"new/input.txt\"}" },
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &missing.candidate,
    ));
    try tmp.dir.deleteFile(std.testing.io, "workspace/link");
    var replaced_link = try tmp.dir.createFile(std.testing.io, "workspace/link", .{});
    replaced_link.close(std.testing.io);
    try std.testing.expectEqual(
        OrdinaryTargetFreshness.target_unavailable,
        try ordinaryApplicableTargetFreshnessInScope(
            alloc,
            .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"link/input.txt\"}" },
            config.tool_registry,
            hostResolver(),
            config.workspace_root,
            null,
            &read.candidate,
        ),
    );
}

test "real resolver twin of tool_preparation.zig: legacy ordinary applicable target freshness detects newly resolvable scope" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const tools = [_]tool_dispatch.Tool{builtin_tools.read_file};
    const config: Config = .{
        .tool_registry = .{ .tools = &tools },
        .workspace_root = workspace,
        .target_resolver = hostResolver(),
        .file_mutation_preparer = hostPreparer(),
        .classifiers = test_classifiers,
    };
    const call: ToolCall = .{
        .id = "missing",
        .name = "read_file",
        .arguments_json = "{\"path\":\"nested/later.txt\"}",
    };

    var missing = try prepareReadyCall(alloc, call, config);
    defer missing.deinit(alloc);
    try std.testing.expectEqual(
        CandidateKind.legacy_target_resolution,
        missing.candidate.kind,
    );
    try std.testing.expect(try ordinaryApplicableTargetsFresh(
        alloc,
        call,
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &missing.candidate,
    ));

    var file = try tmp.dir.createFile(std.testing.io, "workspace/nested/later.txt", .{});
    file.close(std.testing.io);
    try std.testing.expect(!try ordinaryApplicableTargetsFresh(
        alloc,
        call,
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        &missing.candidate,
    ));
}

test "real resolver twin of tool_preparation.zig: late resolved applicable targets return a file created after preparation" {
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const tools = [_]tool_dispatch.Tool{builtin_tools.read_file};
    const config: Config = .{
        .tool_registry = .{ .tools = &tools },
        .workspace_root = workspace,
        .target_resolver = hostResolver(),
        .file_mutation_preparer = hostPreparer(),
        .classifiers = test_classifiers,
    };
    const call: ToolCall = .{
        .id = "late",
        .name = "read_file",
        .arguments_json = "{\"path\":\"made.txt\"}",
    };

    var missing = try prepareReadyCall(alloc, call, config);
    defer missing.deinit(alloc);
    try std.testing.expectEqual(
        CandidateKind.legacy_target_resolution,
        missing.candidate.kind,
    );

    // The file is still missing, so the call still does not resolve.
    try std.testing.expect(try lateResolvedApplicableTargets(
        alloc,
        call,
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        null,
        &missing.candidate,
    ) == null);

    var file = try tmp.dir.createFile(std.testing.io, "workspace/made.txt", .{});
    file.close(std.testing.io);
    const made_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/made.txt");
    defer alloc.free(made_path);

    const targets = (try lateResolvedApplicableTargets(
        alloc,
        call,
        config.tool_registry,
        hostResolver(),
        config.workspace_root,
        null,
        &missing.candidate,
    )).?;
    defer freeApplicableTargets(alloc, targets);
    try std.testing.expectEqual(@as(usize, 1), targets.len);
    try std.testing.expectEqual(context_contract.TargetKind.file, targets[0].kind);
    try std.testing.expectEqualStrings(made_path, targets[0].path);
}

test "real resolver twin of tool_flow.zig: a tool's notice follows the rules its step delivered, and the next turn extends the request (D93)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/AGENTS.md", .data = "NOTE_SCOPE_RULE" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/a.txt", .data = "a" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/b.txt", .data = "b" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/plain.txt", .data = "p" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };

    // A step's notes come before its steering at the boundary, so the notice
    // comes after the rules whichever call raises which.
    const Case = struct {
        name: []const u8,
        first_path: []const u8,
        second_path: []const u8,
        notice_on_second: bool,
        feedback: []const []const u8 = &.{},
    };
    const cases = [_]Case{
        .{ .name = "rules from the first call, notice from the second", .first_path = "nested/a.txt", .second_path = "plain.txt", .notice_on_second = true },
        .{ .name = "notice from the first call, rules from the second", .first_path = "plain.txt", .second_path = "nested/b.txt", .notice_on_second = false },
        .{ .name = "rules and notice from one call", .first_path = "nested/a.txt", .second_path = "plain.txt", .notice_on_second = false },
        .{ .name = "with permission feedback on the second call", .first_path = "nested/a.txt", .second_path = "plain.txt", .notice_on_second = true, .feedback = &.{ "", "typed feedback" } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var arena_state = std.heap.ArenaAllocator.init(alloc);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const calls = [_]ToolCall{
            toolCall("call_first", "read_file", try arena.print("{{\"path\":\"{s}\"}}", .{case.first_path})),
            toolCall("call_second", "read_file", try arena.print("{{\"path\":\"{s}\"}}", .{case.second_path})),
        };
        const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "Done" } };
        const notice = "notice from a tool";
        const plans = [_]test_support.FakeExecPlan{
            .{ .result = .{ .model_output = "first output", .system_notice = if (!case.notice_on_second) notice else null } },
            .{ .result = .{ .model_output = "second output", .system_notice = if (case.notice_on_second) notice else null } },
        };
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.model = @constCast("anthropic/claude-sonnet-5.5");
        job.permission_mode = .auto;

        var gateway = FakeGateway.init(alloc, &completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        useHostDisk(&hooks);
        defer hooks.deinit();
        hooks.context_enabled = true;
        hooks.context_registry = registry;
        hooks.exec_plans = &plans;
        hooks.permission_feedback = case.feedback;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        // The request sends the results, the rules the step delivered, then
        // the notice.
        try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
        try expectBodyContainsInOrder(&gateway, 1, &.{ "first output", "second output", "NOTE_SCOPE_RULE", notice });
        const saved = hooks.history_turns.items[0].assistant.execution;
        try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
        try std.testing.expectEqual(@as(usize, 1), saved.steering.len);

        // The next turn's request opens with that whole request.
        var next_gateway = FakeGateway.init(alloc, &.{.{ .content = "Second answer" }});
        defer next_gateway.deinit();
        var next_hooks = FakeAgentRuntimeDeps.init(alloc);
        useHostDisk(&next_hooks);
        defer next_hooks.deinit();
        next_hooks.context_enabled = true;
        next_hooks.context_registry = registry;
        var next_job = fixture.job();
        next_job.model = job.model;
        next_job.permission_mode = .auto;
        next_job.prompt = @constCast("second prompt");
        next_job.history = hooks.history_turns.items;
        try runFakePrompt(&next_gateway, &next_hooks, fixture.config(), next_job);
        try test_support.expectPromptExtends(gateway.request_bodies.items[1], next_gateway.request_bodies.items[0]);
    }
}

test "real resolver twin of tool_flow.zig: a step that ends on a repeated failure joins its notes and notice before the steering it takes, and the next turn extends the request (D93)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/AGENTS.md", .data = "NOTE_SCOPE_RULE" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/a.txt", .data = "a" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };
    const notice = "notice from a tool";

    // The last step of each case reads a file in a folder with its own rules,
    // which raises a notice, and ends the turn on a repeated failure unless
    // the user steers it on. The steering is taken at the step's end, after
    // the boundaries at the top of each step. Repeated malformed arguments
    // is the third such end, but a step of only malformed calls reaches no
    // folder and runs no tool, so it holds neither a note nor a notice.
    const failing = [_]ToolCall{toolCall("shell_failing", "shell", "{\"command\":\"false\"}")};
    const failing_and_read = [_]ToolCall{
        toolCall("shell_failing_last", "shell", "{\"command\":\"false\"}"),
        toolCall("read_nested", "read_file", "{\"path\":\"nested/a.txt\"}"),
    };
    const shell_completions = [_]FakeCompletion{
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing },
        .{ .tool_calls = &failing_and_read },
        .{ .content = "Done" },
    };
    const shell_plans = [_]test_support.FakeExecPlan{
        .{ .result = .{ .model_output = "shell failed", .status = .failure } },
        .{ .result = .{ .model_output = "shell failed", .status = .failure } },
        .{ .result = .{ .model_output = "shell failed", .status = .failure } },
        .{ .result = .{ .model_output = "read output", .system_notice = notice } },
    };
    const invalid_output = "{\"error\":{\"code\":\"invalid_shell_request\",\"executed\":false,\"problems\":[\"missing field\"]}}";
    const invalid = [_]ToolCall{toolCall("shell_invalid", "shell", "{\"command\":\"\"}")};
    const invalid_and_read = [_]ToolCall{
        // Other arguments, so the result does not carry the note for a call
        // that failed before, and the two results are the same text.
        toolCall("shell_invalid_last", "shell", "{\"command\":\" \"}"),
        toolCall("read_nested", "read_file", "{\"path\":\"nested/a.txt\"}"),
    };
    const validation_completions = [_]FakeCompletion{
        .{ .tool_calls = &invalid },
        .{ .tool_calls = &invalid_and_read },
        .{ .content = "Done" },
    };
    // The shell calls fail the registered tool's own validation and never
    // run, so only the read has a plan.
    const validation_plans = [_]test_support.FakeExecPlan{
        .{ .result = .{ .model_output = "read output", .system_notice = notice } },
    };
    const validation_results = [_]?[]const u8{ invalid_output, invalid_output };
    const Case = struct {
        name: []const u8,
        completions: []const FakeCompletion,
        plans: []const test_support.FakeExecPlan,
        validation_results: []const ?[]const u8 = &.{},
        steering_take_at: usize,
    };
    const cases = [_]Case{
        .{ .name = "the same shell call fails in three steps", .completions = &shell_completions, .plans = &shell_plans, .steering_take_at = 4 },
        .{ .name = "the same shell validation error comes twice", .completions = &validation_completions, .plans = &validation_plans, .validation_results = &validation_results, .steering_take_at = 3 },
    };
    for (cases) |case| {
        errdefer std.debug.print("case: {s}\n", .{case.name});
        var fixture = PromptFixture{ .workspace_root = workspace };
        var job = fixture.job();
        job.model = @constCast("anthropic/claude-sonnet-5.5");
        job.permission_mode = .auto;

        var gateway = FakeGateway.init(alloc, case.completions);
        defer gateway.deinit();
        var hooks = FakeAgentRuntimeDeps.init(alloc);
        useHostDisk(&hooks);
        defer hooks.deinit();
        hooks.context_enabled = true;
        hooks.context_registry = registry;
        hooks.exec_plans = case.plans;
        hooks.validation_results = case.validation_results;
        hooks.steering_messages = &.{"typed steering text"};
        hooks.steering_take_at = case.steering_take_at;
        try runFakePrompt(&gateway, &hooks, fixture.config(), job);

        // The request after the last step sends its results, the rules its
        // read reached, the notice, then the steering.
        try std.testing.expectEqual(case.completions.len, gateway.request_bodies.items.len);
        const last = gateway.request_bodies.items.len - 1;
        try expectBodyContainsInOrder(&gateway, last, &.{ "read output", "NOTE_SCOPE_RULE", notice, "typed steering text" });

        // The next turn's request opens with that whole request.
        var next_gateway = FakeGateway.init(alloc, &.{.{ .content = "Second answer" }});
        defer next_gateway.deinit();
        var next_hooks = FakeAgentRuntimeDeps.init(alloc);
        useHostDisk(&next_hooks);
        defer next_hooks.deinit();
        next_hooks.context_enabled = true;
        next_hooks.context_registry = registry;
        var next_job = fixture.job();
        next_job.model = job.model;
        next_job.permission_mode = .auto;
        next_job.prompt = @constCast("second prompt");
        next_job.history = hooks.history_turns.items;
        try runFakePrompt(&next_gateway, &next_hooks, fixture.config(), next_job);
        try test_support.expectPromptExtends(gateway.request_bodies.items[last], next_gateway.request_bodies.items[0]);
    }
}

test "real resolver twin of tool_flow.zig: rules a tool call reaches ride on the step's tool result and stay out of the instructions, for every model (D93)" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/AGENTS.md", .data = "NOTE_SCOPE_RULE" });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const rules_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "nested", "AGENTS.md" });
    defer alloc.free(rules_path);
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };
    const calls = [_]ToolCall{toolCall("note_glob", "glob_files", "{\"pattern\":\"*\",\"path\":\"nested\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "Final" } };
    var fixture = PromptFixture{ .workspace_root = workspace };

    // Turn 1: the rules end the step's tool result; the instructions stay as
    // the first request sent them.
    var first_gateway = FakeGateway.init(alloc, &completions);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&first_hooks);
    defer first_hooks.deinit();
    first_hooks.context_enabled = true;
    first_hooks.context_registry = registry;
    var job = fixture.job();
    job.model = @constCast("anthropic/claude-sonnet-5.5");
    job.permission_mode = .auto;
    try runFakePrompt(&first_gateway, &first_hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), first_gateway.request_bodies.items.len);
    try expectBodyNotContains(&first_gateway, 0, "NOTE_SCOPE_RULE");
    try expectRulesOnLastToolResult(alloc, first_gateway.request_bodies.items[1], "NOTE_SCOPE_RULE");
    try expectSameInstructions(alloc, first_gateway.request_bodies.items[0], first_gateway.request_bodies.items[1]);
    // The saved turn keeps the note at its boundary, with the file it delivered.
    try std.testing.expectEqual(@as(usize, 1), first_hooks.history_turns.items.len);
    const saved = first_hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes.len);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 1), saved.context_notes[0].sources.len);
    try std.testing.expectEqualStrings(rules_path, saved.context_notes[0].sources[0].path);
    try std.testing.expect(saved.context_notes[0].sources[0].stamp != 0);
    // The note is only the rules; the instructions say how such a block works.
    try std.testing.expect(std.mem.startsWith(u8, saved.context_notes[0].text, "<scoped-rules from=\""));

    // Turn 2: the instructions do not rebuild the rules from the saved call,
    // and a call that reaches the folder again does not deliver them again:
    // its tool result ends with a reminder line instead. A later step that
    // reaches the folder from another directory gets no second line.
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested/deeper");
    const again = [_]ToolCall{toolCall("note_glob_again", "glob_files", "{\"pattern\":\"*\",\"path\":\"nested\"}")};
    const deeper = [_]ToolCall{toolCall("note_glob_deeper", "glob_files", "{\"pattern\":\"*\",\"path\":\"nested/deeper\"}")};
    const second_completions = [_]FakeCompletion{ .{ .tool_calls = &again }, .{ .tool_calls = &deeper }, .{ .content = "Final" } };
    var second_gateway = FakeGateway.init(alloc, &second_completions);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&second_hooks);
    defer second_hooks.deinit();
    second_hooks.context_enabled = true;
    second_hooks.context_registry = registry;
    job.history = first_hooks.history_turns.items;
    try runFakePrompt(&second_gateway, &second_hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 3), second_gateway.request_bodies.items.len);
    for (second_gateway.request_bodies.items) |body| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "NOTE_SCOPE_RULE"));
    }
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, second_gateway.request_bodies.items[0], "<scoped-rules-reminder"));
    try expectReminderOnLastToolResult(alloc, second_gateway.request_bodies.items[1], "nested/AGENTS.md", "nested");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, second_gateway.request_bodies.items[2], "<scoped-rules-reminder"));
    try expectSameInstructions(alloc, first_gateway.request_bodies.items[0], second_gateway.request_bodies.items[0]);
    try expectSameInstructions(alloc, first_gateway.request_bodies.items[0], second_gateway.request_bodies.items[2]);
    // The reminder is saved at its boundary without sources, so it never
    // counts as delivering the file.
    const second_saved = second_hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), second_saved.context_notes.len);
    try std.testing.expectEqual(@as(usize, 1), second_saved.context_notes[0].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 0), second_saved.context_notes[0].sources.len);
    try std.testing.expect(std.mem.startsWith(u8, second_saved.context_notes[0].text, "<scoped-rules-reminder from=\"nested/AGENTS.md\" scope=\"nested\">"));

    // Turn 3: after the file changes, the next call that reaches it delivers
    // the current rules in a new note that replaces the earlier copy.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/AGENTS.md", .data = "NOTE_SCOPE_RULE_EDITED" });
    var both_turns: std.ArrayList(types.HistoryTurn) = .empty;
    defer both_turns.deinit(alloc);
    try both_turns.appendSlice(alloc, first_hooks.history_turns.items);
    try both_turns.appendSlice(alloc, second_hooks.history_turns.items);
    // Its second step reaches the folder again: rules this turn delivered
    // get no reminder.
    const deeper_again = [_]ToolCall{toolCall("note_glob_deeper_again", "glob_files", "{\"pattern\":\"*\",\"path\":\"nested/deeper\"}")};
    const third_completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .tool_calls = &deeper_again }, .{ .content = "Final" } };
    var third_gateway = FakeGateway.init(alloc, &third_completions);
    defer third_gateway.deinit();
    var third_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&third_hooks);
    defer third_hooks.deinit();
    third_hooks.context_enabled = true;
    third_hooks.context_registry = registry;
    job.history = both_turns.items;
    try runFakePrompt(&third_gateway, &third_hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 3), third_gateway.request_bodies.items.len);
    try expectBodyNotContains(&third_gateway, 0, "NOTE_SCOPE_RULE_EDITED");
    // The saved reminder rides on the same tool result again; the changed
    // file is delivered in full, with no reminder for its old copy.
    for (third_gateway.request_bodies.items) |body| {
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, body, "<scoped-rules-reminder"));
    }
    try expectRulesOnLastToolResult(alloc, third_gateway.request_bodies.items[1], "NOTE_SCOPE_RULE_EDITED");
    try expectRulesOnLastToolResult(alloc, third_gateway.request_bodies.items[1], "The rules below replace the earlier copy from the same file.");
    try expectSameInstructions(alloc, first_gateway.request_bodies.items[0], third_gateway.request_bodies.items[1]);

    // A model no live probe covered gets the rules the same way.
    var plain_gateway = FakeGateway.init(alloc, &completions);
    defer plain_gateway.deinit();
    var plain_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&plain_hooks);
    defer plain_hooks.deinit();
    plain_hooks.context_enabled = true;
    plain_hooks.context_registry = registry;
    var plain_job = fixture.job();
    plain_job.model = @constCast("meta/llama-4-maverick");
    plain_job.permission_mode = .auto;
    try runFakePrompt(&plain_gateway, &plain_hooks, fixture.config(), plain_job);
    try std.testing.expectEqual(@as(usize, 2), plain_gateway.request_bodies.items.len);
    try expectRulesOnLastToolResult(alloc, plain_gateway.request_bodies.items[1], "NOTE_SCOPE_RULE");
    try expectSameInstructions(alloc, plain_gateway.request_bodies.items[0], plain_gateway.request_bodies.items[1]);
    try std.testing.expectEqual(@as(usize, 1), plain_hooks.history_turns.items[0].assistant.execution.context_notes.len);
}

test "real resolver twin of tool_flow.zig: modern directory glob executes while nested project instructions load" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    {
        var rules = try tmp.dir.createFile(
            std.testing.io,
            "workspace/nested/AGENTS.md",
            .{},
        );
        defer rules.close(std.testing.io);
        try rules.writeStreamingAll(
            std.testing.io,
            "MODERN_DIRECTORY_SCOPE_RULE",
        );
    }
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);

    const first_calls = [_]ToolCall{toolCall(
        "inspect_directory_a",
        "glob_files",
        "{\"pattern\":\"*\",\"path\":\"nested\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = .{ .default_provider = builtin_context.provider };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyNotContains(&gateway, 0, "MODERN_DIRECTORY_SCOPE_RULE");
    try expectBodyContains(&gateway, 1, "MODERN_DIRECTORY_SCOPE_RULE");
    try expectBodyNotContains(&gateway, 1, types.context_deferred_tool_result_output);
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings(
        "inspect_directory_a",
        hooks.permission_call_ids.items[0],
    );
    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try std.testing.expectEqualStrings(
        "inspect_directory_a",
        hooks.executed_call_ids.items[0],
    );
}

test "real resolver twin of tool_flow.zig: an edit to the file a symlinked AGENTS.md names is delivered on a later turn (D93)" {
    if (comptime @import("builtin").target.os.tag == .windows) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/CLAUDE.md", .data = "LINKED_RULE_V1" });
    tmp.dir.symLink(std.testing.io, "CLAUDE.md", "workspace/nested/AGENTS.md", .{ .is_directory = false }) catch |err| {
        if (err == error.AccessDenied or err == error.FileSystem) return error.SkipZigTest;
        return err;
    };
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const registry = context_contract.Registry{ .default_provider = builtin_context.provider };
    const calls = [_]ToolCall{toolCall("link_glob", "glob_files", "{\"pattern\":\"*\",\"path\":\"nested\"}")};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "Final" } };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.model = @constCast("anthropic/claude-sonnet-5.5");
    job.permission_mode = .auto;

    var first_gateway = FakeGateway.init(alloc, &completions);
    defer first_gateway.deinit();
    var first_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&first_hooks);
    defer first_hooks.deinit();
    first_hooks.context_enabled = true;
    first_hooks.context_registry = registry;
    try runFakePrompt(&first_gateway, &first_hooks, fixture.config(), job);
    try expectRulesOnLastToolResult(alloc, first_gateway.request_bodies.items[1], "LINKED_RULE_V1");

    // The link stays as it was; only the file it names changes.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/nested/CLAUDE.md", .data = "LINKED_RULE_V2" });
    var second_gateway = FakeGateway.init(alloc, &completions);
    defer second_gateway.deinit();
    var second_hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&second_hooks);
    defer second_hooks.deinit();
    second_hooks.context_enabled = true;
    second_hooks.context_registry = registry;
    job.history = first_hooks.history_turns.items;
    try runFakePrompt(&second_gateway, &second_hooks, fixture.config(), job);
    try std.testing.expectEqual(@as(usize, 2), second_gateway.request_bodies.items.len);
    try expectRulesOnLastToolResult(alloc, second_gateway.request_bodies.items[1], "LINKED_RULE_V2");
    try expectRulesOnLastToolResult(alloc, second_gateway.request_bodies.items[1], "The rules below replace the earlier copy from the same file.");
    try std.testing.expectEqual(@as(usize, 0), std.mem.count(u8, second_gateway.request_bodies.items[1], "<scoped-rules-reminder"));
}

test "real resolver twin of tool_flow.zig: modern context delta does not defer unrelated effectful call" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/nested");
    {
        var rules = try tmp.dir.createFile(
            std.testing.io,
            "workspace/nested/AGENTS.md",
            .{},
        );
        defer rules.close(std.testing.io);
        try rules.writeStreamingAll(
            std.testing.io,
            "UNRELATED_NESTED_SCOPE_RULE",
        );
        var input = try tmp.dir.createFile(
            std.testing.io,
            "workspace/nested/input.txt",
            .{},
        );
        defer input.close(std.testing.io);
        try input.writeStreamingAll(std.testing.io, "unchanged");
    }
    const workspace = try io_mod.dirRealpathAlloc(
        alloc,
        tmp.dir,
        "workspace",
    );
    defer alloc.free(workspace);

    const calls = [_]ToolCall{
        toolCall(
            "nested_read",
            "read_file",
            "{\"path\":\"nested/input.txt\"}",
        ),
        toolCall(
            "root_create",
            "shell",
            "{\"action\":\"run\",\"command\":\"mkdir -p root-output\"}",
        ),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = .{ .default_provider = builtin_context.provider };
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "nested input" } },
        .{ .result = .{ .model_output = "root folder created" } },
    };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 1, "UNRELATED_NESTED_SCOPE_RULE");
    try expectBodyNotContains(
        &gateway,
        1,
        types.context_deferred_tool_result_output,
    );
    const expected_ids = [_][]const u8{ "nested_read", "root_create" };
    try std.testing.expectEqual(expected_ids.len, hooks.permission_call_ids.items.len);
    try std.testing.expectEqual(expected_ids.len, hooks.executed_call_ids.items.len);
    for (expected_ids, hooks.permission_call_ids.items, hooks.executed_call_ids.items) |expected, permission_id, execution_id| {
        try std.testing.expectEqualStrings(expected, permission_id);
        try std.testing.expectEqualStrings(expected, execution_id);
    }
}

test "real resolver twin of tool_flow.zig: same-batch missing target defers newly resolvable scope until reissue" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/new");
    {
        var file = try tmp.dir.createFile(std.testing.io, "workspace/new/secret.txt", .{});
        defer file.close(std.testing.io);
        try file.writeStreamingAll(std.testing.io, "new scope");
    }
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const new_target = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/new/secret.txt");
    defer alloc.free(new_target);
    const new_directory = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/new");
    defer alloc.free(new_directory);
    const link_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "link" });
    defer alloc.free(link_path);

    const first_calls = [_]ToolCall{
        toolCall("resolve_scope", "shell", "{\"action\":\"run\",\"command\":\"true\"}"),
        toolCall("initial_missing", "read_file", "{\"path\":\"link/secret.txt\"}"),
    };
    const scoped_reissue_calls = [_]ToolCall{
        toolCall("scoped_reissue", "read_file", "{\"path\":\"link/secret.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls, .streamed_tool_starts = &first_calls },
        .{ .tool_calls = &scoped_reissue_calls, .streamed_tool_starts = &scoped_reissue_calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = FreshnessApplicableContext.registry;
    hooks.swap_link_on_execute_name = "shell";
    hooks.swap_link_on_execute = link_path;
    hooks.swap_link_target_on_execute = new_directory;
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "scope resolved" } },
        .{ .result = .{ .model_output = "new scope access" } },
    };
    FreshnessApplicableContext.reset("", new_target);
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // The late-resolution probe asks the registry once more before the read is deferred.
    try std.testing.expectEqual(@as(usize, 3), FreshnessApplicableContext.select_calls);
    try std.testing.expect(!FreshnessApplicableContext.first_saw_new_target);
    try std.testing.expectEqual(@as(usize, 2), FreshnessApplicableContext.new_target_selects);
    try expectBodyNotContains(&gateway, 0, FreshnessApplicableContext.content);
    try expectBodyNotContains(&gateway, 1, FreshnessApplicableContext.content);
    try expectBodyContains(&gateway, 1, types.scoped_instructions_pending_tool_result_output);
    try expectBodyNotContains(&gateway, 1, types.context_deferred_tool_result_output);
    try expectBodyContains(&gateway, 2, FreshnessApplicableContext.content);
    const expected_ids = [_][]const u8{ "resolve_scope", "scoped_reissue" };
    try std.testing.expectEqual(expected_ids.len, hooks.permission_call_ids.items.len);
    try std.testing.expectEqual(expected_ids.len, hooks.executed_call_ids.items.len);
    for (expected_ids, hooks.permission_call_ids.items, hooks.executed_call_ids.items) |expected, permission_id, execution_id| {
        try std.testing.expectEqualStrings(expected, permission_id);
        try std.testing.expectEqualStrings(expected, execution_id);
    }

    var stale_terminal: usize = 0;
    var stale_authoritative: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        const call_id = lifecycleCallId(event) orelse continue;
        if (!std.mem.eql(u8, call_id, "initial_missing")) continue;
        switch (event) {
            .terminal => |terminal| {
                stale_terminal += 1;
                try std.testing.expectEqual(.denied, terminal.outcome.kind);
                try std.testing.expectEqualStrings("Not executed read_file", terminal.outcome.summary);
            },
            .authoritative_started => stale_authoritative += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), stale_terminal);
    try std.testing.expectEqual(@as(usize, 0), stale_authoritative);

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqualStrings("scope resolved", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(
        types.scoped_instructions_pending_tool_result_output,
        execution.tool_steps[0].tool_results[1].output,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        execution.tool_steps[0].tool_results[1].status,
    );
    try std.testing.expectEqualStrings("new scope access", execution.tool_steps[1].tool_results[0].output);
}

test "real resolver twin of tool_flow.zig: same-batch read of a file an earlier call created runs when no scoped instructions apply" {
    const alloc = std.testing.allocator;
    defer EmptyApplicableContext.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const made_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "made.txt" });
    defer alloc.free(made_path);

    const first_calls = [_]ToolCall{
        toolCall("make", "terminal", "{\"action\":\"exec\",\"command\":\"true\"}"),
        toolCall("read_made", "read_file", "{\"path\":\"made.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls, .streamed_tool_starts = &first_calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = EmptyApplicableContext.registry;
    hooks.create_file_on_execute_name = "terminal";
    hooks.create_file_on_execute_path = made_path;
    hooks.create_file_on_execute_content = "made-content";
    // The fake runtime does not run the tools: each result comes from
    // `exec_plans`, so the read's output is the plan text, not the file.
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "made" } },
        .{ .result = .{ .model_output = "made-content" } },
    };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.request_bodies.items.len);
    const expected_ids = [_][]const u8{ "make", "read_made" };
    try std.testing.expectEqual(expected_ids.len, hooks.executed_call_ids.items.len);
    for (expected_ids, hooks.executed_call_ids.items) |expected, execution_id| {
        try std.testing.expectEqualStrings(expected, execution_id);
    }
    // The read keeps its legacy preparation, so execution still runs the
    // availability check for it. The index matches `executed_call_ids`.
    try std.testing.expectEqual(
        expected_ids.len,
        hooks.execution_classification_complete.items.len,
    );
    try std.testing.expect(!hooks.execution_classification_complete.items[1]);
    // The terminal call has no applicable target, so the only registry query is the
    // late check of the created file.
    try std.testing.expectEqual(@as(usize, 1), EmptyApplicableContext.select_calls);
    try std.testing.expectEqual(@as(usize, 1), EmptyApplicableContext.last_target_count);
    try expectBodyNotContains(&gateway, 1, "Not executed");

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings("made", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings("made-content", execution.tool_steps[0].tool_results[1].output);
    try std.testing.expectEqual(
        types.PersistedToolStatus.success,
        execution.tool_steps[0].tool_results[1].status,
    );
}

test "real resolver twin of tool_flow.zig: same-batch read of a file an earlier call created stays deferred when scoped instructions apply" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const made_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "made.txt" });
    defer alloc.free(made_path);

    const first_calls = [_]ToolCall{
        toolCall("make", "terminal", "{\"action\":\"exec\",\"command\":\"true\"}"),
        toolCall("read_made", "read_file", "{\"path\":\"made.txt\"}"),
    };
    const reissue_calls = [_]ToolCall{
        toolCall("reissue", "read_file", "{\"path\":\"made.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls, .streamed_tool_starts = &first_calls },
        .{ .tool_calls = &reissue_calls, .streamed_tool_starts = &reissue_calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = CreatedFileScopedContext.registry;
    hooks.create_file_on_execute_name = "terminal";
    hooks.create_file_on_execute_path = made_path;
    hooks.create_file_on_execute_content = "made-content";
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "made" } },
        .{ .result = .{ .model_output = "made-content" } },
    };
    CreatedFileScopedContext.reset(made_path);
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    // The late check of the created file, then the reissue gate, which
    // delivers the rules. The terminal call has no applicable target, so the first
    // step has no gate query.
    try std.testing.expectEqual(@as(usize, 2), CreatedFileScopedContext.select_calls);
    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    const expected_ids = [_][]const u8{ "make", "reissue" };
    try std.testing.expectEqual(expected_ids.len, hooks.executed_call_ids.items.len);
    for (expected_ids, hooks.executed_call_ids.items) |expected, execution_id| {
        try std.testing.expectEqualStrings(expected, execution_id);
    }
    try std.testing.expectEqual(expected_ids.len, hooks.permission_call_ids.items.len);
    for (expected_ids, hooks.permission_call_ids.items) |expected, permission_id| {
        try std.testing.expectEqualStrings(expected, permission_id);
    }
    try expectBodyContains(&gateway, 1, types.scoped_instructions_pending_tool_result_output);
    try expectBodyNotContains(&gateway, 1, types.context_deferred_tool_result_output);
    try expectBodyNotContains(&gateway, 1, CreatedFileScopedContext.content);
    try expectBodyContains(&gateway, 2, CreatedFileScopedContext.content);

    var skipped_terminal: usize = 0;
    var skipped_authoritative: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        const call_id = lifecycleCallId(event) orelse continue;
        if (!std.mem.eql(u8, call_id, "read_made")) continue;
        switch (event) {
            .terminal => |terminal| {
                skipped_terminal += 1;
                try std.testing.expectEqual(.denied, terminal.outcome.kind);
                try std.testing.expectEqualStrings("Not executed read_file", terminal.outcome.summary);
            },
            .authoritative_started => skipped_authoritative += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), skipped_terminal);
    try std.testing.expectEqual(@as(usize, 0), skipped_authoritative);

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings("made", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(
        types.scoped_instructions_pending_tool_result_output,
        execution.tool_steps[0].tool_results[1].output,
    );
    try std.testing.expectEqual(
        types.PersistedToolStatus.failure,
        execution.tool_steps[0].tool_results[1].status,
    );
    try std.testing.expectEqualStrings("made-content", execution.tool_steps[1].tool_results[0].output);
}

test "real resolver twin of tool_flow.zig: same-batch retarget defers stale scoped call before permission and reloads scope on reissue" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/old");
    try tmp.dir.createDirPath(std.testing.io, "workspace/new");
    {
        var old_file = try tmp.dir.createFile(std.testing.io, "workspace/old/secret.txt", .{});
        defer old_file.close(std.testing.io);
        try old_file.writeStreamingAll(std.testing.io, "old scope");
        var new_file = try tmp.dir.createFile(std.testing.io, "workspace/new/secret.txt", .{});
        defer new_file.close(std.testing.io);
        try new_file.writeStreamingAll(std.testing.io, "new scope");
        var stable_file = try tmp.dir.createFile(std.testing.io, "workspace/stable.txt", .{});
        defer stable_file.close(std.testing.io);
        try stable_file.writeStreamingAll(std.testing.io, "stable");
    }
    try tmp.dir.symLink(
        std.testing.io,
        "old",
        "workspace/link",
        .{ .is_directory = true },
    );
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const old_target = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/old/secret.txt");
    defer alloc.free(old_target);
    const new_target = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/new/secret.txt");
    defer alloc.free(new_target);
    const new_directory = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace/new");
    defer alloc.free(new_directory);
    const link_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "link" });
    defer alloc.free(link_path);

    const first_calls = [_]ToolCall{
        toolCall("retarget", "terminal", "{\"action\":\"exec\",\"command\":\"true\"}"),
        toolCall("stale_read", "read_file", "{\"path\":\"link/secret.txt\"}"),
        toolCall("stable_info", "read_file", "{\"path\":\"stable.txt\"}"),
    };
    const scoped_reissue_calls = [_]ToolCall{
        toolCall("scoped_reissue", "read_file", "{\"path\":\"link/secret.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &first_calls, .streamed_tool_starts = &first_calls },
        .{ .tool_calls = &scoped_reissue_calls, .streamed_tool_starts = &scoped_reissue_calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = FreshnessApplicableContext.registry;
    hooks.swap_link_on_execute_name = "terminal";
    hooks.swap_link_on_execute = link_path;
    hooks.swap_link_target_on_execute = new_directory;
    hooks.exec_plans = &.{
        .{ .result = .{ .model_output = "retargeted" } },
        .{ .result = .{ .model_output = "stable info" } },
        .{ .result = .{ .model_output = "new scope access" } },
    };
    FreshnessApplicableContext.reset(old_target, new_target);
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), FreshnessApplicableContext.select_calls);
    try std.testing.expect(FreshnessApplicableContext.first_saw_old_target);
    try std.testing.expectEqual(@as(usize, 1), FreshnessApplicableContext.new_target_selects);
    try expectBodyNotContains(&gateway, 1, FreshnessApplicableContext.content);
    try expectBodyContains(&gateway, 2, FreshnessApplicableContext.content);
    const expected_ids = [_][]const u8{ "retarget", "stable_info", "scoped_reissue" };
    try std.testing.expectEqual(expected_ids.len, hooks.permission_call_ids.items.len);
    try std.testing.expectEqual(expected_ids.len, hooks.executed_call_ids.items.len);
    for (expected_ids, hooks.permission_call_ids.items, hooks.executed_call_ids.items) |expected, permission_id, execution_id| {
        try std.testing.expectEqualStrings(expected, permission_id);
        try std.testing.expectEqualStrings(expected, execution_id);
    }

    var stale_provisional: usize = 0;
    var stale_progress: usize = 0;
    var stale_terminal: usize = 0;
    var stale_authoritative: usize = 0;
    for (hooks.lifecycle_events.items) |event| {
        const call_id = lifecycleCallId(event) orelse continue;
        if (!std.mem.eql(u8, call_id, "stale_read")) continue;
        switch (event) {
            .provisional => stale_provisional += 1,
            .progress => stale_progress += 1,
            .terminal => |terminal| {
                stale_terminal += 1;
                try std.testing.expectEqual(.denied, terminal.outcome.kind);
                try std.testing.expectEqualStrings(
                    "Not executed read_file",
                    terminal.outcome.summary,
                );
            },
            .authoritative_started => stale_authoritative += 1,
            .turn_finished => unreachable,
        }
    }
    try std.testing.expectEqual(@as(usize, 1), stale_provisional);
    try std.testing.expectEqual(@as(usize, 1), stale_progress);
    try std.testing.expectEqual(@as(usize, 1), stale_terminal);
    try std.testing.expectEqual(@as(usize, 0), stale_authoritative);

    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 2), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 3), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings("retargeted", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(
        types.target_changed_tool_result_output,
        execution.tool_steps[0].tool_results[1].output,
    );
    try std.testing.expectEqual(types.PersistedToolStatus.failure, execution.tool_steps[0].tool_results[1].status);
    try std.testing.expectEqualStrings("stable info", execution.tool_steps[0].tool_results[2].output);
    try std.testing.expectEqualStrings("new scope access", execution.tool_steps[1].tool_results[0].output);
    try std.testing.expectEqual(types.PersistedToolStatus.success, execution.tool_steps[1].tool_results[0].status);
}

test "real resolver twin of tool_flow.zig: same-batch target deletion or kind change explains why read_file did not run" {
    const alloc = std.testing.allocator;
    defer EmptyApplicableContext.reset();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/old");
    {
        var deleted_file = try tmp.dir.createFile(std.testing.io, "workspace/deleted.txt", .{});
        defer deleted_file.close(std.testing.io);
        try deleted_file.writeStreamingAll(std.testing.io, "gone");
        var kind_file = try tmp.dir.createFile(std.testing.io, "workspace/old/item.txt", .{});
        defer kind_file.close(std.testing.io);
        try kind_file.writeStreamingAll(std.testing.io, "old");
    }
    try tmp.dir.symLink(std.testing.io, "old", "workspace/link", .{ .is_directory = true });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const deleted_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "deleted.txt" });
    defer alloc.free(deleted_path);
    const link_path = try std.Io.Dir.path.join(alloc, &.{ workspace, "link" });
    defer alloc.free(link_path);

    const MutateOnExecute = struct {
        deleted_path: []const u8,
        link_path: []const u8,
        fn run(raw: *anyopaque, request: test_support.ToolExecutionRequest) !test_support.ToolExecutionResult {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, request.call.name, "terminal")) {
                var cwd = std.Io.Dir.cwd();
                try cwd.deleteFile(io_mod.getIo(), self.deleted_path);
                try cwd.deleteFile(io_mod.getIo(), self.link_path);
                var file = try cwd.createFile(io_mod.getIo(), self.link_path, .{});
                file.close(io_mod.getIo());
                return .{ .model_output = "mutated" };
            }
            return .{ .model_output = "unexpected" };
        }
    };
    var mutate_override = MutateOnExecute{
        .deleted_path = deleted_path,
        .link_path = link_path,
    };

    const calls = [_]ToolCall{
        toolCall("mutate", "terminal", "{\"action\":\"exec\",\"command\":\"true\"}"),
        toolCall("deleted_read", "read_file", "{\"path\":\"deleted.txt\"}"),
        toolCall("kind_changed_read", "read_file", "{\"path\":\"link/item.txt\"}"),
    };
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls, .streamed_tool_starts = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    defer hooks.deinit();
    hooks.context_enabled = true;
    hooks.context_registry = EmptyApplicableContext.registry;
    hooks.tool_execution_override = .{ .context = &mutate_override, .execute_fn = MutateOnExecute.run };
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.permission_mode = .auto;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 2), gateway.index);
    try expectBodyContains(&gateway, 1, types.target_unavailable_tool_result_output);
    const execution = hooks.history_turns.items[0].assistant.execution;
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 3), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings("mutated", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqualStrings(
        types.target_unavailable_tool_result_output,
        execution.tool_steps[0].tool_results[1].output,
    );
    try std.testing.expectEqualStrings(
        types.target_unavailable_tool_result_output,
        execution.tool_steps[0].tool_results[2].output,
    );
}

test "real resolver twin of tool_flow.zig: processQueuedPrompt always permission retains external mutation session grants from approved targets" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "allowed");
    try tmp.dir.createDirPath(io_mod.getIo(), "denied");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const allowed = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "allowed");
    defer alloc.free(allowed);
    const denied = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "denied");
    defer alloc.free(denied);

    tmp.dir.symLink(io_mod.getIo(), allowed, "workspace/link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) return error.SkipZigTest;
        return err;
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const link_path = try std.Io.Dir.path.join(arena, &.{ workspace, "link" });
    const requested = try std.Io.Dir.path.join(arena, &.{ link_path, "created.txt" });
    const args = try arena.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{requested});
    const calls = [_]ToolCall{toolCall("call_1", "write_file", args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    hooks.permission_decisions = &.{.always};
    hooks.permission_target = workspace;
    hooks.resolve_permission_target = true;
    hooks.swap_link_on_permission = link_path;
    hooks.swap_link_target_on_permission = denied;
    defer hooks.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try expectGrantListsEqual(
        hooks.last_frozen_file_grants.items,
        hooks.propagated_grants.items,
    );
    try expectGrantListsEqual(
        hooks.last_frozen_file_grants.items,
        hooks.event_grants.items,
    );
    try expectGrantListsEqual(
        hooks.last_frozen_file_grants.items,
        hooks.last_execute_grants.items,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            hooks.last_frozen_file_grants.items[0].target_path,
            allowed,
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            hooks.last_frozen_file_grants.items[0].target_path,
            denied,
        ) == null,
    );
}

test "real resolver twin of tool_flow.zig: processQueuedPrompt once permission binds external mutation grants before prompt returns" {
    if (comptime builtin.target.os.tag == .windows) return error.SkipZigTest;

    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io_mod.getIo(), "workspace");
    try tmp.dir.createDirPath(io_mod.getIo(), "allowed");
    try tmp.dir.createDirPath(io_mod.getIo(), "denied");

    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const allowed = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "allowed");
    defer alloc.free(allowed);
    const denied = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "denied");
    defer alloc.free(denied);

    tmp.dir.symLink(io_mod.getIo(), allowed, "workspace/link", .{ .is_directory = true }) catch |err| {
        if (err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "Permission" ++ "Denied")) return error.SkipZigTest;
        return err;
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const link_path = try std.Io.Dir.path.join(arena, &.{ workspace, "link" });
    const requested = try std.Io.Dir.path.join(arena, &.{ link_path, "created.txt" });
    const args = try arena.print("{{\"path\":\"{s}\",\"content\":\"x\"}}", .{requested});
    const calls = [_]ToolCall{toolCall("call_1", "write_file", args)};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{ .content = "Final" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    hooks.permission_decisions = &.{.once};
    hooks.swap_link_on_permission = link_path;
    hooks.swap_link_target_on_permission = denied;
    defer hooks.deinit();
    var fixture = PromptFixture{ .workspace_root = workspace };

    try runFakePrompt(&gateway, &hooks, fixture.config(), fixture.job());

    try std.testing.expectEqual(@as(usize, 1), hooks.executed_names.items.len);
    try expectGrantListsEqual(
        hooks.last_frozen_file_grants.items,
        hooks.last_execute_grants.items,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            hooks.last_frozen_file_grants.items[0].target_path,
            allowed,
        ) != null,
    );
    try std.testing.expect(
        std.mem.find(
            u8,
            hooks.last_frozen_file_grants.items[0].target_path,
            denied,
        ) == null,
    );
}

test "real resolver twin of tool_flow.zig: a subagent's always approval of an image path stores the session grant" {
    const child = try visionApproval(.always, true, useHostDisk);
    try std.testing.expectEqual(@as(usize, 1), child.executed);
    try std.testing.expect(child.propagated > 0);
    try std.testing.expectEqual(child.propagated, child.events);
    try std.testing.expect(child.covers_image);

    // The same call from a turn with no live authority, which main's is.
    const main = try visionApproval(.always, false, useHostDisk);
    try std.testing.expectEqual(main.propagated, child.propagated);
    try std.testing.expectEqual(main.events, child.events);
    try std.testing.expect(main.covers_image);
}

test "real resolver twin of gateway_flow.zig: processQueuedPrompt routes a user-supplied image path through Vision" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io_mod.getIo(), .{
        .sub_path = "photo.png",
        .data = "\x89PNG\r\n\x1a\nimage bytes",
    });
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(workspace);
    const source_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "photo.png");
    defer alloc.free(source_path);

    const calls = [_]ToolCall{toolCall(
        "call_path_vision",
        "vision",
        "{\"paths\":[\"photo.png\"],\"focus\":\"read the image\"}",
    )};
    const completions = [_]FakeCompletion{
        .{ .tool_calls = &calls },
        .{
            .content = "{\"images\":[{\"image_id\":1,\"status\":\"ok\",\"summary\":\"path evidence\",\"visible_text\":[],\"details\":[]}]}",
        },
        .{ .content = "Final path answer" },
    };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    useHostDisk(&hooks);
    hooks.tool_registry = .{ .tools = test_support.vision_agent_test_tools[0..] };
    defer hooks.deinit();
    var vision_runtime = VisionAgentToolRuntime{
        .alloc = alloc,
        .workspace_root = workspace,
    };
    defer vision_runtime.deinit();
    hooks.execute_delegate = vision_runtime.delegate();
    var fixture = PromptFixture{ .workspace_root = workspace };
    var job = fixture.job();
    job.model = @constCast("zai/glm-5.2");
    job.prompt = @constCast("Inspect photo.png.");

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    try std.testing.expectEqual(@as(usize, 3), gateway.request_bodies.items.len);
    try expectBodyContains(&gateway, 0, "\"name\":\"vision\"");
    try expectBodyContains(&gateway, 0, "\"paths\":{\"type\":\"array\"");
    try expectBodyNotContains(&gateway, 0, "\"type\":\"file\"");
    try expectBodyContains(&gateway, 1, "\"type\":\"file\"");
    try expectBodyNotContains(&gateway, 1, source_path);
    try expectBodyContains(&gateway, 2, "path evidence");
    try std.testing.expectEqual(@as(usize, 1), hooks.permission_names.items.len);
    try std.testing.expectEqualStrings("vision", hooks.permission_names.items[0]);
    try std.testing.expectEqual(@as(usize, 1), vision_runtime.execution_count);
    try std.testing.expectEqualStrings("Final path answer", hooks.finish_assistant_text.?);
}

test "real resolver twin of orchestrator.zig: file mutation execution freshness gives true reasons for host tools and decode failures" {
    // The engine maps each kind of preparation to its reason; this twin checks
    // that the host's own preparation gives those kinds for the same calls.
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const builtin_registry: tool_dispatch.Registry = .{ .tools = &.{ builtin_tools.write_file, builtin_tools.edit_file } };
    const HostHooks = struct {
        fn deinitInput(_: *anyopaque, _: Allocator) void {}
        fn decode(_: tool_dispatch.DispatchContext, _: []const u8) tool_dispatch.DispatchError!tool_dispatch.DecodeResult {
            return .{ .input = .{ .ptr = @ptrFromInt(1), .deinit_fn = deinitInput } };
        }
        fn call(_: tool_dispatch.DispatchContext, _: tool_dispatch.ToolInput) tool_dispatch.DispatchError!tool_dispatch.ToolResult {
            return error.InvalidToolArguments;
        }
        fn readsOnly(_: tool_dispatch.ToolInput) bool {
            return false;
        }
        fn irreversible(_: tool_dispatch.ToolInput) bool {
            return false;
        }
    };
    const host_tools = [_]tool_dispatch.Tool{.{
        .name = "write_file",
        .description = "",
        .model_schema = .{ .name = "write_file", .description = "" },
        .model_visible = false,
        .executor_kind = .host,
        .activity_kind = .command,
        .action_label = "Running",
        .completed_action_label = "Ran",
        .decode = HostHooks.decode,
        .call = HostHooks.call,
        .reads_only_fn = HostHooks.readsOnly,
        .irreversible_fn = HostHooks.irreversible,
    }};
    var ctx: u8 = 0;

    const host_admission = try tool_admission.prepareFileMutation(&ctx, arena, .{
        .id = "host_write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"ignored.txt\"}",
    }, .{ .tool_registry = .{ .tools = &host_tools }, .workspace_root = workspace });
    try std.testing.expect(host_admission == .not_file_mutation);

    const parse_admission = try tool_admission.prepareFileMutation(&ctx, arena, .{
        .id = "bad_json",
        .name = "write_file",
        .arguments_json = "{",
    }, .{ .tool_registry = builtin_registry, .workspace_root = workspace });
    try std.testing.expect(parse_admission == .tool_failure);

    const missing_admission = try tool_admission.prepareFileMutation(&ctx, arena, .{
        .id = "missing_edit",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"missing.txt\",\"old_string\":\"a\",\"new_string\":\"b\"}",
    }, .{ .tool_registry = builtin_registry, .workspace_root = workspace });
    try std.testing.expect(missing_admission == .target_resolution_failure);
}

test "real resolver twin of runtime/tool_admission.zig: preserved external file denial stops equivalent retry before effects or disclosure" {
    // The engine remembers a denial by the change's identity; this twin checks
    // that the host's preparation gives two spellings of one external change
    // the same identity, a changed content another, and touches no folder.
    const builtin_tools = @import("../../builtins/tools.zig");
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace");
    try tmp.dir.createDirPath(std.testing.io, "external");
    const workspace = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace);
    const external = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "external");
    defer alloc.free(external);
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const tools = [_]tool_dispatch.Tool{builtin_tools.write_file};
    const registry: tool_dispatch.Registry = .{ .tools = &tools };
    const target = try std.Io.Dir.path.join(arena, &.{ external, "denied", "nested", "file.txt" });
    const first_arguments = try arena.print("{{\"path\":\"{s}\",\"content\":\"private-value\\n\"}}", .{target});
    var ctx: u8 = 0;
    const calls = [_]ToolCall{
        .{ .id = "first-call-id", .name = "write_file", .arguments_json = first_arguments },
        .{ .id = "different-call-id", .name = "write_file", .arguments_json = "{\"content\":\"private-value\\n\",\"path\":\"../external/denied/nested/file.txt\"}" },
        .{ .id = "changed-call-id", .name = "write_file", .arguments_json = "{\"path\":\"../external/denied/nested/file.txt\",\"content\":\"changed\\n\"}" },
    };
    var identities: [3]lib.file_mutation_preparation.FileMutationActionIdentity = undefined;
    for (calls, &identities) |call, *identity| {
        var prepared = switch (try tool_admission.prepareFileMutation(&ctx, arena, call, .{ .tool_registry = registry, .workspace_root = workspace })) {
            .prepared => |value| value,
            else => return error.TestExpectedPreparedFileMutation,
        };
        defer prepared.deinit(arena);
        identity.* = prepared.externalActionIdentity() orelse return error.TestExpectedExternalAction;
    }
    try std.testing.expect(identities[0].eql(identities[1]));
    try std.testing.expect(!identities[0].eql(identities[2]));
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.accessAbsolute(
        std.testing.io,
        try std.Io.Dir.path.join(arena, &.{ external, "denied" }),
        .{},
    ));
}
