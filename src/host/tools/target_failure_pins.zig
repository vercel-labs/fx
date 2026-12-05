//! Pins the words the engine shows when one of the host's callbacks cannot
//! resolve a call's target: for each error kind, the text the model reads and
//! the text people see. The host words them (`tool_admission.zig`
//! `permissionTargetResolutionFailureMessageTexts`); these tests run the
//! engine through `lib.zig` with a host whose permission answer fails.

const std = @import("std");
const lib = @import("../../libfx/lib.zig");
const types = @import("shared").types;

const test_support = lib.agent_test_support;
const FakeAgentRuntimeDeps = test_support.FakeAgentRuntimeDeps;
const FakeCompletion = test_support.FakeCompletion;
const FakeGateway = test_support.FakeGateway;
const PromptFixture = test_support.PromptFixture;
const runFakePrompt = test_support.runFakePrompt;
const toolCall = test_support.toolCall;

const Case = struct {
    err: anyerror,
    tool: []const u8,
    arguments: []const u8,
    model: []const u8,
    display: ?[]const u8 = null,
};

const FailingPermission = struct {
    err: anyerror,

    fn request(
        raw: *anyopaque,
        _: std.mem.Allocator,
        _: types.ToolCall,
        _: test_support.review_contract.ReviewTurnContext,
        _: types.PermissionMode,
        _: []const types.PermissionGrant,
        _: ?test_support.runtime_tool_contracts.LiveToolAuthority,
        _: ?test_support.runtime_tool_contracts.LivePermissionRevalidation,
        _: []const []const u8,
    ) anyerror!test_support.command_admission.PermissionOutcome {
        const self: *FailingPermission = @ptrCast(@alignCast(raw));
        return self.err;
    }
};

fn expectWords(case: Case) !void {
    const alloc = std.testing.allocator;
    const calls = [_]types.ToolCall{toolCall("call_1", case.tool, case.arguments)};
    const completions = [_]FakeCompletion{ .{ .tool_calls = &calls }, .{ .content = "done" } };
    var gateway = FakeGateway.init(alloc, &completions);
    defer gateway.deinit();
    var hooks = FakeAgentRuntimeDeps.init(alloc);
    defer hooks.deinit();
    var failing: FailingPermission = .{ .err = case.err };
    hooks.permission_request_override = .{ .context = &failing, .request_fn = FailingPermission.request };
    var fixture = PromptFixture{};
    var job = fixture.job();
    job.permission_mode = .ask;

    try runFakePrompt(&gateway, &hooks, fixture.config(), job);

    const result = hooks.history_turns.items[0].assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(case.model, result.output);
    if (case.display) |display| {
        try std.testing.expectEqualStrings(display, result.display_output.?);
    } else {
        try std.testing.expect(result.display_output == null);
    }
}

test "the engine shows the host's words for a target its permission answer could not resolve" {
    const cases = [_]Case{
        .{ .err = error.FileNotFound, .tool = "read_file", .arguments = "{\"path\":\"missing/dir\"}", .model = "Path not found: missing/dir" },
        .{ .err = error.NotDir, .tool = "read_file", .arguments = "{\"path\":\"file.txt/inner\"}", .model = "Path is not a directory: file.txt/inner" },
        .{ .err = error.AccessDenied, .tool = "read_file", .arguments = "{\"path\":\"secret\"}", .model = "Access denied for path: secret" },
        .{ .err = error.PermissionDenied, .tool = "read_file", .arguments = "{\"path\":\"secret\"}", .model = "Access denied for path: secret" },
        .{ .err = error.PathOutsideWorkspace, .tool = "read_file", .arguments = "{\"path\":\"/elsewhere\"}", .model = "Path is outside the workspace: /elsewhere" },
        .{ .err = error.SymLinkLoop, .tool = "read_file", .arguments = "{\"path\":\"loop\"}", .model = "Cannot resolve path \"loop\": SymLinkLoop" },
        .{ .err = error.FileNotFound, .tool = "read_file", .arguments = "{\"path\":\"nowhere\\\"dir\"}", .model = "Path not found: nowhere&quot;dir", .display = "Path not found: nowhere\"dir" },
        .{ .err = error.FileNotFound, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\"}", .model = "Path not found" },
        .{ .err = error.SymLinkLoop, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\"}", .model = "Cannot resolve tool target path: SymLinkLoop" },
        .{ .err = error.FileNotFound, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\",\"cwd\":\"gone/dir\"}", .model = "Path not found: gone/dir" },
        .{ .err = error.UnsupportedShell, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\",\"shell\":{\"kind\":\"executable\",\"path\":\"/bin/fish\"}}", .model = "Unsupported shell \"/bin/fish\"; supported shells: bash, zsh" },
        .{ .err = error.RelativeShellPath, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\",\"shell\":{\"kind\":\"executable\",\"path\":\"bin/zsh\"}}", .model = "Shell path must be absolute \"bin/zsh\"; supported shells: bash, zsh" },
        .{ .err = error.MissingLoginShell, .tool = "shell", .arguments = "{\"action\":\"run\",\"command\":\"ls\"}", .model = "Missing login shell; supported shells: bash, zsh" },
    };
    for (cases) |case| expectWords(case) catch |err| {
        std.debug.print("case {s} {s} {s}\n", .{ @errorName(case.err), case.tool, case.arguments });
        return err;
    };
}
