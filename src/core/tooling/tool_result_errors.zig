const std = @import("std");
const builtin = @import("builtin");
const auto_classifier = @import("../permissions/auto_classifier.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const error_words = @import("../shared/error_words.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("tool_dispatch.zig");

const Allocator = std.mem.Allocator;

const DetailValue = union(enum) {
    string: []const u8,
    /// A URL as `url_reader.writeDisplay` already shows it. It is written as
    /// it is: a `maskSecrets` pass would cut its tail after a credential key
    /// it already hides.
    shown_url: []const u8,
    integer: i64,
    unsigned: u64,
    boolean: bool,
};

pub const Detail = struct {
    name: []const u8,
    value: DetailValue,
};

const ExecutionFailure = struct {
    tool_name: []const u8,
    message: []const u8,
    details: []const Detail = &.{},
    suggestion: ?[]const u8 = null,
};

pub const TerminalActionFieldConflict = [2][]const u8;

pub const TerminalActionFieldCorrection = struct {
    action: []const u8,
    invalid_fields: []const []const u8,
    missing_fields: []const []const u8,
    allowed_fields: []const []const u8,
    conflicts: []const TerminalActionFieldConflict,
};

const TerminalActionFieldCorrectionView = struct {
    invalid_field_count: usize,
};

const terminal_action_field_error_code = "invalid_action_fields";

pub fn terminalActionFieldCorrectionJson(
    alloc: Allocator,
    correction: TerminalActionFieldCorrection,
) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    std.json.Stringify.value(.{ .@"error" = .{
        .code = terminal_action_field_error_code,
        .action = correction.action,
        .invalid_fields = correction.invalid_fields,
        .missing_fields = correction.missing_fields,
        .allowed_fields = correction.allowed_fields,
        .conflicts = correction.conflicts,
    } }, .{}, &out.writer) catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// Code of the shell failure for a terminal that ended with the fx process
/// that started it. Such terminals are never reattached.
pub const terminal_ended_error_code = "TerminalEnded";

pub fn isTerminalEndedFailure(
    output: []const u8,
) Allocator.Error!bool {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        tool_dispatch.presentation_scratch_allocator,
        output,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => false,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |value| value,
        else => return false,
    };
    const error_value = switch (root.get("error") orelse return false) {
        .object => |value| value,
        else => return false,
    };
    const code = switch (error_value.get("code") orelse return false) {
        .string => |value| value,
        else => return false,
    };
    return std.mem.eql(u8, code, terminal_ended_error_code);
}

test "terminal ended failures are recognized only by their exact code" {
    try std.testing.expect(try isTerminalEndedFailure(
        "{\"error\":{\"tool\":\"shell\",\"code\":\"TerminalEnded\"}}",
    ));
    try std.testing.expect(!try isTerminalEndedFailure(
        "{\"error\":{\"tool\":\"shell\",\"code\":\"TerminalSessionLost\"}}",
    ));
    try std.testing.expect(!try isTerminalEndedFailure("TerminalEnded"));
}

pub fn inspectTerminalActionFieldCorrection(
    output: []const u8,
) Allocator.Error!?TerminalActionFieldCorrectionView {
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        tool_dispatch.presentation_scratch_allocator,
        output,
        .{},
    ) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => null,
    };
    defer parsed.deinit();
    const root = switch (parsed.value) {
        .object => |value| value,
        else => return null,
    };
    const error_value = switch (root.get("error") orelse return null) {
        .object => |value| value,
        else => return null,
    };
    const code = switch (error_value.get("code") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    if (std.mem.eql(u8, code, "invalid_shell_request")) {
        const executed = error_value.get("executed") orelse return null;
        if (executed != .bool or executed.bool) return null;
        const problems = error_value.get("problems") orelse return null;
        if (problems != .array or problems.array.items.len == 0) return null;
        for (problems.array.items) |problem| {
            if (problem != .string) return null;
        }
        return .{ .invalid_field_count = problems.array.items.len };
    }
    if (!std.mem.eql(u8, code, terminal_action_field_error_code)) return null;
    const action = error_value.get("action") orelse return null;
    if (action != .string) return null;
    const invalid_fields = switch (error_value.get("invalid_fields") orelse return null) {
        .array => |value| value,
        else => return null,
    };
    return .{
        .invalid_field_count = invalid_fields.items.len,
    };
}

const ToolOutputClassification = enum {
    structured_tool_execution_failed,
    active_legacy_tool_failure,
    adapter_semantic_failure,
    non_failure,
};

const adapter_semantic_failure_prefixes = [_][]const u8{
    "Unsupported tool:",
    "read_file failed:",
    "edit_file failed:",
    "open_url not supported",
    "failed to open ",
};

pub fn toolPermissionDeniedJson(alloc: Allocator, tool_name: []const u8, reason: types.ToolPermissionDenialReason) Allocator.Error![]u8 {
    switch (reason) {
        .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .policy_denied, .permission_required => {},
        .review_caution, .review_evidence_incomplete, .review_unavailable => unreachable,
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll("{\"error\":{\"type\":\"tool_permission_denied\",\"tool_name\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(tool_name, &out.writer) catch return error.OutOfMemory;
    out.writer.writeAll(",\"message\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, permissionDeniedMessage(tool_name, reason)) catch return error.OutOfMemory;
    out.writer.writeAll(",\"reason\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(@tagName(reason), &out.writer) catch return error.OutOfMemory;
    out.writer.writeAll(",\"denied\":true,\"suggestion\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, permissionDeniedSuggestion(reason)) catch return error.OutOfMemory;
    out.writer.writeAll("}}") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

pub fn toolReviewHeldJson(
    alloc: Allocator,
    tool_name: []const u8,
    reason: types.ToolPermissionDenialReason,
    advice: ?[]const u8,
    review_cause: ?auto_classifier.InvalidReason,
) Allocator.Error![]u8 {
    switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => {},
        .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .policy_denied, .permission_required => unreachable,
    }
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.writeAll("{\"error\":{\"type\":\"tool_review_held\",\"tool_name\":") catch
        return error.OutOfMemory;
    text_utils.writeJsonCompact(tool_name, &out.writer) catch return error.OutOfMemory;
    out.writer.writeAll(",\"message\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, heldMessage(tool_name, reason, review_cause)) catch
        return error.OutOfMemory;
    out.writer.writeAll(",\"reason\":") catch return error.OutOfMemory;
    text_utils.writeJsonCompact(@tagName(reason), &out.writer) catch
        return error.OutOfMemory;
    if (review_cause) |cause| {
        out.writer.writeAll(",\"review_cause\":") catch return error.OutOfMemory;
        text_utils.writeJsonCompact(@tagName(cause), &out.writer) catch
            return error.OutOfMemory;
    }
    out.writer.writeAll(",\"held\":true") catch return error.OutOfMemory;
    if (advice) |value| {
        if (value.len > 0) {
            out.writer.writeAll(",\"advice\":") catch return error.OutOfMemory;
            writeMaskedJsonString(alloc, &out.writer, value) catch return error.OutOfMemory;
        }
    }
    out.writer.writeAll(",\"suggestion\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, heldSuggestion(reason, review_cause)) catch
        return error.OutOfMemory;
    out.writer.writeAll("}}") catch return error.OutOfMemory;
    return try out.toOwnedSlice();
}

/// The one-line text form of a denied or held tool result, for callers that
/// print a message instead of returning JSON, such as `fx mcp call`. It says
/// what the agent would read in the JSON form: why the tool did not run, the
/// reviewer's advice when there is any, and what to do next. Caller owns the
/// returned slice.
pub fn permissionDenialText(
    alloc: Allocator,
    tool_name: []const u8,
    reason: types.ToolPermissionDenialReason,
    advice: ?[]const u8,
    review_cause: ?auto_classifier.InvalidReason,
) Allocator.Error![]const u8 {
    const held = switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => true,
        .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .policy_denied, .permission_required => false,
    };
    const message = if (held) heldMessage(tool_name, reason, review_cause) else permissionDeniedMessage(tool_name, reason);
    const suggestion = if (held) heldSuggestion(reason, review_cause) else permissionDeniedSuggestion(reason);
    const text = if (advice != null and advice.?.len > 0)
        try alloc.print("{s}: {s} {s}", .{ message, advice.?, suggestion })
    else
        try alloc.print("{s}. {s}", .{ message, suggestion });
    defer alloc.free(text);
    return url_reader.maskForDisplayOwned(alloc, text);
}

/// Whether a held review failed because the reviewer's reply was malformed.
fn heldByMalformedResponse(
    reason: types.ToolPermissionDenialReason,
    review_cause: ?auto_classifier.InvalidReason,
) bool {
    return reason == .review_unavailable and
        if (review_cause) |cause| cause.is_malformed_completion() else false;
}

/// Whether a review cleared the action but did not read the user's full stored
/// answers, so fx holds it as unavailable.
fn heldByUnreadStoredAnswers(
    reason: types.ToolPermissionDenialReason,
    review_cause: ?auto_classifier.InvalidReason,
) bool {
    return reason == .review_unavailable and
        if (review_cause) |cause| cause == .stored_answers_unread else false;
}

fn heldMessage(
    tool_name: []const u8,
    reason: types.ToolPermissionDenialReason,
    review_cause: ?auto_classifier.InvalidReason,
) []const u8 {
    if (heldByMalformedResponse(reason, review_cause)) return "Safety reviewer returned an invalid response; action held";
    if (heldByUnreadStoredAnswers(reason, review_cause)) return "Held: the review could not read the user's full answers to the earlier question.";
    return permissionDeniedMessage(tool_name, reason);
}

fn heldSuggestion(
    reason: types.ToolPermissionDenialReason,
    review_cause: ?auto_classifier.InvalidReason,
) []const u8 {
    if (reason != .review_unavailable) return permissionDeniedSuggestion(reason);
    const cause = review_cause orelse return permissionDeniedSuggestion(reason);
    return switch (cause) {
        .completion_text,
        .completion_tool_call_count,
        .completion_tool_name,
        .completion_argument_integrity,
        .arguments_json,
        .arguments_shape,
        .arguments_decision,
        => "The action did not run because the reviewer did not return a valid decision. Wait, then try the same action again.",
        .stored_answers_unread => "The action did not run because the review could not read all of the user's answers to the earlier question. Ask again with fewer or shorter questions, or continue with a different safe action.",
        .turn_review_budget_exhausted => "The action did not run because this turn used all of its safety reviews. Continue with a different safe action or explain the blocker.",
        // `construction_timed_out` also fires after slow completions and format retries against the attempt deadline.
        .transport_transient,
        .transport_timed_out,
        .construction_timed_out,
        => permissionDeniedSuggestion(reason),
        .transport_permanent,
        .transport_call_failed,
        .reviewer_unconfigured,
        .transport_unconfigured,
        .routing_restricted,
        .invalid_context,
        .construction_failed,
        .provider_context_missing,
        .provider_failed,
        .override_context_missing,
        .override_failed,
        => "The action did not run because safety review was unavailable for a reason waiting will not fix. Do not retry unchanged; explain the blocker or continue with a different safe action.",
    };
}

fn permissionDeniedMessage(tool_name: []const u8, reason: types.ToolPermissionDenialReason) []const u8 {
    return switch (reason) {
        .user_denied => "Permission denied by user",
        .parent_denied => "Permission denied by parent agent",
        .parent_unanswered => "Permission denied because the parent agent did not answer",
        .auto_denied => "Blocked by automatic safety policy",
        .review_caution => "Action held after safety review",
        .review_evidence_incomplete => "Safety review evidence incomplete; action held",
        .review_unavailable => "Safety reviewer unavailable; action held",
        .policy_denied => if (is_network_tool(tool_name))
            "Network or browser access was denied by configured policy"
        else
            "Tool access was denied by configured policy",
        .permission_required => if (std.mem.eql(u8, tool_name, "run_command") or
            std.mem.eql(u8, tool_name, "terminal") or
            std.mem.eql(u8, tool_name, "shell"))
            "Shell command approval is required before this tool can run"
        else if (is_network_tool(tool_name))
            "Network or browser approval is required before this tool can run"
        else
            "Tool approval is required before this tool can run",
    };
}

fn permissionDeniedSuggestion(
    reason: types.ToolPermissionDenialReason,
) []const u8 {
    return switch (reason) {
        .user_denied => "The tool did not run. Do not retry unchanged; explain the denial or use a safer allowed alternative.",
        .parent_denied => "The tool did not run. Do not retry unchanged; follow the parent's denial reason or use a different allowed action.",
        .parent_unanswered => "The tool did not run because the parent agent did not answer the approval request. Explain the blocker or continue without this action.",
        .auto_denied => "The tool did not run. This is a legacy automatic denial; choose a materially different safe action or explain the blocker.",
        .review_caution => "The action did not run. Use the review advice to choose a materially different safe action, or explain why no safe path remains.",
        .review_evidence_incomplete => "The action did not run because safety review could not inspect the complete exact action. Do not retry unchanged; reduce the action or supporting evidence to fit the review limits, or choose a materially different fully inspectable action.",
        .review_unavailable => "The action did not run because safety review was unavailable. Wait, then try the same action again.",
        .policy_denied => "The tool did not run. Do not retry unchanged; explain the configured policy blocker or use an allowed alternative.",
        .permission_required => "The tool did not run. Noninteractive mode cannot show an approval prompt. Rerun interactively to approve, or configure a narrow permission rule before retrying.",
    };
}

fn is_network_tool(tool_name: []const u8) bool {
    return std.mem.eql(u8, tool_name, "web_search");
}

pub fn isToolPermissionDeniedOutput(output: []const u8) bool {
    return isToolErrorOutputType(output, "tool_permission_denied");
}

pub fn isToolReviewHeldOutput(output: []const u8) bool {
    return isToolErrorOutputType(output, "tool_review_held");
}

pub fn toolPermissionDenialReason(output: []const u8) ?types.ToolPermissionDenialReason {
    var parsed = std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, output, .{}) catch return null;
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |object| object,
        else => return null,
    };
    const error_value = switch (root.get("error") orelse return null) {
        .object => |object| object,
        else => return null,
    };
    const type_value = switch (error_value.get("type") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const review_held = std.mem.eql(u8, type_value, "tool_review_held");
    if (!review_held and !std.mem.eql(u8, type_value, "tool_permission_denied")) return null;
    const reason_value = switch (error_value.get("reason") orelse return null) {
        .string => |value| value,
        else => return null,
    };
    const reason = std.meta.stringToEnum(
        types.ToolPermissionDenialReason,
        reason_value,
    ) orelse return null;
    const review_reason = switch (reason) {
        .review_caution, .review_evidence_incomplete, .review_unavailable => true,
        .user_denied, .parent_denied, .parent_unanswered, .auto_denied, .policy_denied, .permission_required => false,
    };
    if (review_held != review_reason) return null;
    return reason;
}

pub fn toolExecutionFailureJson(alloc: Allocator, failure: ExecutionFailure) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    out.writer.writeAll("{\"error\":{\"type\":\"tool_execution_failed\",\"tool_name\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, failure.tool_name) catch return error.OutOfMemory;
    out.writer.writeAll(",\"message\":") catch return error.OutOfMemory;
    writeMaskedJsonString(alloc, &out.writer, failure.message) catch return error.OutOfMemory;
    if (failure.details.len > 0) {
        out.writer.writeAll(",\"details\":{") catch return error.OutOfMemory;
        for (failure.details, 0..) |detail, i| {
            if (i > 0) out.writer.writeByte(',') catch return error.OutOfMemory;
            text_utils.writeJsonCompact(detail.name, &out.writer) catch return error.OutOfMemory;
            out.writer.writeByte(':') catch return error.OutOfMemory;
            writeDetailValue(alloc, &out.writer, detail.value) catch return error.OutOfMemory;
        }
        out.writer.writeByte('}') catch return error.OutOfMemory;
    }
    if (failure.suggestion) |suggestion| {
        out.writer.writeAll(",\"suggestion\":") catch return error.OutOfMemory;
        writeMaskedJsonString(alloc, &out.writer, suggestion) catch return error.OutOfMemory;
    }
    out.writer.writeAll("}}") catch return error.OutOfMemory;

    return try out.toOwnedSlice();
}

pub fn formatToolExecutionErrorJson(
    alloc: Allocator,
    tool_name: []const u8,
    err: anyerror,
) Allocator.Error![]u8 {
    const details = [_]Detail{
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = executionErrorMessage(err) orelse "Tool execution failed",
        .details = &details,
        .suggestion = executionErrorSuggestion(err),
    });
}

/// Why a tool call failed, as a sentence a person reads, for a failure whose
/// model text names the error: never the error's own name
/// (`error_words`). The caller owns the result.
fn personText(alloc: Allocator, err: anyerror) Allocator.Error![]u8 {
    const text = try alloc.print("{f}.", .{error_words.of(err)});
    if (!std.mem.startsWith(u8, text, "fx ")) text[0] = std.ascii.toUpper(text[0]);
    return text;
}

/// A failure that gives the model `model_text`, which names `err`, and a
/// person `personText(err)`. Takes ownership of `model_text`.
pub fn failureForError(ctx: tool_dispatch.DispatchContext, model_text: []u8, err: anyerror) Allocator.Error!tool_dispatch.ToolResult {
    const person = personText(ctx.allocator, err) catch |text_err| {
        ctx.allocator.free(model_text);
        return text_err;
    };
    tool_dispatch.recordFailureDisplayOutput(ctx, person);
    return .{ .failure = model_text };
}

test "a failure a person reads says why in words, and the model's text keeps the error's name" {
    const alloc = std.testing.allocator;
    for ([_]anyerror{ error.FileNotFound, error.AccessDenied, error.ResultHandleNotFound, error.SomethingNoOneNamed }) |err| {
        const text = try personText(alloc, err);
        defer alloc.free(text);
        try std.testing.expect(std.mem.find(u8, text, @errorName(err)) == null);
    }
    var display: ?[]u8 = null;
    defer if (display) |text| alloc.free(text);
    const result = try failureForError(.{ .allocator = alloc, .display_output_sink = &display }, try alloc.dupe(u8, "skill failed: FileNotFound"), error.FileNotFound);
    defer result.deinit(alloc);
    try std.testing.expectEqualStrings("skill failed: FileNotFound", result.failure);
    try std.testing.expectEqualStrings("The file was not found.", display.?);
}

pub fn executionErrorMessage(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.McpInputTimedOut => "MCP elicitation timed out while user input was pending",
        error.McpAuthorityChanged => "MCP configuration or authority changed before execution",
        else => null,
    };
}

pub fn executionErrorSuggestion(err: anyerror) ?[]const u8 {
    return switch (err) {
        error.McpInputTimedOut => "Tell the user the form timed out with input pending, then retry only if they want to complete it again.",
        error.McpAuthorityChanged => "Retry the tool on the next model step so fx can validate it against the current MCP runtime.",
        else => null,
    };
}

pub fn isFilesystemAccessDenied(err: anyerror) bool {
    return err == error.AccessDenied or std.mem.eql(u8, @errorName(err), "PermissionDenied");
}

pub fn filesystemAccessDeniedJson(
    alloc: Allocator,
    tool_name: []const u8,
    path: []const u8,
    err: anyerror,
) Allocator.Error![]u8 {
    const details = [_]Detail{
        .{ .name = "path", .value = .{ .string = path } },
        .{ .name = "error", .value = .{ .string = @errorName(err) } },
    };
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Operating system denied filesystem access",
        .details = &details,
        .suggestion = filesystemAccessDeniedSuggestion(),
    });
}

fn filesystemAccessDeniedSuggestion() []const u8 {
    if (builtin.target.os.tag == .macos) {
        return "Do not retry this path unchanged or propose a symlink. fx permissions cannot override the operating system. If the path is in a protected folder such as Desktop, Documents, or Downloads, ask the user to grant the terminal app Files and Folders or Full Disk Access. Otherwise, ask the user to correct OS filesystem permissions or move/copy the project to an accessible location.";
    }
    return "Do not retry this path unchanged or propose a symlink. fx permissions cannot override the operating system. Ask the user to correct OS filesystem permissions or move/copy the project to an accessible location.";
}

/// Builds the model-facing result for arguments fx could not parse. The
/// conversation replays such a call with `{}`, so a diagnostic, when present,
/// reports how much input arrived and where parsing stopped. Rejected
/// argument bytes are never quoted.
pub fn malformedToolArgumentsJson(
    alloc: Allocator,
    tool_name: []const u8,
    diagnostic: ?types.ToolArgumentDiagnostic,
) Allocator.Error![]u8 {
    const found = diagnostic orelse return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool arguments were not valid JSON.",
        .suggestion = "Reissue the tool call with complete valid JSON arguments matching the tool schema.",
    });
    var details: [3]Detail = .{
        .{ .name = "failure", .value = .{ .string = @tagName(found.failure) } },
        .{ .name = "received_bytes", .value = .{ .unsigned = found.input_bytes } },
        undefined,
    };
    var count: usize = 2;
    if (found.error_offset) |offset| {
        details[count] = .{ .name = "error_offset", .value = .{ .unsigned = offset } };
        count += 1;
    }
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = switch (found.failure) {
            .truncated => "Tool arguments ended before the JSON was complete, so fx did not run the call. The conversation shows its arguments as {}.",
            .syntax_error => "Tool arguments were not valid JSON, so fx did not run the call. The conversation shows its arguments as {}.",
            .rejected_value => "Tool arguments repeated an object key or held a value fx cannot accept, so fx did not run the call. The conversation shows its arguments as {}.",
        },
        .details = details[0..count],
        .suggestion = switch (found.failure) {
            .truncated => "Reissue the complete call. Your arguments stopped after received_bytes; keep long arguments concise or split the work into smaller calls.",
            .syntax_error => "Reissue the call with valid JSON. Parsing failed at error_offset; escape quotes, backslashes, and newlines inside strings.",
            .rejected_value => "Reissue the call with each object key used once and values matching the tool schema.",
        },
    });
}

pub fn nonObjectToolArgumentsJson(alloc: Allocator, tool_name: []const u8) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool arguments must be a JSON object. The call was not executed.",
        .suggestion = "Reissue the tool call with a JSON object matching the tool schema.",
    });
}

pub fn preToolUseBlockedJson(
    alloc: Allocator,
    tool_name: []const u8,
    reason: []const u8,
) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = reason,
        .suggestion = "Do not retry the same tool call unchanged. Adjust the request or use an allowed alternative.",
    });
}

pub fn preToolUseFailedClosedJson(
    alloc: Allocator,
    tool_name: []const u8,
) Allocator.Error![]u8 {
    return toolExecutionFailureJson(alloc, .{
        .tool_name = tool_name,
        .message = "Tool use was blocked because a pre-execution lifecycle check failed.",
        .suggestion = "Do not retry unchanged. Adjust the request or try a safer alternative.",
    });
}

pub fn isToolExecutionFailedOutput(output: []const u8) bool {
    return isToolErrorOutputType(output, "tool_execution_failed");
}

pub fn isToolOutputError(output: []const u8) bool {
    return switch (classifyToolOutput(output)) {
        .structured_tool_execution_failed, .active_legacy_tool_failure => true,
        .adapter_semantic_failure, .non_failure => false,
    };
}

fn classifyToolOutput(output: []const u8) ToolOutputClassification {
    if (isToolErrorOutputType(output, "tool_execution_failed")) {
        return .structured_tool_execution_failed;
    }
    if (std.mem.startsWith(u8, output, "Tool ") and
        std.mem.find(u8, output, "failed:") != null)
    {
        return .active_legacy_tool_failure;
    }
    for (adapter_semantic_failure_prefixes) |prefix| {
        if (std.mem.startsWith(u8, output, prefix)) {
            return .adapter_semantic_failure;
        }
    }
    return .non_failure;
}

fn isToolErrorOutputType(output: []const u8, expected_type: []const u8) bool {
    var parsed = std.json.parseFromSlice(std.json.Value, tool_dispatch.presentation_scratch_allocator, output, .{}) catch return false;
    defer parsed.deinit();

    const root = switch (parsed.value) {
        .object => |o| o,
        else => return false,
    };
    const error_value = switch (root.get("error") orelse return false) {
        .object => |o| o,
        else => return false,
    };
    const type_value = switch (error_value.get("type") orelse return false) {
        .string => |s| s,
        else => return false,
    };
    return std.mem.eql(u8, type_value, expected_type);
}

fn writeDetailValue(alloc: Allocator, writer: *std.Io.Writer, value: DetailValue) !void {
    switch (value) {
        .string => |text| try writeMaskedJsonString(alloc, writer, text),
        .shown_url => |url| try text_utils.writeJsonCompact(url, writer),
        .integer => |number| try writer.print("{d}", .{number}),
        .unsigned => |number| try writer.print("{d}", .{number}),
        .boolean => |flag| try writer.writeAll(if (flag) "true" else "false"),
    }
}

fn writeMaskedJsonString(alloc: Allocator, writer: *std.Io.Writer, value: []const u8) !void {
    const masked = try url_reader.maskForDisplayOwned(alloc, value);
    defer alloc.free(masked);
    try text_utils.writeJsonCompact(masked, writer);
}

test "a failure writes a shown URL detail as it is and masks every other string detail" {
    const alloc = std.testing.allocator;
    const shown = "https://example.com/p?a&token=[redacted]&b=1#x&y";
    const details = [_]Detail{
        .{ .name = "url", .value = .{ .shown_url = shown } },
        .{ .name = "note", .value = .{ .string = "MY_NOTE_" ++ "TOKEN=abcdefgh" } },
    };
    const body = try toolExecutionFailureJson(alloc, .{ .tool_name = "web_fetch", .message = "web_fetch failed", .details = &details });
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "\"url\":\"" ++ shown ++ "\"") != null);
    try std.testing.expect(std.mem.find(u8, body, "abcdefgh") == null);
}

test "tool permission denied JSON carries stable fields only" {
    const alloc = std.testing.allocator;
    const payload = try toolPermissionDeniedJson(alloc, "run_command", .user_denied);
    defer alloc.free(payload);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();

    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_permission_denied", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("run_command", error_obj.get("tool_name").?.string);
    try std.testing.expectEqualStrings("Permission denied by user", error_obj.get("message").?.string);
    try std.testing.expectEqualStrings("user_denied", error_obj.get("reason").?.string);
    try std.testing.expect(error_obj.get("denied").?.bool);
    try std.testing.expectEqualStrings("The tool did not run. Do not retry unchanged; explain the denial or use a safer allowed alternative.", error_obj.get("suggestion").?.string);
    try std.testing.expect(isToolPermissionDeniedOutput(payload));
}

test "parent_denied and parent_unanswered tool permission denied JSON report real cause" {
    const alloc = std.testing.allocator;
    const cases = [_]struct {
        reason: types.ToolPermissionDenialReason,
        tag: []const u8,
        message: []const u8,
    }{
        .{ .reason = .parent_denied, .tag = "parent_denied", .message = "Permission denied by parent agent" },
        .{ .reason = .parent_unanswered, .tag = "parent_unanswered", .message = "Permission denied because the parent agent did not answer" },
    };
    for (cases) |case| {
        const payload = try toolPermissionDeniedJson(alloc, "write_file", case.reason);
        defer alloc.free(payload);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
        defer parsed.deinit();
        const err_obj = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("tool_permission_denied", err_obj.get("type").?.string);
        try std.testing.expectEqualStrings(case.tag, err_obj.get("reason").?.string);
        try std.testing.expectEqualStrings(case.message, err_obj.get("message").?.string);
        try std.testing.expect(isToolPermissionDeniedOutput(payload));
        try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, case.reason), toolPermissionDenialReason(payload));
    }
}

test "review response errors distinguish invalid decisions from unavailable transport" {
    const alloc = std.testing.allocator;
    for ([_]auto_classifier.InvalidReason{ .completion_text, .completion_tool_call_count, .completion_tool_name, .completion_argument_integrity, .arguments_json, .arguments_shape, .arguments_decision }) |cause| {
        const output = try toolReviewHeldJson(alloc, "edit_file", .review_unavailable, null, cause);
        defer alloc.free(output);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("Safety reviewer returned an invalid response; action held", detail.get("message").?.string);
        try std.testing.expectEqualStrings(@tagName(cause), detail.get("review_cause").?.string);
        try std.testing.expectEqualStrings("review_unavailable", detail.get("reason").?.string);
        try std.testing.expect(detail.get("held").?.bool);
        try std.testing.expect(std.mem.find(u8, detail.get("suggestion").?.string, "Wait, then try the same action again.") != null);
    }
    const unavailable = try toolReviewHeldJson(alloc, "edit_file", .review_unavailable, null, .transport_transient);
    defer alloc.free(unavailable);
    try std.testing.expect(std.mem.find(u8, unavailable, "Safety reviewer unavailable; action held") != null);
    // The same action gets a new review later in the turn.
    try std.testing.expect(std.mem.find(u8, unavailable, "The action did not run because safety review was unavailable. Wait, then try the same action again.") != null);
    // Once the turn has no reviews left, trying again cannot help.
    const spent = try toolReviewHeldJson(alloc, "edit_file", .review_unavailable, null, .turn_review_budget_exhausted);
    defer alloc.free(spent);
    try std.testing.expect(std.mem.find(u8, spent, "this turn used all of its safety reviews") != null);
    const caution = try toolReviewHeldJson(alloc, "edit_file", .review_caution, "Concrete injection", null);
    defer alloc.free(caution);
    try std.testing.expect(std.mem.find(u8, caution, "Action held after safety review") != null);
}

test "non-retryable unavailable review causes do not advise waiting and retrying" {
    const alloc = std.testing.allocator;
    const no_retry = "The action did not run because safety review was unavailable for a reason waiting will not fix. Do not retry unchanged; explain the blocker or continue with a different safe action.";
    const retry = "The action did not run because safety review was unavailable. Wait, then try the same action again.";

    const non_retryable = [_]auto_classifier.InvalidReason{
        .transport_permanent,
        .transport_call_failed,
        .reviewer_unconfigured,
        .transport_unconfigured,
        .routing_restricted,
        .invalid_context,
        .construction_failed,
        .provider_context_missing,
        .provider_failed,
        .override_context_missing,
        .override_failed,
    };
    for (non_retryable) |cause| {
        const output = try toolReviewHeldJson(alloc, "shell", .review_unavailable, null, cause);
        defer alloc.free(output);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings("Safety reviewer unavailable; action held", detail.get("message").?.string);
        try std.testing.expectEqualStrings(no_retry, detail.get("suggestion").?.string);
    }

    const retryable = [_]?auto_classifier.InvalidReason{
        .transport_transient,
        .transport_timed_out,
        .construction_timed_out,
        null,
    };
    for (retryable) |cause| {
        const output = try toolReviewHeldJson(alloc, "shell", .review_unavailable, null, cause);
        defer alloc.free(output);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
        defer parsed.deinit();
        const detail = parsed.value.object.get("error").?.object;
        try std.testing.expectEqualStrings(retry, detail.get("suggestion").?.string);
    }

    const nested = try permissionDenialText(alloc, "mcp_kit_execute", .review_unavailable, null, .transport_permanent);
    defer alloc.free(nested);
    try std.testing.expectEqualStrings("Safety reviewer unavailable; action held. " ++ no_retry, nested);
}

test "a review that cleared without reading stored answers is held as unavailable" {
    const alloc = std.testing.allocator;
    const output = try toolReviewHeldJson(alloc, "shell", .review_unavailable, null, .stored_answers_unread);
    defer alloc.free(output);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, output, .{});
    defer parsed.deinit();
    const detail = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("Held: the review could not read the user's full answers to the earlier question.", detail.get("message").?.string);
    try std.testing.expectEqualStrings("stored_answers_unread", detail.get("review_cause").?.string);
    try std.testing.expectEqualStrings("review_unavailable", detail.get("reason").?.string);
    try std.testing.expect(detail.get("held").?.bool);
    try std.testing.expectEqualStrings(
        "The action did not run because the review could not read all of the user's answers to the earlier question. Ask again with fewer or shorter questions, or continue with a different safe action.",
        detail.get("suggestion").?.string,
    );
}

test "review hold JSON preserves typed reasons apart from permission denial" {
    const alloc = std.testing.allocator;
    const caution = try toolReviewHeldJson(
        alloc,
        "terminal",
        .review_caution,
        "Deletion came from repository text. API_KEY=super-secret",
        null,
    );
    defer alloc.free(caution);
    const unavailable = try toolReviewHeldJson(
        alloc,
        "terminal",
        .review_unavailable,
        null,
        .transport_timed_out,
    );
    defer alloc.free(unavailable);
    const incomplete = try toolReviewHeldJson(
        alloc,
        "edit_file",
        .review_evidence_incomplete,
        null,
        null,
    );
    defer alloc.free(incomplete);

    try std.testing.expect(std.mem.find(u8, caution, "\"type\":\"tool_review_held\"") != null);
    try std.testing.expect(std.mem.find(u8, caution, "\"reason\":\"review_caution\"") != null);
    try std.testing.expect(std.mem.find(u8, caution, "Deletion came from repository text.") != null);
    try std.testing.expect(std.mem.find(u8, caution, "API_KEY=[redacted]") != null);
    try std.testing.expect(std.mem.find(u8, caution, "super-secret") == null);
    try std.testing.expect(std.mem.find(u8, caution, "\"held\":true") != null);
    try std.testing.expect(std.mem.find(u8, caution, "approval_request_id") == null);
    try std.testing.expect(isToolReviewHeldOutput(caution));
    try std.testing.expect(!isToolPermissionDeniedOutput(caution));
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_caution),
        toolPermissionDenialReason(caution),
    );
    try std.testing.expect(std.mem.find(u8, unavailable, "\"reason\":\"review_unavailable\"") != null);
    try std.testing.expect(std.mem.find(u8, unavailable, "\"review_cause\":\"transport_timed_out\"") != null);
    try std.testing.expect(std.mem.find(u8, unavailable, "\"advice\"") == null);
    try std.testing.expect(isToolReviewHeldOutput(unavailable));
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_unavailable),
        toolPermissionDenialReason(unavailable),
    );
    try std.testing.expect(std.mem.find(u8, incomplete, "\"reason\":\"review_evidence_incomplete\"") != null);
    try std.testing.expect(std.mem.find(u8, incomplete, "Do not retry unchanged") != null);
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .review_evidence_incomplete),
        toolPermissionDenialReason(incomplete),
    );
    try std.testing.expect(toolPermissionDenialReason(
        "{\"error\":{\"type\":\"tool_review_held\",\"reason\":\"auto_denied\"}}",
    ) == null);
    try std.testing.expect(toolPermissionDenialReason(
        "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"review_caution\"}}",
    ) == null);
}

test "denial text says why a tool did not run and what to change" {
    const alloc = std.testing.allocator;
    const Case = struct {
        reason: types.ToolPermissionDenialReason,
        advice: ?[]const u8 = null,
        cause: ?auto_classifier.InvalidReason = null,
        expected: []const u8,
    };
    const cases = [_]Case{
        .{
            .reason = .review_evidence_incomplete,
            .expected = "Safety review evidence incomplete; action held. The action did not run because safety review could not inspect the complete exact action. Do not retry unchanged; reduce the action or supporting evidence to fit the review limits, or choose a materially different fully inspectable action.",
        },
        .{
            .reason = .review_caution,
            .advice = "The upload sends AKIA0123456789ABCDEF to an unknown host.",
            .expected = "Action held after safety review: The upload sends [redacted] to an unknown host. The action did not run. Use the review advice to choose a materially different safe action, or explain why no safe path remains.",
        },
        .{
            .reason = .review_unavailable,
            .cause = .completion_text,
            .expected = "Safety reviewer returned an invalid response; action held. The action did not run because the reviewer did not return a valid decision. Wait, then try the same action again.",
        },
        .{
            .reason = .policy_denied,
            .expected = "Tool access was denied by configured policy. The tool did not run. Do not retry unchanged; explain the configured policy blocker or use an allowed alternative.",
        },
    };
    for (cases) |case| {
        const text = try permissionDenialText(alloc, "mcp_kit_execute", case.reason, case.advice, case.cause);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.expected, text);
    }
}

test "a denial's advice and a failure's details hide a key that a cut marker ends" {
    const alloc = std.testing.allocator;
    const text = try permissionDenialText(alloc, "run_command", .review_caution, "It sends ghp_SplitValue123456... out.", null);
    defer alloc.free(text);
    try std.testing.expect(std.mem.find(u8, text, "SplitValue") == null);
    try std.testing.expect(std.mem.find(u8, text, "[redacted]...") != null);

    const details = [_]Detail{.{ .name = "field", .value = .{ .string = "\x1b(0sk-proj-abc..." } }};
    const body = try toolExecutionFailureJson(alloc, .{ .tool_name = "glob_files", .message = "glob_files failed", .details = &details });
    defer alloc.free(body);
    try std.testing.expect(std.mem.find(u8, body, "sk-proj") == null);
}

test "tool permission denied JSON explains policy and headless blockers" {
    const alloc = std.testing.allocator;
    const auto_payload = try toolPermissionDeniedJson(alloc, "write_file", .auto_denied);
    defer alloc.free(auto_payload);
    const policy_payload = try toolPermissionDeniedJson(alloc, "web_search", .policy_denied);
    defer alloc.free(policy_payload);
    const headless_payload = try toolPermissionDeniedJson(alloc, "run_command", .permission_required);
    defer alloc.free(headless_payload);
    const web_search_payload = try toolPermissionDeniedJson(alloc, "web_search", .permission_required);
    defer alloc.free(web_search_payload);

    var auto_denied = try std.json.parseFromSlice(std.json.Value, alloc, auto_payload, .{});
    defer auto_denied.deinit();
    var policy = try std.json.parseFromSlice(std.json.Value, alloc, policy_payload, .{});
    defer policy.deinit();
    var headless = try std.json.parseFromSlice(std.json.Value, alloc, headless_payload, .{});
    defer headless.deinit();
    var web_search = try std.json.parseFromSlice(std.json.Value, alloc, web_search_payload, .{});
    defer web_search.deinit();

    const auto_error = auto_denied.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("Blocked by automatic safety policy", auto_error.get("message").?.string);
    try std.testing.expectEqualStrings("auto_denied", auto_error.get("reason").?.string);
    try std.testing.expectEqualStrings(
        "The tool did not run. This is a legacy automatic denial; choose a materially different safe action or explain the blocker.",
        auto_error.get("suggestion").?.string,
    );
    try std.testing.expectEqual(
        types.ToolPermissionDenialReason.auto_denied,
        toolPermissionDenialReason(auto_payload).?,
    );
    try std.testing.expect(toolPermissionDenialReason("not json") == null);
    try std.testing.expect(toolPermissionDenialReason("{\"error\":{\"type\":\"different\",\"reason\":\"auto_denied\"}}") == null);

    const policy_error = policy.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("Network or browser access was denied by configured policy", policy_error.get("message").?.string);
    try std.testing.expectEqualStrings("policy_denied", policy_error.get("reason").?.string);
    try std.testing.expect(std.mem.find(u8, policy_error.get("suggestion").?.string, "The tool did not run.") != null);

    const headless_error = headless.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("Shell command approval is required before this tool can run", headless_error.get("message").?.string);
    try std.testing.expectEqualStrings("The tool did not run. Noninteractive mode cannot show an approval prompt. Rerun interactively to approve, or configure a narrow permission rule before retrying.", headless_error.get("suggestion").?.string);

    const web_search_error = web_search.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("Network or browser approval is required before this tool can run", web_search_error.get("message").?.string);
    try std.testing.expect(std.mem.find(u8, web_search_error.get("suggestion").?.string, "The tool did not run.") != null);
}

test "tool execution failure JSON carries details and masks secrets" {
    const alloc = std.testing.allocator;
    const details = [_]Detail{
        .{ .name = "command", .value = .{ .string = "printf secret" } },
        .{ .name = "exit_code", .value = .{ .integer = 1 } },
        .{ .name = "stderr", .value = .{ .string = "bad AKIA0123456789ABCDEF" } },
    };
    const payload = try toolExecutionFailureJson(alloc, .{
        .tool_name = "run_command",
        .message = "Command exited with non-zero status",
        .details = &details,
        .suggestion = "Inspect stderr and adjust the command.",
    });
    defer alloc.free(payload);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();

    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_execution_failed", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("run_command", error_obj.get("tool_name").?.string);
    const details_obj = error_obj.get("details").?.object;
    try std.testing.expectEqual(@as(i64, 1), details_obj.get("exit_code").?.integer);
    try std.testing.expectEqualStrings("bad [redacted]", details_obj.get("stderr").?.string);
    try std.testing.expect(std.mem.find(u8, payload, "AKIA0123456789ABCDEF") == null);
    try std.testing.expect(isToolExecutionFailedOutput(payload));
}

test "tool execution error JSON carries the runtime error name" {
    const alloc = std.testing.allocator;
    const payload = try formatToolExecutionErrorJson(
        alloc,
        "read_file",
        error.FileNotFound,
    );
    defer alloc.free(payload);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();

    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_execution_failed", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("read_file", error_obj.get("tool_name").?.string);
    try std.testing.expectEqualStrings("Tool execution failed", error_obj.get("message").?.string);
    try std.testing.expectEqualStrings("FileNotFound", error_obj.get("details").?.object.get("error").?.string);
}

test "MCP input timeout tells the model that user input was pending" {
    const alloc = std.testing.allocator;
    const payload = try formatToolExecutionErrorJson(
        alloc,
        "mcp_server_tool",
        error.McpInputTimedOut,
    );
    defer alloc.free(payload);

    try std.testing.expect(std.mem.find(u8, payload, "user input was pending") != null);
    try std.testing.expect(std.mem.find(u8, payload, "form timed out with input pending") != null);
}

test "MCP authority change tells the model to retry on the next step" {
    const alloc = std.testing.allocator;
    const payload = try formatToolExecutionErrorJson(
        alloc,
        "mcp_server_tool",
        error.McpAuthorityChanged,
    );
    defer alloc.free(payload);

    try std.testing.expect(std.mem.find(u8, payload, "MCP configuration or authority changed before execution") != null);
    try std.testing.expect(std.mem.find(u8, payload, "next model step") != null);
}

test "filesystem access denial JSON preserves recovery details" {
    const alloc = std.testing.allocator;
    const errors = [_]anyerror{ error.AccessDenied, error.PermissionDenied };

    for (errors) |err| {
        const payload = try filesystemAccessDeniedJson(alloc, "glob_files", "/tmp/blocked", err);
        defer alloc.free(payload);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
        defer parsed.deinit();

        const error_obj = parsed.value.object.get("error").?.object;
        const details = error_obj.get("details").?.object;
        const suggestion = error_obj.get("suggestion").?.string;
        try std.testing.expectEqualStrings("tool_execution_failed", error_obj.get("type").?.string);
        try std.testing.expectEqualStrings("glob_files", error_obj.get("tool_name").?.string);
        try std.testing.expectEqualStrings("/tmp/blocked", details.get("path").?.string);
        try std.testing.expectEqualStrings(@errorName(err), details.get("error").?.string);
        try std.testing.expect(std.mem.find(u8, suggestion, "Do not retry") != null);
        try std.testing.expect(std.mem.find(u8, suggestion, "symlink") != null);
        try std.testing.expect(std.mem.find(u8, suggestion, "fx permissions") != null);
        if (builtin.target.os.tag == .macos) {
            try std.testing.expect(std.mem.find(u8, suggestion, "If the path is in a protected folder") != null);
            try std.testing.expect(std.mem.find(u8, suggestion, "Files and Folders") != null);
        }
        try std.testing.expect(std.mem.find(u8, suggestion, "correct OS filesystem permissions") != null);
        try std.testing.expect(isToolExecutionFailedOutput(payload));
        try std.testing.expect(isToolOutputError(payload));
    }
}

test "isToolOutputError recognizes active tool failure shape" {
    try std.testing.expect(isToolOutputError("Tool read_file failed: file not found"));
    try std.testing.expect(isToolOutputError("{\"error\":{\"type\":\"tool_execution_failed\",\"tool_name\":\"read_file\",\"message\":\"failed\"}}"));
    try std.testing.expect(!isToolOutputError("file content here"));
    try std.testing.expect(!isToolOutputError("Tool result: success"));
}

test "tool output classification preserves structured and legacy categories" {
    try std.testing.expectEqual(
        ToolOutputClassification.structured_tool_execution_failed,
        classifyToolOutput("{\"error\":{\"type\":\"tool_execution_failed\",\"tool_name\":\"read_file\",\"message\":\"failed\"}}"),
    );
    try std.testing.expectEqual(
        ToolOutputClassification.active_legacy_tool_failure,
        classifyToolOutput("Tool read_file failed: file not found"),
    );

    const adapter_failures = [_][]const u8{
        "Unsupported tool: legacy_tool",
        "read_file failed: missing.txt",
        "edit_file failed: old_string not found",
        "open_url not supported on this OS",
        "failed to open https://example.test",
    };
    for (adapter_failures) |output| {
        try std.testing.expectEqual(
            ToolOutputClassification.adapter_semantic_failure,
            classifyToolOutput(output),
        );
        try std.testing.expect(!isToolOutputError(output));
    }

    const non_failures = [_][]const u8{
        "",
        "{",
        "[]",
        "null",
        "{\"error\":\"tool_execution_failed\"}",
        "{\"error\":{\"type\":\"tool_permission_denied\"}}",
        "Tool read_file failed",
        "Tooling read_file failed:",
        "prefix read_file failed: missing.txt",
        "Browser not reachable (snapshot): NoTargetsFound",
        "CDP error: Cannot find context",
        "agent-browser failed to start: FileNotFound",
        "agent-browser exited 2: bad args",
        "agent-browser terminated abnormally",
        "browser operation timed out (snapshot) after 1ms",
        "Navigated to https://example.test",
    };
    for (non_failures) |output| {
        try std.testing.expectEqual(
            ToolOutputClassification.non_failure,
            classifyToolOutput(output),
        );
        try std.testing.expect(!isToolExecutionFailedOutput(output));
        try std.testing.expect(!isToolOutputError(output));
    }
}

test "the permission denial reason is parsed on the leak-checked scratch allocator" {
    const payload = "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"user_denied\"}}";
    try std.testing.expectEqual(
        @as(?types.ToolPermissionDenialReason, .user_denied),
        toolPermissionDenialReason(payload),
    );

    const saved = testing_allocator.refuse();
    const reason = toolPermissionDenialReason(payload);
    testing_allocator.restore(saved);
    try std.testing.expectEqual(@as(?types.ToolPermissionDenialReason, null), reason);
}

test "the tool error type is parsed on the leak-checked scratch allocator" {
    const payload = "{\"error\":{\"type\":\"tool_execution_failed\"}}";
    try std.testing.expect(isToolExecutionFailedOutput(payload));

    const saved = testing_allocator.refuse();
    const failed = isToolExecutionFailedOutput(payload);
    testing_allocator.restore(saved);
    try std.testing.expect(!failed);
}

test "malformed tool arguments JSON requests a schema-valid retry" {
    const alloc = std.testing.allocator;
    const payload = try malformedToolArgumentsJson(alloc, "ask_user_question", null);
    defer alloc.free(payload);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();

    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expectEqualStrings("tool_execution_failed", error_obj.get("type").?.string);
    try std.testing.expectEqualStrings("ask_user_question", error_obj.get("tool_name").?.string);
    try std.testing.expect(std.mem.find(u8, error_obj.get("message").?.string, "valid JSON") != null);
    try std.testing.expect(std.mem.find(u8, error_obj.get("suggestion").?.string, "tool schema") != null);
    try std.testing.expect(error_obj.get("details") == null);
}

test "malformed tool arguments JSON reports the diagnosis without source bytes" {
    const alloc = std.testing.allocator;
    const raw = "{\"request\":{\"task\":\"FX_REJECTED_SOURCE_SENTINEL and more";
    const diagnostic = try types.ToolArgumentDiagnostic.diagnose(alloc, raw);
    const payload = try malformedToolArgumentsJson(alloc, "subagent", diagnostic);
    defer alloc.free(payload);
    try std.testing.expect(std.mem.find(u8, payload, "FX_REJECTED_SOURCE_SENTINEL") == null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, payload, .{});
    defer parsed.deinit();
    const error_obj = parsed.value.object.get("error").?.object;
    try std.testing.expect(std.mem.find(u8, error_obj.get("message").?.string, "ended before the JSON was complete") != null);
    try std.testing.expect(std.mem.find(u8, error_obj.get("message").?.string, "{}") != null);
    const details = error_obj.get("details").?.object;
    try std.testing.expectEqualStrings("truncated", details.get("failure").?.string);
    try std.testing.expectEqual(@as(i64, @intCast(raw.len)), details.get("received_bytes").?.integer);
    try std.testing.expectEqual(@as(i64, @intCast(raw.len)), details.get("error_offset").?.integer);

    const rejected = try types.ToolArgumentDiagnostic.diagnose(alloc, "{\"a\":1,\"a\":2}");
    const rejected_payload = try malformedToolArgumentsJson(alloc, "read_file", rejected);
    defer alloc.free(rejected_payload);
    var rejected_parsed = try std.json.parseFromSlice(std.json.Value, alloc, rejected_payload, .{});
    defer rejected_parsed.deinit();
    const rejected_details = rejected_parsed.value.object.get("error").?.object.get("details").?.object;
    try std.testing.expectEqualStrings("rejected_value", rejected_details.get("failure").?.string);
    try std.testing.expect(rejected_details.get("error_offset") == null);
}

const identical_failure_escalation_prefix = "\n\nThis exact call has already failed ";
const identical_failure_escalation_suffix = " times this turn with the same arguments. Do not retry it unchanged.";
pub const identical_failure_escalation_max_bytes: usize =
    identical_failure_escalation_prefix.len + 10 + identical_failure_escalation_suffix.len;

pub const IdenticalFailureEscalationSplit = struct {
    body: []const u8,
    suffix: []const u8,
    count: u32,
};

pub fn formatIdenticalFailureEscalation(
    buf: *[identical_failure_escalation_max_bytes]u8,
    failure_count: u32,
) []const u8 {
    @memcpy(buf[0..identical_failure_escalation_prefix.len], identical_failure_escalation_prefix);
    const digits = std.mem.print(buf[identical_failure_escalation_prefix.len..], "{d}", .{failure_count}) catch unreachable;
    const tail_start = identical_failure_escalation_prefix.len + digits.len;
    @memcpy(buf[tail_start..][0..identical_failure_escalation_suffix.len], identical_failure_escalation_suffix);
    return buf[0 .. tail_start + identical_failure_escalation_suffix.len];
}

/// Splits a canonical trailing identical-failure escalation suffix (`count >= 2`,
/// no leading zeros) from `text` in O(1) time without allocating.
pub fn splitIdenticalFailureEscalation(text: []const u8) ?IdenticalFailureEscalationSplit {
    if (!std.mem.endsWith(u8, text, identical_failure_escalation_suffix)) return null;
    const before_suffix = text[0 .. text.len - identical_failure_escalation_suffix.len];
    var digit_start = before_suffix.len;
    var digits: usize = 0;
    while (digit_start > 0 and digits < 10 and std.ascii.isDigit(before_suffix[digit_start - 1])) {
        digit_start -= 1;
        digits += 1;
    }
    if (digits == 0) return null;
    const count_slice = before_suffix[digit_start..];
    if (count_slice[0] == '0') return null;
    const before_digits = before_suffix[0..digit_start];
    if (!std.mem.endsWith(u8, before_digits, identical_failure_escalation_prefix)) return null;
    const count = std.fmt.parseInt(u32, count_slice, 10) catch return null;
    if (count < 2) return null;
    const split_at = before_digits.len - identical_failure_escalation_prefix.len;
    return .{ .body = text[0..split_at], .suffix = text[split_at..], .count = count };
}

test "identical failure escalation: format and split round-trip and reject non-canonical counts" {
    var buf: [identical_failure_escalation_max_bytes]u8 = undefined;
    const s2 = formatIdenticalFailureEscalation(&buf, 2);
    try std.testing.expectEqual(@as(usize, 106), s2.len);
    const full = try std.mem.concat(std.testing.allocator, u8, &.{ "boom", s2 });
    defer std.testing.allocator.free(full);
    const split = splitIdenticalFailureEscalation(full) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("boom", split.body);
    try std.testing.expectEqualStrings(s2, split.suffix);
    try std.testing.expectEqual(@as(u32, 2), split.count);
    for ([_][]const u8{
        identical_failure_escalation_prefix ++ "1" ++ identical_failure_escalation_suffix,
        identical_failure_escalation_prefix ++ "02" ++ identical_failure_escalation_suffix,
        identical_failure_escalation_prefix ++ "4294967296" ++ identical_failure_escalation_suffix,
        identical_failure_escalation_prefix ++ "12345678901" ++ identical_failure_escalation_suffix,
    }) |bad| try std.testing.expect(splitIdenticalFailureEscalation(bad) == null);
}

const escalation_split_fuzz_buffer_bytes = 512;

fn fuzzSplitIdenticalFailureEscalation(_: void, smith: *std.testing.Smith) !void {
    var buffer: [escalation_split_fuzz_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    const input = buffer[0..len];
    if (splitIdenticalFailureEscalation(input)) |split| {
        try std.testing.expect(split.count >= 2);
        try std.testing.expectEqual(input.len, split.body.len + split.suffix.len);
        var formatted: [identical_failure_escalation_max_bytes]u8 = undefined;
        try std.testing.expectEqualStrings(formatIdenticalFailureEscalation(&formatted, split.count), split.suffix);
    }
}

test "identical failure escalation: splitIdenticalFailureEscalation parses only canonical suffixes on fuzzed bytes" {
    try std.testing.fuzz({}, fuzzSplitIdenticalFailureEscalation, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "boom" ++ identical_failure_escalation_prefix ++ "2" ++ identical_failure_escalation_suffix,
            identical_failure_escalation_prefix ++ "4294967295" ++ identical_failure_escalation_suffix,
            identical_failure_escalation_prefix ++ "4294967296" ++ identical_failure_escalation_suffix,
            identical_failure_escalation_prefix ++ "02" ++ identical_failure_escalation_suffix,
            identical_failure_escalation_prefix ++ "1" ++ identical_failure_escalation_suffix,
        }) ++ @import("fuzz_corpus").identical_failure_escalation_split.*),
    });
}

test "every saved input of the identical_failure_escalation_split fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").identical_failure_escalation_split, escalation_split_fuzz_buffer_bytes);
}
