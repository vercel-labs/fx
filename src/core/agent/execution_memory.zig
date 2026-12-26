const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const message = @import("../shared/message.zig");
const text_utils = @import("../shared/text_utils.zig");
const url_reader = @import("../shared/url_reader.zig");
const json_depth = @import("../shared/json_depth.zig");
const types = @import("../shared/types.zig");
const tool_dispatch = @import("../tooling/tool_dispatch.zig");
const toolbox = @import("../tooling/toolbox.zig");

const Allocator = std.mem.Allocator;
const ToolCall = types.ToolCall;

pub fn makePersistedToolResult(
    alloc: Allocator,
    tool_call_id_src: []const u8,
    tool_name_src: []const u8,
    status: types.PersistedToolStatus,
    output_src: []const u8,
    memory: ?types.ToolResultMemory,
) !types.PersistedToolResult {
    const tool_call_id = try durableIdentifier(alloc, tool_call_id_src);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, tool_name_src);
    errdefer alloc.free(tool_name);
    const output = try alloc.dupe(u8, output_src);
    errdefer alloc.free(output);
    const output_handle = if (memory) |info| if (info.output_handle) |handle| try alloc.dupe(u8, handle) else null else null;
    errdefer if (output_handle) |handle| alloc.free(handle);
    const preview = if (memory) |info| if (info.preview) |text| try alloc.dupe(u8, text) else null else null;
    errdefer if (preview) |text| alloc.free(text);
    const command_output_replay = if (memory) |info| if (info.command_output_replay) |replay|
        try types.dupeCommandOutputReplay(alloc, replay)
    else
        null else null;
    errdefer if (command_output_replay) |replay| types.freeCommandOutputReplay(alloc, replay);
    const tool_image_handle = if (memory) |info| if (info.tool_image_handle) |handle| try alloc.dupe(u8, handle) else null else null;
    errdefer if (tool_image_handle) |handle| alloc.free(handle);
    const tool_images = if (memory) |info| if (tool_image_handle == null) try types.dupeToolImages(alloc, info.tool_images) else try alloc.alloc(types.ToolImage, 0) else try alloc.alloc(types.ToolImage, 0);
    errdefer types.freeToolImages(alloc, tool_images);
    const opened_record = try types.dupeOpenedRecord(alloc, if (memory) |info| info.opened_record else null);
    errdefer types.freeOpenedRecord(alloc, opened_record);
    const display_output = if (memory) |info| if (info.display_output) |value| try alloc.dupe(u8, value) else null else null;
    errdefer if (display_output) |value| alloc.free(value);
    var result: types.PersistedToolResult = .{
        .tool_images = tool_images,
        .tool_image_handle = tool_image_handle,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .status = status,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .output_bytes = if (memory) |info| info.output_bytes else output_src.len,
        .stored_output_bytes = if (memory) |info| info.stored_output_bytes else output.len,
        .truncated = if (memory) |info| info.truncated else false,
        .provider_native = false,
        .review_feedback = if (memory) |info| info.review_feedback else false,
        .created_at_ms = io_mod.milliTimestamp(),
        .command_output_replay = command_output_replay,
        .command_process_presentation = if (memory) |info| info.command_process_presentation else null,
        .terminal_action_presentation = if (memory) |info| info.terminal_action_presentation else null,
        .subagent_started = if (memory) |info| info.subagent_started else false,
        .opened_record = opened_record,
        .display_output = display_output,
        .view_cap_bytes = if (memory) |info| info.view_cap_bytes else null,
    };
    if (memory) |info| {
        if (info.committed_file_presentation) |presentation| {
            result.committed_file_presentation = dupeCommittedFilePresentation(
                alloc,
                presentation,
            ) catch |err| blk: {
                debug_trace.logf(
                    "session",
                    "committed file resume presentation unavailable call_id={s} err={s}",
                    .{ tool_call_id_src, @errorName(err) },
                );
                break :blk null;
            };
        }
    }
    return result;
}

pub fn buildNormalChatExecutionMemory(
    alloc: Allocator,
    messages: []const types.ChatMessage,
) !types.ExecutionMemory {
    return buildNormalExecutionMemory(ChatMessageAdapter, alloc, messages);
}

test "completed tool exchange retains provider replay with its assistant" {
    const alloc = std.testing.allocator;
    const state = types.ProviderReplay{
        .source = .{ .provider = .gateway, .model = "test/model" },
        .parts_json = "[{\"type\":\"reasoning\",\"text\":\"\",\"providerOptions\":{\"openai\":{\"reasoningEncryptedContent\":\"opaque\"}}}]",
    };
    const calls = [_]ToolCall{.{ .id = "read", .name = "read_file", .arguments_json = "{ \"path\": \"file\" }" }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = &calls, .provider_replay = state },
        .{ .role = .tool, .tool_call_id = "read", .tool_name = "read_file", .content = "contents", .tool_result_status = .success },
    };
    const execution = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    const stored = execution.tool_steps[0].provider_replay orelse return error.TestExpectedProviderReplay;
    try std.testing.expectEqualStrings(state.parts_json, stored.parts_json);
    try std.testing.expectEqualStrings(state.source.model, stored.source.model);
    try std.testing.expect(stored.parts_json.ptr != state.parts_json.ptr);
}

fn buildNormalMessageExecutionMemory(
    alloc: Allocator,
    messages: []const message.Message,
) !types.ExecutionMemory {
    return buildNormalExecutionMemory(MessageAdapter, alloc, messages);
}

fn dupeCompletedPersistedToolCalls(
    alloc: Allocator,
    calls: []const ToolCall,
    results: []const types.PersistedToolResult,
) ![]ToolCall {
    if (calls.len == 0 or results.len == 0) return &.{};

    var copy: std.ArrayList(ToolCall) = .empty;
    errdefer {
        for (copy.items) |call| types.freeToolCall(alloc, call);
        copy.deinit(alloc);
    }
    for (calls) |call| {
        const completed = blk: {
            const durable_id = try durableIdentifier(alloc, call.id);
            defer alloc.free(durable_id);
            break :blk hasPersistedResultForCall(results, durable_id);
        };
        if (!completed) continue;

        const duplicated = try dupePersistedToolCall(alloc, call);
        copy.append(alloc, duplicated) catch |err| {
            types.freeToolCall(alloc, duplicated);
            return err;
        };
    }
    return copy.toOwnedSlice(alloc);
}

/// Display-only projection: masks secret-shaped spans, whole or ended by a
/// cut marker, and each URL whose host holds a key
/// (`url_reader.hideUrlsWithKeyHosts`), and returns an owned copy. Persisted
/// history must use verbatim copies instead.
pub fn maskTextForDisplay(alloc: Allocator, text: []const u8) ![]u8 {
    return url_reader.maskForDisplayOwned(alloc, text);
}

fn dupeCommittedFilePresentation(
    alloc: Allocator,
    presentation: types.CommittedFilePresentation,
) !types.CommittedFilePresentation {
    const path = try alloc.dupe(u8, presentation.path);
    errdefer alloc.free(path);
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, presentation.lines.len);
    errdefer alloc.free(lines);
    var copied_lines: usize = 0;
    errdefer {
        for (lines[0..copied_lines]) |line| alloc.free(@constCast(line.text));
    }
    for (presentation.lines, 0..) |line, index| {
        lines[index] = .{
            .kind = line.kind,
            .old_line = line.old_line,
            .new_line = line.new_line,
            .text = try alloc.dupe(u8, line.text),
        };
        copied_lines += 1;
    }
    const previous_content = if (presentation.previous_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (previous_content) |content| alloc.free(content);
    const after_content = if (presentation.after_content) |content|
        try alloc.dupe(u8, content)
    else
        null;
    errdefer if (after_content) |content| alloc.free(content);
    const lifecycle_id: ?types.ToolLifecycleId = if (presentation.lifecycle_id) |id| .{
        .turn_id = id.turn_id,
        .step_id = id.step_id,
        .call_id = try durableIdentifier(alloc, id.call_id),
    } else null;
    errdefer if (lifecycle_id) |id| alloc.free(@constCast(id.call_id));
    const content_handle = if (presentation.content_handle) |handle|
        try alloc.dupe(u8, handle)
    else
        null;
    errdefer if (content_handle) |handle| alloc.free(handle);
    const review_lines = if (presentation.review_lines) |rows|
        try types.dupeCommittedFilePresentationLines(alloc, rows)
    else
        null;
    return .{
        .path = path,
        .kind = presentation.kind,
        .lines = lines,
        .additions = presentation.additions,
        .deletions = presentation.deletions,
        .truncated = presentation.truncated,
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
        .review_lines = review_lines,
    };
}

fn appendFileEvidenceForTool(
    alloc: Allocator,
    files: *std.ArrayList(types.FileEvidence),
    call: ToolCall,
    status: types.PersistedToolStatus,
    memory: ?types.ToolResultMemory,
) !void {
    const action = fileEvidenceActionForTool(call.name);
    if (action == .unknown) return;

    // The arguments parse in scratch: `alloc` is often the turn's arena,
    // which frees nothing until the turn ends, and the evidence copies what
    // it keeps.
    var scratch = std.heap.ArenaAllocator.init(tool_dispatch.presentation_scratch_allocator);
    defer scratch.deinit();
    const parsed = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), call.arguments_json, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return,
    };
    if (parsed != .object) return;
    const object = parsed.object;

    const path = switch (action) {
        .search => non_empty_string_field(object, "path") orelse
            non_empty_string_field(object, "directory") orelse
            non_empty_string_field(object, "query") orelse
            ".",
        else => non_empty_string_field(object, "path") orelse return,
    };

    const evidence = try makeFileEvidence(
        alloc,
        call,
        path,
        action,
        status,
        memory,
    );
    var owns_evidence = true;
    errdefer if (owns_evidence) freeTransientFileEvidence(alloc, evidence);
    try files.append(alloc, evidence);
    owns_evidence = false;
}

fn markStaleFileEvidence(files: []types.FileEvidence) void {
    for (files, 0..) |file, i| {
        if (file.status != .success or !isMutationFileAction(file.action)) continue;
        var prior_index: usize = 0;
        while (prior_index < i) : (prior_index += 1) {
            if (files[prior_index].action != .read) continue;
            if (std.mem.eql(u8, files[prior_index].path, file.path)) {
                files[prior_index].stale = true;
            }
        }
    }
}

pub fn findToolCallById(calls: []const ToolCall, id: []const u8) ?ToolCall {
    for (calls) |call| {
        if (std.mem.eql(u8, call.id, id)) return call;
    }
    return null;
}

const ChatMessageAdapter = struct {
    fn standalone(value: Message) bool {
        return value.standalone_response or value.provider_replay != null;
    }
    pub const Message = types.ChatMessage;

    fn providerReplay(value: Message) ?types.ProviderReplay {
        return value.provider_replay;
    }

    fn isAssistant(value: Message) bool {
        return value.role == .assistant;
    }

    fn isTool(value: Message) bool {
        return value.role == .tool;
    }

    fn isUser(value: Message) bool {
        return value.role == .user;
    }

    fn isPermissionFeedback(value: Message) bool {
        return value.role == .user and value.permission_feedback;
    }

    fn isContextNote(value: Message) bool {
        return value.role == .system and value.context_note;
    }

    fn toolCalls(value: Message) []const ToolCall {
        return value.tool_calls;
    }

    fn toolCallId(value: Message) ?[]const u8 {
        return value.tool_call_id;
    }

    fn permissionFeedbackToolCallId(value: Message) ?[]const u8 {
        return value.permission_feedback_tool_call_id;
    }

    fn toolName(value: Message) ?[]const u8 {
        return value.tool_name;
    }

    fn toolResultStatus(value: Message) ?types.PersistedToolStatus {
        return value.tool_result_status;
    }

    fn toolResultMemory(value: Message) ?types.ToolResultMemory {
        return value.tool_result_memory;
    }

    fn toolResultCreatedAtMs(value: Message) ?i64 {
        return value.tool_result_created_at_ms;
    }

    fn content(value: Message) ?[]const u8 {
        return value.content;
    }
};

const MessageAdapter = struct {
    fn standalone(_: Message) bool {
        return false;
    }
    pub const Message = message.Message;

    fn providerReplay(_: Message) ?types.ProviderReplay {
        return null;
    }

    fn isAssistant(value: Message) bool {
        return value.role == .assistant;
    }

    fn isTool(value: Message) bool {
        return value.role == .tool;
    }

    fn isUser(value: Message) bool {
        return value.role == .user;
    }

    fn isPermissionFeedback(value: Message) bool {
        return value.role == .user and value.permission_feedback;
    }

    /// This message type carries no context notes.
    fn isContextNote(_: Message) bool {
        return false;
    }

    fn toolCalls(value: Message) []const ToolCall {
        return value.tool_calls;
    }

    fn toolCallId(value: Message) ?[]const u8 {
        return value.tool_call_id;
    }

    fn permissionFeedbackToolCallId(value: Message) ?[]const u8 {
        return value.permission_feedback_tool_call_id;
    }

    fn toolName(value: Message) ?[]const u8 {
        return value.tool_name;
    }

    fn toolResultStatus(value: Message) ?types.PersistedToolStatus {
        return value.tool_result_status;
    }

    fn toolResultMemory(value: Message) ?types.ToolResultMemory {
        return value.tool_result_memory;
    }

    fn toolResultCreatedAtMs(_: Message) ?i64 {
        return null;
    }

    fn content(value: Message) ?[]const u8 {
        return if (value.content) |content_value| content_value.asText() else null;
    }
};

fn buildNormalExecutionMemory(
    comptime Adapter: type,
    alloc: Allocator,
    messages: []const Adapter.Message,
) !types.ExecutionMemory {
    var tool_steps: std.ArrayList(types.ToolExecutionStep) = .empty;
    errdefer {
        for (tool_steps.items) |step| {
            freeTransientToolExecutionStep(alloc, step);
        }
        tool_steps.deinit(alloc);
    }
    var files: std.ArrayList(types.FileEvidence) = .empty;
    errdefer {
        for (files.items) |file| {
            freeTransientFileEvidence(alloc, file);
        }
        files.deinit(alloc);
    }

    var i: usize = 0;
    while (i < messages.len) {
        const msg = messages[i];
        const tool_calls = Adapter.toolCalls(msg);
        if (!Adapter.isAssistant(msg)) {
            i += 1;
            continue;
        }
        if (tool_calls.len == 0) {
            if (Adapter.standalone(msg)) {
                const assistant = if (Adapter.content(msg)) |content| try alloc.dupe(u8, content) else null;
                errdefer if (assistant) |text| alloc.free(text);
                const replay = try dupeUnchangedProviderReplay(alloc, Adapter.providerReplay(msg), Adapter.content(msg), assistant, &.{}, &.{});
                errdefer if (replay) |value| types.freeProviderReplay(alloc, value);
                try tool_steps.append(alloc, .{ .assistant = assistant, .provider_replay = replay });
            }
            i += 1;
            continue;
        }

        var results: std.ArrayList(types.PersistedToolResult) = .empty;
        errdefer {
            for (results.items) |result| {
                freeTransientPersistedToolResult(alloc, result);
            }
            results.deinit(alloc);
        }
        var result_source_call_ids: std.ArrayList([]const u8) = .empty;
        defer result_source_call_ids.deinit(alloc);

        var j = i + 1;
        var last_result_index: ?usize = null;
        // A context note sits between steps; it never ends a step's results
        // or feedback, and `buildExecutionMemory` records it (D93).
        while (j < messages.len and (Adapter.isTool(messages[j]) or Adapter.isContextNote(messages[j]))) : (j += 1) {
            const result_msg = messages[j];
            if (Adapter.isContextNote(result_msg)) continue;
            const tool_call_id = Adapter.toolCallId(result_msg) orelse continue;
            const call = findToolCallById(tool_calls, tool_call_id) orelse continue;
            const output = Adapter.content(result_msg) orelse "";
            const status = Adapter.toolResultStatus(result_msg) orelse
                return error.MissingToolResultStatus;
            const result_memory = Adapter.toolResultMemory(result_msg);
            var record = try makePersistedToolResult(
                alloc,
                tool_call_id,
                Adapter.toolName(result_msg) orelse call.name,
                status,
                output,
                result_memory,
            );
            // The result keeps the time it was made, so every rebuild of the
            // turn records it alike.
            if (Adapter.toolResultCreatedAtMs(result_msg)) |stamp| {
                if (stamp > 0) record.created_at_ms = stamp;
            }
            var owns_record = true;
            errdefer if (owns_record) {
                freeTransientPersistedToolResult(alloc, record);
            };
            try results.append(alloc, record);
            owns_record = false;
            try result_source_call_ids.append(alloc, tool_call_id);
            last_result_index = results.items.len - 1;
            try appendFileEvidenceForTool(
                alloc,
                &files,
                call,
                status,
                result_memory,
            );
        }

        while (j < messages.len and (Adapter.isUser(messages[j]) or Adapter.isContextNote(messages[j]))) : (j += 1) {
            const feedback_msg = messages[j];
            if (!Adapter.isPermissionFeedback(feedback_msg)) continue;
            const text = Adapter.content(feedback_msg) orelse
                return error.MissingPermissionFeedbackContent;
            const index = if (Adapter.permissionFeedbackToolCallId(feedback_msg)) |tool_call_id|
                findResultIndexBySourceCallId(result_source_call_ids.items, tool_call_id) orelse continue
            else
                last_result_index orelse return error.PermissionFeedbackWithoutResult;
            try appendPersistedPermissionFeedback(alloc, &results.items[index], text);
        }

        if (results.items.len == 0) {
            results.deinit(alloc);
            i = j;
            continue;
        }

        const assistant = if (Adapter.content(msg)) |content|
            try alloc.dupe(u8, content)
        else
            null;
        errdefer if (assistant) |text| alloc.free(text);
        const persisted_calls = try dupeCompletedPersistedToolCalls(
            alloc,
            tool_calls,
            results.items,
        );
        errdefer types.freeToolCallSlice(alloc, persisted_calls);
        const replay = try dupeUnchangedProviderReplay(alloc, Adapter.providerReplay(msg), Adapter.content(msg), assistant, tool_calls, persisted_calls);
        errdefer if (replay) |value| types.freeProviderReplay(alloc, value);
        const owned_results = try results.toOwnedSlice(alloc);
        errdefer types.freePersistedToolResults(alloc, owned_results);
        const step = types.ToolExecutionStep{
            .assistant = assistant,
            .provider_replay = replay,
            .tool_calls = persisted_calls,
            .tool_results = owned_results,
        };
        try tool_steps.append(alloc, step);
        i = j;
    }

    const owned_files = try files.toOwnedSlice(alloc);
    errdefer types.freeFileEvidenceSlice(alloc, owned_files);
    markStaleFileEvidence(owned_files);
    return .{
        .tool_steps = try tool_steps.toOwnedSlice(alloc),
        .files = owned_files,
    };
}

fn hasPersistedResultForCall(
    results: []const types.PersistedToolResult,
    call_id: []const u8,
) bool {
    for (results) |result| {
        if (std.mem.eql(u8, result.tool_call_id, call_id)) return true;
    }
    return false;
}

fn findResultIndexBySourceCallId(
    source_call_ids: []const []const u8,
    call_id: []const u8,
) ?usize {
    for (source_call_ids, 0..) |source_call_id, index| {
        if (std.mem.eql(u8, source_call_id, call_id)) return index;
    }
    return null;
}

fn freeTransientToolExecutionStep(
    alloc: Allocator,
    step: types.ToolExecutionStep,
) void {
    if (step.assistant) |assistant| alloc.free(assistant);
    if (step.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
    types.freeToolCallSlice(alloc, step.tool_calls);
    types.freePersistedToolResults(alloc, step.tool_results);
}

/// Caller owns the copy. Never bind signed metadata to incomplete history.
pub fn dupeUnchangedProviderReplay(
    alloc: Allocator,
    replay: ?types.ProviderReplay,
    source_text: ?[]const u8,
    stored_text: ?[]const u8,
    source_calls: []const ToolCall,
    stored_calls: []const ToolCall,
) !?types.ProviderReplay {
    const value = replay orelse return null;
    var unchanged = std.mem.eql(u8, source_text orelse "", stored_text orelse "") and source_calls.len == stored_calls.len;
    if (unchanged) for (source_calls, stored_calls) |source, stored| {
        if (!std.mem.eql(u8, source.id, stored.id) or !std.mem.eql(u8, source.name, stored.name) or
            !try @import("../shared/json_comparison.zig").serializedEqual(alloc, source.arguments_json, stored.arguments_json))
        {
            unchanged = false;
            break;
        }
    };
    if (!unchanged) {
        debug_trace.logf("session", "provider replay omitted reason=incomplete_association", .{});
        return null;
    }
    return try types.dupeProviderReplay(alloc, value);
}

pub fn freeTransientPersistedToolResult(
    alloc: Allocator,
    result: types.PersistedToolResult,
) void {
    alloc.free(result.tool_call_id);
    alloc.free(result.tool_name);
    alloc.free(result.output);
    types.freeToolImages(alloc, result.tool_images);
    if (result.tool_image_handle) |handle| alloc.free(handle);
    if (result.output_handle) |handle| alloc.free(handle);
    if (result.preview) |preview| alloc.free(preview);
    types.freePermissionFeedback(alloc, result.permission_feedback);
    if (result.committed_file_presentation) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    }
    if (result.command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    }
    types.freeOpenedRecord(alloc, result.opened_record);
    if (result.display_output) |value| alloc.free(value);
}

fn appendPersistedPermissionFeedback(
    alloc: Allocator,
    result: *types.PersistedToolResult,
    text: []const u8,
) !void {
    const owned = try alloc.dupe(u8, text);
    errdefer alloc.free(owned);

    const prior = result.permission_feedback;
    const appended = try alloc.alloc([]u8, prior.len + 1);
    errdefer alloc.free(appended);
    @memcpy(appended[0..prior.len], prior);
    appended[prior.len] = owned;
    if (prior.len > 0) alloc.free(prior);
    result.permission_feedback = appended;
}

fn freeTransientFileEvidence(
    alloc: Allocator,
    file: types.FileEvidence,
) void {
    alloc.free(file.path);
    if (file.new_path) |new_path| alloc.free(new_path);
    alloc.free(file.tool_call_id);
    alloc.free(file.tool_name);
}

pub fn dupePersistedToolCall(alloc: Allocator, call: ToolCall) !ToolCall {
    const id = try durableIdentifier(alloc, call.id);
    errdefer alloc.free(id);
    const name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(name);
    const arguments_json = try alloc.dupe(u8, call.arguments_json);
    errdefer alloc.free(arguments_json);
    const provisional_id = if (call.provisional_id) |value| try durableIdentifier(alloc, value) else null;
    errdefer if (provisional_id) |value| alloc.free(value);
    const provider_result = if (call.provider_result) |result| try alloc.dupe(u8, result) else null;
    errdefer if (provider_result) |result| alloc.free(result);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .provisional_id = provisional_id,
        .provider_result = provider_result,
        .final_identity = call.final_identity,
        .provenance = call.provenance,
    };
}

/// What a masked write of a call's arguments can fail with.
const RedactWriteError = Allocator.Error || std.Io.Writer.Error;

const ArgumentRedactionPolicy = struct {
    web_fetch: bool = false,
};

const FetchRun = toolbox.FetchRun;

/// A call's arguments as read once for display: parsed unless too deep to
/// walk, or, for a toolbox call, parsed at any depth, since its top level
/// names its run and the parse needs no recursion. `hold` is what they hold
/// of a URL that web_fetch reads (`toolbox.fetchUrlHold`).
const ReadArguments = struct {
    parsed: ?std.json.Parsed(std.json.Value),
    too_deep: bool,
    hold: toolbox.FetchUrlHold,

    fn init(alloc: Allocator, tool_name: []const u8, arguments_json: []const u8) Allocator.Error!ReadArguments {
        const too_deep = json_depth.exceedsDepth(arguments_json, json_depth.stringify_max_depth);
        const parsed: ?std.json.Parsed(std.json.Value) = if (too_deep and !toolbox.namesToolbox(tool_name))
            null
        else
            std.json.parseFromSlice(std.json.Value, alloc, arguments_json, .{}) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => null,
            };
        return .{
            .parsed = parsed,
            .too_deep = too_deep,
            .hold = toolbox.fetchUrlHold(tool_name, if (parsed) |value| value.value else null, too_deep),
        };
    }

    fn deinit(self: *ReadArguments) void {
        if (self.parsed) |*parsed| parsed.deinit();
    }
};

/// Client-facing display projection of tool-call arguments: a call's start
/// for every host, and ACP replay. Persisted history keeps arguments
/// verbatim; only display surfaces mask. Each string is masked on its own,
/// so valid JSON stays valid. Arguments that may hold a URL that web_fetch
/// reads where no reader can tell it show none of it (`unread_fetch_arguments`).
/// Other text deeper than any JSON fx writes (`json_depth.stringify_max_depth`),
/// or that does not parse, is masked as text, so the walk stays shallow.
pub fn redactToolArgumentsJson(
    alloc: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
) Allocator.Error![]u8 {
    var read = try ReadArguments.init(alloc, tool_name, arguments_json);
    defer read.deinit();
    return redactReadArguments(alloc, arguments_json, read);
}

/// `redactToolArgumentsJson` for a call whose arguments can hold a URL that
/// web_fetch reads (`toolbox.fetchUrlHold`): a web_fetch call, a toolbox
/// call that runs web_fetch or toolbox, carried or refused, and a toolbox
/// call whose arguments no reader can tell a run in. Null for any other
/// call, whose arguments a host may show as written. The arguments are read
/// once. The caller owns the result.
pub fn redactFetchArgumentsJson(
    alloc: Allocator,
    tool_name: []const u8,
    arguments_json: []const u8,
) Allocator.Error!?[]u8 {
    if (!toolbox.namesTool(tool_name, "web_fetch") and !toolbox.namesToolbox(tool_name)) return null;
    var read = try ReadArguments.init(alloc, tool_name, arguments_json);
    defer read.deinit();
    if (read.hold == .none) return null;
    return try redactReadArguments(alloc, arguments_json, read);
}

fn redactReadArguments(alloc: Allocator, arguments_json: []const u8, read: ReadArguments) Allocator.Error![]u8 {
    if (read.hold == .unread) return alloc.dupe(u8, unread_fetch_arguments);
    if (read.too_deep) return maskTextForDisplay(alloc, arguments_json);
    const parsed = read.parsed orelse return maskTextForDisplay(alloc, arguments_json);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    writeHeldArguments(alloc, &out.writer, read.hold, parsed.value) catch |err| switch (err) {
        error.OutOfMemory, error.WriteFailed => return error.OutOfMemory,
    };
    return out.toOwnedSlice();
}

/// A call's parsed arguments, no deeper than `json_depth.stringify_max_depth`,
/// masked for display by what they hold of a fetch's URL.
fn writeHeldArguments(alloc: Allocator, writer: *std.Io.Writer, hold: toolbox.FetchUrlHold, value: std.json.Value) RedactWriteError!void {
    switch (hold) {
        .none => try writeRedactedJsonValue(alloc, writer, value, .{}, false),
        .fetch => try writeRedactedJsonValue(alloc, writer, value, .{ .web_fetch = true }, false),
        .run => |run| try writeFetchRun(alloc, writer, value.object, run),
        .unread => try writer.writeAll(unread_fetch_arguments),
    }
}

/// What arguments that may hold a URL that web_fetch reads show when no
/// reader can tell it in them: one JSON string, as `url_reader` shows a URL
/// it cannot read.
const unread_fetch_arguments = "\"" ++ url_reader.unreadable_text ++ "\"";

/// A toolbox run of `run`, with its `arguments` shown as a direct call of
/// `run` shows them, and a `url` anywhere else as a fetch's. Arguments
/// written as JSON text stay text. A run of toolbox goes one parsed level
/// deeper, within the depth `redactToolArgumentsJson` checked, or into
/// shorter JSON text, so the walk ends.
fn writeFetchRun(alloc: Allocator, writer: *std.Io.Writer, object: std.json.ObjectMap, run: FetchRun) RedactWriteError!void {
    try writer.writeByte('{');
    var iter = object.iterator();
    var first = true;
    while (iter.next()) |entry| {
        if (!first) try writer.writeByte(',');
        first = false;
        const key = entry.key_ptr.*;
        const value = entry.value_ptr.*;
        try text_utils.writeJsonCompact(key, writer);
        try writer.writeByte(':');
        if (std.mem.eql(u8, key, "arguments")) {
            try writeFetchRunArguments(alloc, writer, value, run);
        } else {
            try writeRedactedEntryValue(alloc, writer, key, value, .{ .web_fetch = true });
        }
    }
    try writer.writeByte('}');
}

fn writeFetchRunArguments(alloc: Allocator, writer: *std.Io.Writer, value: std.json.Value, run: FetchRun) RedactWriteError!void {
    const run_name = @tagName(run);
    switch (value) {
        .object => try writeHeldArguments(alloc, writer, toolbox.fetchUrlHold(run_name, value, false), value),
        .string => |text| {
            const shown = try redactToolArgumentsJson(alloc, run_name, text);
            defer alloc.free(shown);
            if (std.mem.eql(u8, shown, unread_fetch_arguments)) {
                try text_utils.writeJsonCompact(url_reader.unreadable_text, writer);
            } else try text_utils.writeJsonCompact(shown, writer);
        },
        else => try text_utils.writeJsonCompact(url_reader.unreadable_text, writer),
    }
}

fn writeRedactedJsonValue(
    alloc: Allocator,
    writer: *std.Io.Writer,
    value: std.json.Value,
    policy: ArgumentRedactionPolicy,
    redact_value: bool,
) RedactWriteError!void {
    if (redact_value) {
        try text_utils.writeJsonCompact("[REDACTED]", writer);
        return;
    }

    switch (value) {
        .object => |object| {
            try writer.writeByte('{');
            var iter = object.iterator();
            var first = true;
            while (iter.next()) |entry| {
                if (!first) try writer.writeByte(',');
                first = false;
                try text_utils.writeJsonCompact(entry.key_ptr.*, writer);
                try writer.writeByte(':');
                try writeRedactedEntryValue(alloc, writer, entry.key_ptr.*, entry.value_ptr.*, policy);
            }
            try writer.writeByte('}');
        },
        .array => |array| {
            try writer.writeByte('[');
            for (array.items, 0..) |item, i| {
                if (i > 0) try writer.writeByte(',');
                try writeRedactedJsonValue(alloc, writer, item, policy, false);
            }
            try writer.writeByte(']');
        },
        .string => |text| try writeMaskedJsonString(alloc, writer, text),
        else => try text_utils.writeJsonCompact(value, writer),
    }
}

/// The value of one object entry, masked by its key and `policy`.
fn writeRedactedEntryValue(
    alloc: Allocator,
    writer: *std.Io.Writer,
    key: []const u8,
    value: std.json.Value,
    policy: ArgumentRedactionPolicy,
) RedactWriteError!void {
    if (!policy.web_fetch or !std.mem.eql(u8, key, "url")) {
        return writeRedactedJsonValue(alloc, writer, value, policy, shouldRedactArgumentValue(key, value));
    }
    // The display rule is the whole mask here: a second `maskSecrets` pass
    // would cut a URL's tail after a `key=` it sees, so ACP,
    // `fx ask` and libfx show what `url_reader.writeDisplay` shows. A `url`
    // that is not a string holds no URL a reader reads, so none of it shows.
    switch (value) {
        .string => |url| {
            const display_url = try url_reader.displayAlloc(alloc, url);
            defer alloc.free(display_url);
            try text_utils.writeJsonCompact(display_url, writer);
        },
        else => try text_utils.writeJsonCompact(url_reader.unreadable_text, writer),
    }
}

fn writeMaskedJsonString(
    alloc: Allocator,
    writer: *std.Io.Writer,
    text: []const u8,
) !void {
    const masked = try url_reader.maskForDisplayOwned(alloc, text);
    defer alloc.free(masked);
    try text_utils.writeJsonCompact(masked, writer);
}

/// Whether an argument's value hides by its key: a credential name fx lists,
/// such as `authorization` or `cookie`, or a key that fx's one key rule names
/// with any separator (`text_utils.hasSecretKeyPart`, RULES A4), such as
/// `api_token` or `AWS_SECRET_ACCESS_KEY`. Under the key rule a flag or null
/// holds no secret and the number of a count (`text_utils.isCountKey`)
/// stays, as `fx ask --json` shows them.
fn shouldRedactArgumentValue(key: []const u8, value: std.json.Value) bool {
    if (isCredentialArgumentKey(key)) return true;
    if (!text_utils.hasSecretKeyPart(key)) return false;
    return switch (value) {
        .bool, .null => false,
        .integer, .float, .number_string => !text_utils.isCountKey(key),
        .string, .array, .object => true,
    };
}

fn isCredentialArgumentKey(key: []const u8) bool {
    const exact = [_][]const u8{
        "password",
        "passwd",
        "token",
        "api_key",
        "apikey",
        "secret",
        "secret_key",
        "secretkey",
        "client_secret",
        "clientsecret",
        "access_token",
        "accesstoken",
        "refresh_token",
        "refreshtoken",
        "auth_token",
        "authtoken",
        "id_token",
        "idtoken",
        "private_key",
        "privatekey",
        "access_key",
        "accesskey",
        "authorization",
        "cookie",
        "set_cookie",
        "setcookie",
        "credential",
        "credentials",
    };
    for (exact) |candidate| {
        if (std.ascii.eqlIgnoreCase(key, candidate)) return true;
    }
    return false;
}

fn makeFileEvidence(
    alloc: Allocator,
    call: ToolCall,
    path_src: []const u8,
    action: types.FileEvidenceAction,
    status: types.PersistedToolStatus,
    memory: ?types.ToolResultMemory,
) !types.FileEvidence {
    const path = try alloc.dupe(u8, path_src);
    errdefer alloc.free(path);
    const tool_call_id = try durableIdentifier(alloc, call.id);
    errdefer alloc.free(tool_call_id);
    const tool_name = try alloc.dupe(u8, call.name);
    errdefer alloc.free(tool_name);
    const model_view_covers_full_file = if (memory) |info|
        (info.model_view_covers_full_file orelse false) and
            !info.truncated
    else
        false;
    return .{
        .path = path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = action,
        .status = status,
        .model_view_covers_full_file = status == .success and
            action == .read and
            model_view_covers_full_file,
        .stale = false,
    };
}

fn fileEvidenceActionForTool(tool_name: []const u8) types.FileEvidenceAction {
    if (std.mem.eql(u8, tool_name, "read_file")) return .read;
    if (std.mem.eql(u8, tool_name, "write_file")) return .write;
    if (std.mem.eql(u8, tool_name, "edit_file")) return .edit;
    if (std.mem.eql(u8, tool_name, "grep_files")) return .search;
    if (std.mem.eql(u8, tool_name, "glob_files")) return .search;
    return .unknown;
}

fn non_empty_string_field(object: std.json.ObjectMap, name: []const u8) ?[]const u8 {
    const value = object.get(name) orelse return null;
    if (value != .string or value.string.len == 0) return null;
    return value.string;
}

pub fn isMutationFileAction(action: types.FileEvidenceAction) bool {
    return switch (action) {
        .write, .edit => true,
        else => false,
    };
}

fn durableIdentifier(alloc: Allocator, value: []const u8) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const masked = try text_utils.maskSecretsCutShort(arena_state.allocator(), value);
    if (masked.ptr == value.ptr) return alloc.dupe(u8, value);

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(value, &digest, .{});
    const hex = std.fmt.bytesToHex(digest[0..12].*, .lower);
    return alloc.print("redacted-{s}", .{&hex});
}

test "execution memory persists secret-bearing arguments results and provider output verbatim" {
    const runtime_execution_memory = @import("runtime/execution_memory.zig");
    const ChatMessage = types.ChatMessage;
    const alloc = std.testing.allocator;
    const arguments_json = "{\"command\":\"echo ok && AI_GATEWAY_KEY=abcdefghijklmnop\",\"api_key\":\"secret-value-123456\"}";
    const provider_result = "provider echoed sk-abcdefghijklmnopqrstuvwxyz123456";
    const result_output = "TOOL_DATA_TOKEN=abcdefghijklmnopqrstuvwxyz\nBearer abcdefghijklmnopqrstuvwxyz1234";
    var calls = [_]ToolCall{.{
        .id = "call_secret",
        .name = "run_command",
        .arguments_json = arguments_json,
        .provider_result = provider_result,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = result_output, .tool_call_id = "call_secret", .tool_name = "run_command", .tool_result_status = .success },
    };

    const memory = try runtime_execution_memory.buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const persisted_call = memory.tool_steps[0].tool_calls[0];
    const persisted_result = memory.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(result_output, persisted_result.output);
    try std.testing.expectEqualStrings(provider_result, persisted_call.provider_result.?);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, persisted_call.arguments_json, .{});
    defer parsed.deinit();
    try std.testing.expectEqualStrings("secret-value-123456", parsed.value.object.get("api_key").?.string);
}

test "execution memory removes token-shaped call ids from JSON" {
    const runtime_execution_memory = @import("runtime/execution_memory.zig");
    const testing_session_json = @import("../session/session_json.zig");
    const ChatMessage = types.ChatMessage;
    const alloc = std.testing.allocator;
    const secret_id = "sk-abcdefghijklmnop";
    var calls = [_]ToolCall{.{
        .id = secret_id,
        .name = "read_file",
        .arguments_json = "{\"path\":\"README.md\"}",
        .provisional_id = secret_id,
    }};
    const messages = [_]ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "README",
            .tool_call_id = secret_id,
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .model_view_covers_full_file = true,
            },
        },
    };

    const memory = try runtime_execution_memory.buildExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    try std.testing.expectEqualStrings(
        memory.tool_steps[0].tool_calls[0].id,
        memory.tool_steps[0].tool_results[0].tool_call_id,
    );
    try std.testing.expectEqualStrings(
        memory.tool_steps[0].tool_calls[0].id,
        memory.files[0].tool_call_id,
    );

    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try testing_session_json.writeExecutionMemoryJson(
        &json.writer,
        memory,
    );
    try std.testing.expect(std.mem.find(u8, json.written(), secret_id) == null);
}

test "a durable tool call id that holds a key, whole or ended by a cut marker, is replaced" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "call ghp_SplitValue123456...", "call sk-proj-abc\u{2026}", "sk-abcdefghijklmnopqrstuvwxyz123456" }) |id| {
        const result = try makePersistedToolResult(alloc, id, "web_fetch", .success, "ok", null);
        defer freeTransientPersistedToolResult(alloc, result);
        try std.testing.expect(std.mem.startsWith(u8, result.tool_call_id, "redacted-"));
    }
    const plain = try makePersistedToolResult(alloc, "call_abc123...", "web_fetch", .success, "ok", null);
    defer freeTransientPersistedToolResult(alloc, plain);
    try std.testing.expectEqualStrings("call_abc123...", plain.tool_call_id);
}

test "durable execution memory persists token-shaped values verbatim" {
    const alloc = std.testing.allocator;
    const arguments_json =
        \\{"command":"AI_GATEWAY_KEY=abcdefghijklmnop","nested":{"values":["sk-abcdefghijklmnopqrstuvwxyz123456","github_pat_abcdefghijklmnopqrstuvwxyz1234","plain"]},"api_key":"named-secret-123456"}
    ;
    const result_output = "API_TOKEN=abcdefghijklmnopqrstuvwxyz\nAuthorization: Bearer abcdefghijklmnopqrstuvwxyz1234";
    const preview = "TOKEN=abcdefghijklmnopqrstuvwxyz";
    const call = ToolCall{
        .id = "call_secret",
        .name = "mcp__fixture__echo",
        .arguments_json = arguments_json,
    };
    const result = try makePersistedToolResult(
        alloc,
        call.id,
        call.name,
        .success,
        result_output,
        .{
            .preview = preview,
            .output_bytes = 128,
            .stored_output_bytes = 64,
            .truncated = true,
        },
    );
    defer freeTransientPersistedToolResult(alloc, result);

    const calls = [_]ToolCall{call};
    const results = [_]types.PersistedToolResult{result};
    const persisted_calls = try dupeCompletedPersistedToolCalls(alloc, &calls, &results);
    defer types.freeToolCallSlice(alloc, persisted_calls);

    try std.testing.expectEqualStrings(arguments_json, persisted_calls[0].arguments_json);
    try std.testing.expectEqualStrings(result_output, result.output);
    try std.testing.expectEqualStrings(preview, result.preview.?);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        persisted_calls[0].arguments_json,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqualStrings(
        "named-secret-123456",
        parsed.value.object.get("api_key").?.string,
    );
    try std.testing.expectEqualStrings(
        "plain",
        parsed.value.object.get("nested").?.object.get("values").?.array.items[2].string,
    );
}

test "display masking and masked arguments hide a key that a cut marker ends" {
    const alloc = std.testing.allocator;
    const shown = try maskTextForDisplay(alloc, "Running ghp_SplitValue123456...");
    defer alloc.free(shown);
    try std.testing.expectEqualStrings("Running [redacted]...", shown);

    const arguments = try redactToolArgumentsJson(alloc, "toolbox", "{\"run\":\"ghp_SplitValue123456...\",\"q\":\"\\u001b(0sk-proj-abc...\"}");
    defer alloc.free(arguments);
    try std.testing.expect(std.mem.find(u8, arguments, "SplitValue") == null);
    try std.testing.expect(std.mem.find(u8, arguments, "sk-proj") == null);
}

test "display masking hides a URL whose host holds a key that a dot starts, and shows a host that only starts like one" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "Opening Fixture to https://api.sk-proj-abc\u{2026}/v1: done",
        "Opening Fixture to https://api.ghp_SplitValue123456.../v1: done",
        "Opening Fixture to https://AKIAIOSFODNN7EXAMPLE.example.com/v1: done",
    }) |text| {
        const shown = try maskTextForDisplay(alloc, text);
        defer alloc.free(shown);
        // A URL runs to whitespace, so its `:` goes with it.
        try std.testing.expectEqualStrings("Opening Fixture to [redacted URL] done", shown);
    }
    // A URL in another URL's path, or the authority after a `//` in its
    // path, hides by the same rule.
    for ([_][]const u8{
        "Searching https://example.com/p/https://api.sk-proj-abc.../x now",
        "Searching https://example.com/p/https://AKIAIOSFODNN7EXAMPLE.example.com/x now",
        "Searching https://example.com//AKIAIOSFODNN7EXAMPLE.example.com/x now",
        "Searching https://example.com//api.sk-proj-abc.../x now",
        "Searching https://example.com/p/https://aizasydfake0fake1fake2fake3fake4fake56.example.com/x now",
        "Searching https://example.com/p/https://YA29.a0AfBfake....example.com/x now",
    }) |text| {
        const shown = try maskTextForDisplay(alloc, text);
        defer alloc.free(shown);
        for ([_][]const u8{ "sk-proj", "IOSFODNN7", "fake0fake1", "a0AfBfake" }) |secret| {
            if (std.mem.find(u8, shown, secret) != null) {
                std.debug.print("\nshown: {s}\n", .{shown});
                return error.SecretShown;
            }
        }
        try std.testing.expect(std.mem.startsWith(u8, shown, "Searching https://example.com/"));
        try std.testing.expect(std.mem.endsWith(u8, shown, " now"));
    }
    const benign = try maskTextForDisplay(alloc, "Fetching https://sk-docs.example.com/v1");
    defer alloc.free(benign);
    try std.testing.expectEqualStrings("Fetching https://sk-docs.example.com/v1", benign);
}

test "display masking preserves benign secret-like words" {
    const alloc = std.testing.allocator;
    const input =
        "The tokenizer counts ordinary tokens.\n" ++
        "The secretariat published a public report.\n" ++
        "A token is a lexical unit.\n" ++
        "Authorization is an HTTP header.\n" ++
        "A cookie policy can be public.";
    const masked = try maskTextForDisplay(alloc, input);
    defer alloc.free(masked);

    try std.testing.expectEqualStrings(input, masked);
}

test "redactToolArgumentsJson hides values under every key that fx's key rule names, but flags and counts" {
    const alloc = std.testing.allocator;
    const shown = try redactToolArgumentsJson(alloc, "shell",
        \\{"api_token":"opaque-1","x-api-key":"opaque-2","AWS_SECRET_ACCESS_KEY":"opaque-3","github_token":["opaque-4"],"database_url":"postgres://u:p@h/o5","max_tokens":5,"has_token":true,"tokens_used":null,"command":"ls"}
    );
    defer alloc.free(shown);
    try std.testing.expect(std.mem.find(u8, shown, "opaque") == null);
    try std.testing.expectEqualStrings(
        \\{"api_token":"[REDACTED]","x-api-key":"[REDACTED]","AWS_SECRET_ACCESS_KEY":"[REDACTED]","github_token":"[REDACTED]","database_url":"[REDACTED]","max_tokens":5,"has_token":true,"tokens_used":null,"command":"ls"}
    , shown);
}

test "redactToolArgumentsJson hides a web_fetch user name before a later ://" {
    const alloc = std.testing.allocator;
    const redacted = try redactToolArgumentsJson(
        alloc,
        "web_fetch",
        "{\"url\":\"user:SECRET@example.com/v1?cb=https://other.com\"}",
    );
    defer alloc.free(redacted);
    try std.testing.expect(std.mem.find(u8, redacted, "SECRET") == null);
    // With no scheme, no reader finds one host, so none of it shows.
    try std.testing.expectEqualStrings("{\"url\":\"[redacted URL]\"}", redacted);
}

test "redactToolArgumentsJson hides a web_fetch password that holds a '?' before its '@'" {
    const alloc = std.testing.allocator;
    const redacted = try redactToolArgumentsJson(
        alloc,
        "web_fetch",
        "{\"url\":\"https://user:pass?token=x@host/\"}",
    );
    defer alloc.free(redacted);
    try std.testing.expect(std.mem.find(u8, redacted, "pass") == null);
    // "pass" reads as a port that is not a number, so none of the URL shows.
    try std.testing.expectEqualStrings("{\"url\":\"[redacted URL]\"}", redacted);
}

test "redactToolArgumentsJson shows a web_fetch URL exactly as url_reader.writeDisplay does, with no tail cut" {
    const alloc = std.testing.allocator;
    const urls = [_][]const u8{
        "https://example.com/p?a&token=tok_test_123&b=1#x&y",
        "https://example.com:8443/p?email=a@b.example&token=tok_test_123",
        "https://user:tok_test_123@example.com/p?q=zig",
        "https://alice@corp.invalid:tok_test_123?token=x@host/",
    };
    for (urls) |url| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(url, .{})});
        defer alloc.free(arguments);
        const redacted = try redactToolArgumentsJson(alloc, "web_fetch", arguments);
        defer alloc.free(redacted);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, redacted, .{});
        defer parsed.deinit();
        const shown = try url_reader.displayAlloc(alloc, url);
        defer alloc.free(shown);
        try std.testing.expectEqualStrings(shown, parsed.value.object.get("url").?.string);
        try std.testing.expect(std.mem.find(u8, redacted, "tok_test_123") == null);
    }
}

test "redactToolArgumentsJson hides a web_fetch URL whose host holds a key in any of its labels, a dotted Google token included" {
    // ACP's rawInput and the Ctrl+O detail show this projection as it is.
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "https://ya29.a0AfBfakeAccessToken0123456789.example.com/x",
        "https://api.sk-proj-abc.../x",
        "https://AKIAIOSFODNN7EXAMPLE.example.com/x",
    }) |url| {
        const arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(url, .{})});
        defer alloc.free(arguments);
        const redacted = try redactToolArgumentsJson(alloc, "web_fetch", arguments);
        defer alloc.free(redacted);
        try std.testing.expectEqualStrings("{\"url\":\"" ++ url_reader.unreadable_text ++ "\"}", redacted);
    }
}

test "redactToolArgumentsJson shows a toolbox run of web_fetch as a direct fetch, even a run toolbox refuses" {
    const alloc = std.testing.allocator;
    const url = "http://alice:hunter2@example.com/a";
    const shown_url = try url_reader.displayAlloc(alloc, url);
    defer alloc.free(shown_url);
    const Case = struct { raw: []const u8, shown: []const u8 };
    const object_shown = try alloc.print("{{\"run\":\"web_fetch\",\"arguments\":{{\"url\":{f}}},\"note\":1}}", .{std.json.fmt(shown_url, .{})});
    defer alloc.free(object_shown);
    const text_arguments = try alloc.print("{{\"url\":{f}}}", .{std.json.fmt(shown_url, .{})});
    defer alloc.free(text_arguments);
    const text_shown = try alloc.print("{{\"run\":\" web_fetch \",\"arguments\":{f}}}", .{std.json.fmt(text_arguments, .{})});
    defer alloc.free(text_shown);
    const cases = [_]Case{
        // `note` is a field toolbox refuses, so the run is not carried.
        .{ .raw = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ url ++ "\"},\"note\":1}", .shown = object_shown },
        .{ .raw = "{\"run\":\" web_fetch \",\"arguments\":\"{\\\"url\\\":\\\"" ++ url ++ "\\\"}\"}", .shown = text_shown },
        .{ .raw = "{\"run\":\"web_fetch\",\"arguments\":[\"" ++ url ++ "\"]}", .shown = "{\"run\":\"web_fetch\",\"arguments\":\"[redacted URL]\"}" },
        .{ .raw = "{\"run\":\"web_fetch\",\"arguments\":\"" ++ url ++ "\"}", .shown = "{\"run\":\"web_fetch\",\"arguments\":\"[redacted URL]\"}" },
    };
    for (cases) |case| {
        const redacted = try redactToolArgumentsJson(alloc, "toolbox", case.raw);
        defer alloc.free(redacted);
        errdefer std.debug.print("arguments: {s}\nshown: {s}\n", .{ case.raw, redacted });
        try std.testing.expectEqualStrings(case.shown, redacted);
    }
    // A run of another tool keeps the generic mask.
    const other = try redactToolArgumentsJson(alloc, "toolbox", "{\"run\":\"read_file\",\"arguments\":{\"url\":[1]}}");
    defer alloc.free(other);
    try std.testing.expectEqualStrings("{\"run\":\"read_file\",\"arguments\":{\"url\":[1]}}", other);
}

test "redactToolArgumentsJson shows a url outside a toolbox fetch run's arguments as a direct fetch's" {
    const alloc = std.testing.allocator;
    const url = "http://alice:hunter2@example.com/a";
    const shown = "http://[redacted]@example.com/a";
    const Case = struct { raw: []const u8, shown: []const u8 };
    // The model left out the `arguments` wrapper, so toolbox refuses the run,
    // yet the URL it wrote is the fetch's.
    const cases = [_]Case{
        .{ .raw = "{\"run\":\"web_fetch\",\"url\":\"" ++ url ++ "\"}", .shown = "{\"run\":\"web_fetch\",\"url\":\"" ++ shown ++ "\"}" },
        .{ .raw = "{\"run\":\"web_fetch\",\"extra\":{\"url\":\"" ++ url ++ "\"},\"note\":1}", .shown = "{\"run\":\"web_fetch\",\"extra\":{\"url\":\"" ++ shown ++ "\"},\"note\":1}" },
        .{ .raw = "{\"run\":\"web_fetch\",\"url\":[\"" ++ url ++ "\"]}", .shown = "{\"run\":\"web_fetch\",\"url\":\"[redacted URL]\"}" },
    };
    for (cases) |case| {
        const redacted = try redactToolArgumentsJson(alloc, "toolbox", case.raw);
        defer alloc.free(redacted);
        errdefer std.debug.print("arguments: {s}\nshown: {s}\n", .{ case.raw, redacted });
        try std.testing.expectEqualStrings(case.shown, redacted);
    }
}

test "redactToolArgumentsJson masks a fetch whose name has spaces around it, as toolbox carries such a run" {
    const alloc = std.testing.allocator;
    const url = "http://alice:hunter2@example.com/a";
    const Case = struct { tool_name: []const u8, raw: []const u8, shown: []const u8 };
    // `toolbox.carriedCall` keeps the spaces of the run's name, so a host
    // that shows the carried call hands this name in.
    const cases = [_]Case{
        .{ .tool_name = " web_fetch ", .raw = "{\"url\":\"" ++ url ++ "\"}", .shown = "{\"url\":\"http://[redacted]@example.com/a\"}" },
        .{ .tool_name = "\tweb_fetch\n", .raw = "[\"" ++ url ++ "\"]", .shown = "\"[redacted URL]\"" },
        .{ .tool_name = " toolbox ", .raw = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ url ++ "\"}}", .shown = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://[redacted]@example.com/a\"}}" },
    };
    for (cases) |case| {
        const redacted = try redactToolArgumentsJson(alloc, case.tool_name, case.raw);
        defer alloc.free(redacted);
        errdefer std.debug.print("{s}: {s}\nshown: {s}\n", .{ case.tool_name, case.raw, redacted });
        try std.testing.expectEqualStrings(case.shown, redacted);
    }
}

test "redactToolArgumentsJson shows a toolbox run of toolbox that carries web_fetch as a direct fetch" {
    const alloc = std.testing.allocator;
    const url = "http://alice:hunter2@example.com/a";
    const inner = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"" ++ url ++ "\"}}";
    const inner_shown = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://[redacted]@example.com/a\"}}";
    const Case = struct { raw: []const u8, shown: []const u8 };
    const cases = [_]Case{
        .{ .raw = "{\"run\":\"toolbox\",\"arguments\":" ++ inner ++ "}", .shown = "{\"run\":\"toolbox\",\"arguments\":" ++ inner_shown ++ "}" },
        .{ .raw = "{\"run\":\"toolbox\",\"arguments\":" ++ inner ++ ",\"note\":1}", .shown = "{\"run\":\"toolbox\",\"arguments\":" ++ inner_shown ++ ",\"note\":1}" },
        .{ .raw = "{\"run\":\" toolbox \",\"arguments\":{\"run\":\"toolbox\",\"arguments\":" ++ inner ++ "}}", .shown = "{\"run\":\" toolbox \",\"arguments\":{\"run\":\"toolbox\",\"arguments\":" ++ inner_shown ++ "}}" },
        // Arguments written as JSON text stay text.
        .{ .raw = "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"" ++ url ++ "\\\"}}\"}", .shown = "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"http://[redacted]@example.com/a\\\"}}\"}" },
    };
    for (cases) |case| {
        const redacted = try redactToolArgumentsJson(alloc, "toolbox", case.raw);
        defer alloc.free(redacted);
        errdefer std.debug.print("arguments: {s}\nshown: {s}\n", .{ case.raw, redacted });
        try std.testing.expectEqualStrings(case.shown, redacted);
    }
}

/// `levels` objects, each the value of the one around it, round a string
/// that holds a fetch URL whose `/` are escaped, as JSON text may write them.
/// `quote` and `slash` are `"` and `\/` as written in JSON text, or as
/// written in a JSON string that holds that text.
inline fn deepUrlObjectsForTest(comptime levels: usize, comptime quote: []const u8, comptime slash: []const u8) []const u8 {
    return comptime text_utils.repeat("{" ++ quote ++ "a" ++ quote ++ ":", levels) ++
        quote ++ "https:" ++ slash ++ slash ++ "u:tok_test_DEEP@example.com" ++ quote ++
        text_utils.repeat("}", levels);
}

test "redactToolArgumentsJson shows none of a toolbox call's arguments that no reader can tell a run in, at any depth of toolbox runs" {
    const alloc = std.testing.allocator;
    const past = json_depth.stringify_max_depth + 4;
    // Each holds a fetch URL that `maskSecrets` alone does not hide: `/`
    // escaped, a user with no password, or a token in the port.
    const unread = [_][]const u8{
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https:\\/\\/alice:tok_test_U1@example.com\\/a\"}",
        "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"https://tok_test_U2@example.com/a\"}",
        "[\"https://tok_test_U3@example.com/a\"]",
        "\"https://user:pw@host:tok_test_U4/x\"",
        // Too deep to walk, and no run that cannot fetch.
        deepUrlObjectsForTest(past, "\"", "\\/"),
        "{\"run\":\"web_fetch\",\"arguments\":" ++ deepUrlObjectsForTest(past, "\"", "\\/") ++ "}",
    };
    for (unread) |raw| {
        errdefer std.debug.print("arguments: {s}\n", .{raw});
        const direct = try redactToolArgumentsJson(alloc, "toolbox", raw);
        defer alloc.free(direct);
        try std.testing.expectEqualStrings("\"[redacted URL]\"", direct);
        const fetch = (try redactFetchArgumentsJson(alloc, "toolbox", raw)) orelse return error.TestUnexpectedResult;
        defer alloc.free(fetch);
        try std.testing.expectEqualStrings("\"[redacted URL]\"", fetch);
    }
    // The same text as the arguments of a toolbox run of toolbox.
    const nested = [_][]const u8{
        "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"https:\\\\/\\\\/alice:tok_test_N1@example.com\\\\/a\\\"}\"}",
        "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"https://tok_test_N2@example.com/a\\\"}\"}",
        "{\"run\":\"toolbox\",\"arguments\":\"[\\\"https://tok_test_N3@example.com/a\\\"]\"}",
        "{\"run\":\"toolbox\",\"arguments\":\"{\\\"run\\\":\\\"web_fetch\\\",\\\"arguments\\\":{\\\"url\\\":\\\"https://user:pw@host:tok_test_N4/x\\\"}\"}",
        "{\"run\":\"toolbox\",\"arguments\":\"" ++ deepUrlObjectsForTest(past, "\\\"", "\\\\/") ++ "\"}",
    };
    for (nested) |raw| {
        errdefer std.debug.print("arguments: {s}\n", .{raw});
        const redacted = try redactToolArgumentsJson(alloc, "toolbox", raw);
        defer alloc.free(redacted);
        try std.testing.expectEqualStrings("{\"run\":\"toolbox\",\"arguments\":\"[redacted URL]\"}", redacted);
    }
    // A run that cannot fetch shows as written, masked as text when too
    // deep to walk, and so does a toolbox open.
    const deep_read = "{\"run\":\"read_file\",\"arguments\":" ++ deepUrlObjectsForTest(past, "\"", "\\/") ++ "}";
    const read = try redactToolArgumentsJson(alloc, "toolbox", deep_read);
    defer alloc.free(read);
    const read_text = try maskTextForDisplay(alloc, deep_read);
    defer alloc.free(read_text);
    try std.testing.expectEqualStrings(read_text, read);
    try std.testing.expect(try redactFetchArgumentsJson(alloc, "toolbox", deep_read) == null);
    try std.testing.expect(try redactFetchArgumentsJson(alloc, "toolbox", "{\"open\":\"zig\"}") == null);
    try std.testing.expect(try redactFetchArgumentsJson(alloc, "read_file", "{\"path\":\"a.txt\"") == null);
}

test "redactFetchArgumentsJson reads a call's arguments once, as redactToolArgumentsJson does" {
    const raw = "{\"run\":\"web_fetch\",\"arguments\":{\"url\":\"http://alice:hunter2@example.com/a\"},\"note\":1}";
    var masked: std.testing.FailingAllocator = .init(testing_allocator.no_resize, .{});
    const direct = try redactToolArgumentsJson(masked.allocator(), "toolbox", raw);
    defer masked.allocator().free(direct);
    var fetched: std.testing.FailingAllocator = .init(testing_allocator.no_resize, .{});
    const fetch = (try redactFetchArgumentsJson(fetched.allocator(), "toolbox", raw)) orelse return error.TestUnexpectedResult;
    defer fetched.allocator().free(fetch);
    try std.testing.expectEqualStrings(direct, fetch);
    try std.testing.expectEqual(masked.allocations, fetched.allocations);
}

test "redactToolArgumentsJson shows none of a web_fetch call's arguments that do not parse, since no reader can read its URL from them" {
    const alloc = std.testing.allocator;
    const depth = json_depth.stringify_max_depth + 1;
    const arguments = [_][]const u8{
        "{\"url\":\"https://user:pw@host:tok_test_M1/x\"",
        "{\"url\":\"http://user:tok_test_M2@example.com/p\",",
        "{\"url\":\"https:\\/\\/user:tok_test_M3@example.com\\/p\"",
        "{\"url\":\"https://example.com/p?next=https://user:tok_test_M4@other.com/x",
        "[\"https://user:tok_test_M5@example.com/p\"]",
        text_utils.repeat("[", depth) ++ "\"http://user:tok_test_M6@example.com/p\"" ++ text_utils.repeat("]", depth),
    };
    for (arguments) |raw| {
        const redacted = try redactToolArgumentsJson(alloc, "web_fetch", raw);
        defer alloc.free(redacted);
        try std.testing.expectEqualStrings("\"[redacted URL]\"", redacted);
    }
    // Other tools' text that does not parse is masked as text, as before.
    const shell = try redactToolArgumentsJson(alloc, "shell", "{\"command\":\"API_KEY=FAKEVALUE77777");
    defer alloc.free(shell);
    try std.testing.expectEqualStrings("{\"command\":\"API_KEY=[redacted]", shell);
}

test "redactToolArgumentsJson shows a web_fetch url that is not a string as [redacted URL], since no reader reads a URL from it" {
    const alloc = std.testing.allocator;
    const arguments = [_][]const u8{
        "{\"url\":[\"https://user:pw@host:tok_test_NONSTR1/x\"]}",
        "{\"url\":{\"u\":\"https://user:pw@host:tok_test_NONSTR2/x\"}}",
        "{\"url\":[[\"https://user:tok_test_NONSTR3@host/x\"]]}",
        "{\"url\":42}",
        "{\"url\":true}",
        "{\"url\":null}",
    };
    for (arguments) |raw| {
        const redacted = try redactToolArgumentsJson(alloc, "web_fetch", raw);
        defer alloc.free(redacted);
        errdefer std.debug.print("arguments: {s}\nshown: {s}\n", .{ raw, redacted });
        try std.testing.expectEqualStrings("{\"url\":\"[redacted URL]\"}", redacted);
    }
    // Another tool's `url` is masked as any other value.
    const other = try redactToolArgumentsJson(alloc, "mcp__fixture__echo", "{\"url\":[1]}");
    defer alloc.free(other);
    try std.testing.expectEqualStrings("{\"url\":[1]}", other);
}

test "redactToolArgumentsJson redacts credential keys without hiding benign metadata" {
    const alloc = std.testing.allocator;
    const arguments_json =
        \\{"token_count":128,"authorization_docs":"public","cookie_policy":"strict","token":"secret-value-123456","client_secret":"hidden-value-123456"}
    ;
    const redacted = try redactToolArgumentsJson(alloc, "mcp__fixture__echo", arguments_json);
    defer alloc.free(redacted);

    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        redacted,
        .{},
    );
    defer parsed.deinit();
    try std.testing.expectEqual(
        @as(i64, 128),
        parsed.value.object.get("token_count").?.integer,
    );
    try std.testing.expectEqualStrings(
        "public",
        parsed.value.object.get("authorization_docs").?.string,
    );
    try std.testing.expectEqualStrings(
        "strict",
        parsed.value.object.get("cookie_policy").?.string,
    );
    try std.testing.expectEqualStrings(
        "[REDACTED]",
        parsed.value.object.get("token").?.string,
    );
    try std.testing.expectEqualStrings(
        "[REDACTED]",
        parsed.value.object.get("client_secret").?.string,
    );
}

test "redactToolArgumentsJson allocation sweep returns OutOfMemory and never WriteFailed" {
    const arguments_json =
        \\{"url":"https://user:secret@example.com/path?token=abc","token":"secret-value-123456","count":7}
    ;
    // A toolbox run of web_fetch, with a URL outside its arguments too.
    const toolbox_arguments_json =
        \\{"run":"web_fetch","arguments":{"url":"https://user:secret@example.com/path?token=abc","token":"secret-value-123456"},"url":"http://alice:hunter2@example.com/a"}
    ;
    const Sweep = struct {
        fn run(alloc: Allocator, raw: []const u8) !void {
            try runTool(alloc, "web_fetch", raw);
        }

        fn runTool(alloc: Allocator, tool_name: []const u8, raw: []const u8) !void {
            const redacted = try redactToolArgumentsJson(alloc, tool_name, raw);
            defer alloc.free(redacted);
            try std.testing.expect(std.mem.find(u8, redacted, "secret-value-123456") == null);
            try std.testing.expect(std.mem.find(u8, redacted, "hunter2") == null);
            try std.testing.expect(std.mem.find(u8, redacted, "[REDACTED]") != null);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{arguments_json});
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.runTool, .{ "toolbox", toolbox_arguments_json });

    const SingleFail = struct {
        backing: Allocator,
        alloc_index: usize = 0,
        fail_index: usize,
        failed: bool = false,

        fn allocator(self: *@This()) Allocator {
            return .{
                .ptr = self,
                .vtable = &.{
                    .alloc = allocFn,
                    .resize = resizeFn,
                    .remap = remapFn,
                    .free = freeFn,
                },
            };
        }

        fn allocFn(ctx: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const idx = self.alloc_index;
            self.alloc_index += 1;
            if (idx == self.fail_index) {
                self.failed = true;
                return null;
            }
            return self.backing.rawAlloc(len, alignment, ra);
        }

        fn resizeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) bool {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawResize(memory, alignment, new_len, ra);
        }

        fn remapFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, new_len: usize, ra: usize) ?[*]u8 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            return self.backing.rawRemap(memory, alignment, new_len, ra);
        }

        fn freeFn(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ra: usize) void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.backing.rawFree(memory, alignment, ra);
        }
    };

    var count_probe = SingleFail{ .backing = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
    try Sweep.run(count_probe.allocator(), arguments_json);
    for (0..count_probe.alloc_index) |fail_idx| {
        var single = SingleFail{ .backing = testing_allocator.no_resize, .fail_index = fail_idx };
        if (Sweep.run(single.allocator(), arguments_json)) |_| {
            return error.SwallowedOutOfMemoryError;
        } else |err| switch (err) {
            error.OutOfMemory => try std.testing.expect(single.failed),
            else => return err,
        }
    }

    const malformed = try redactToolArgumentsJson(std.testing.allocator, "web_fetch", "{not json");
    defer std.testing.allocator.free(malformed);
    try std.testing.expectEqualStrings("\"[redacted URL]\"", malformed);
}

test "redactToolArgumentsJson masks arguments deeper than fx writes as text, without walking them" {
    const alloc = std.testing.allocator;
    // Text keeps its spaces, which a walk of the parsed value would drop.
    const depth = json_depth.stringify_max_depth + 1;
    const deep = text_utils.repeat("[ ", depth) ++ "\"API_KEY=FAKEVALUE55555\"" ++ text_utils.repeat(" ]", depth);
    const redacted = try redactToolArgumentsJson(alloc, "shell", deep);
    defer alloc.free(redacted);
    const want = try maskTextForDisplay(alloc, deep);
    defer alloc.free(want);
    try std.testing.expectEqualStrings(want, redacted);
    try std.testing.expect(std.mem.find(u8, redacted, "FAKEVALUE55555") == null);
    // One level less is a value fx can write, so its strings are masked one
    // by one and its spaces go.
    const shallow = text_utils.repeat("[ ", depth - 1) ++ "\"API_KEY=FAKEVALUE55555\"" ++ text_utils.repeat(" ]", depth - 1);
    const walked = try redactToolArgumentsJson(alloc, "shell", shallow);
    defer alloc.free(walked);
    try std.testing.expect(std.mem.find(u8, walked, " ") == null);
}

/// The most bytes of a call's arguments the `tool_arguments_redaction` fuzz
/// target reads.
const fuzz_redaction_input_bytes = 1024;

/// Fuzzed bytes as a call's arguments: no error but running out of the fixed
/// buffer, and valid JSON that fx can write stays valid once masked, so a
/// host can read the call's start.
fn fuzzRedactToolArguments(_: void, smith: *std.testing.Smith) !void {
    var input_buf: [fuzz_redaction_input_bytes]u8 = undefined;
    const input = input_buf[0..smith.slice(&input_buf)];
    var storage: [256 * 1024]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&storage);
    const alloc = fba.allocator();
    const first: u8 = if (input.len > 0) input[0] else 0;
    const tool_name = if (first & 1 == 1) "web_fetch" else if (first & 2 == 2) "toolbox" else "shell";
    const redacted = redactToolArgumentsJson(alloc, tool_name, input) catch return;
    if (json_depth.exceedsDepth(input, json_depth.stringify_max_depth)) return;
    if (!(std.json.validate(alloc, input) catch return)) return;
    try std.testing.expect(std.json.validate(alloc, redacted) catch return);
}

test "redactToolArgumentsJson keeps fuzzed arguments valid JSON" {
    try std.testing.fuzz({}, fuzzRedactToolArguments, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "{\"action\":\"run\",\"command\":\"echo ok\\nAPI_KEY=\\\"FAKEVALUE11111\\\" ./deploy.sh\"}",
            "{\"command\":\"send 925 \\\"(for example API_KEY=\\\\\\\"...\\\\\\\") now\\\" | tail -1;\"}",
            "{\"url\":\"https://user:pass@example.com/?token=abc\",\"token\":\"ghp_AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\"}",
            "[[[[\"password=hunter2\"]]]]",
            "\n{\"run\":\"web_fetch\",\"arguments\":\"{\\\"url\\\":\\\"http://user:pass@example.com/\\\"}\",\"note\":1}",
            "\n{\"run\":\"toolbox\",\"arguments\":{\"run\":\" web_fetch \",\"arguments\":\"{\\\"url\\\":[1]}\"},\"url\":\"http://user:pass@example.com/\"}",
        }) ++ @import("fuzz_corpus").tool_arguments_redaction.*),
    });
}

test "every saved input of the tool_arguments_redaction fuzz target starts with the length of the bytes it holds" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").tool_arguments_redaction, fuzz_redaction_input_bytes);
}

test "appendFileEvidenceForTool returns OutOfMemory on parse OOM and keeps malformed JSON empty" {
    const call = ToolCall{
        .id = "c1",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
    };
    const Sweep = struct {
        fn run(alloc: Allocator, tc: ToolCall) !void {
            var files: std.ArrayList(types.FileEvidence) = .empty;
            defer {
                for (files.items) |file| freeTransientFileEvidence(alloc, file);
                files.deinit(alloc);
            }
            try appendFileEvidenceForTool(alloc, &files, tc, .success, null);
            try std.testing.expectEqual(@as(usize, 1), files.items.len);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Sweep.run, .{call});

    var bad_files: std.ArrayList(types.FileEvidence) = .empty;
    defer bad_files.deinit(std.testing.allocator);
    try appendFileEvidenceForTool(std.testing.allocator, &bad_files, .{
        .id = "c2",
        .name = "read_file",
        .arguments_json = "{bad json",
    }, .success, null);
    try std.testing.expectEqual(@as(usize, 0), bad_files.items.len);
}

test "durable execution memory pseudonymizes sensitive call ids consistently" {
    const alloc = std.testing.allocator;
    const secret_id = "sk-abcdefghijklmnop";
    const call = ToolCall{
        .id = secret_id,
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
        .provisional_id = secret_id,
    };
    const result = try makePersistedToolResult(
        alloc,
        call.id,
        call.name,
        .success,
        "notes",
        .{ .model_view_covers_full_file = true },
    );
    defer freeTransientPersistedToolResult(alloc, result);

    const persisted_calls = try dupeCompletedPersistedToolCalls(
        alloc,
        &.{call},
        &.{result},
    );
    defer types.freeToolCallSlice(alloc, persisted_calls);

    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        .{ .model_view_covers_full_file = true },
    );

    try std.testing.expectEqual(@as(usize, 1), persisted_calls.len);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expect(!std.mem.eql(u8, secret_id, result.tool_call_id));
    try std.testing.expectEqualStrings(result.tool_call_id, persisted_calls[0].id);
    try std.testing.expectEqualStrings(result.tool_call_id, persisted_calls[0].provisional_id.?);
    try std.testing.expectEqualStrings(result.tool_call_id, files.items[0].tool_call_id);
}

test "durable execution memory preserves committed file presentation verbatim and reuses the call identity" {
    const alloc = std.testing.allocator;
    const secret_id = "ghp_abcdefghijklmnopqrstuvwxyz12345678901234";
    const secret_text = "API_KEY=abcdefghijklmnopqrstuvwxyz";
    const preview_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = secret_text },
        .{ .kind = .elision, .text = "more secret rows omitted" },
    };
    const calls = [_]ToolCall{.{
        .id = secret_id,
        .name = "write_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"secret\"}",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "wrote notes.txt",
            .tool_call_id = secret_id,
            .tool_name = "write_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .committed_file_presentation = .{
                    .path = "secrets/notes.txt",
                    .kind = .added,
                    .lines = &preview_lines,
                    .additions = 120,
                    .deletions = 0,
                    .truncated = true,
                    .after_content = secret_text ++ "\n",
                    .lifecycle_id = .{ .turn_id = 8, .call_id = secret_id },
                },
            },
        },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    const result = memory.tool_steps[0].tool_results[0];
    const presentation = result.committed_file_presentation orelse return error.TestExpectedPresentation;

    try std.testing.expectEqualStrings("secrets/notes.txt", presentation.path);
    try std.testing.expectEqualStrings(secret_text, presentation.lines[0].text);
    try std.testing.expectEqualStrings(secret_text ++ "\n", presentation.after_content.?);
    try std.testing.expectEqualStrings(result.tool_call_id, presentation.lifecycle_id.?.call_id);
    try std.testing.expectEqualStrings(memory.tool_steps[0].tool_calls[0].id, presentation.lifecycle_id.?.call_id);

    try std.testing.expectEqual(@as(usize, 1), memory.files.len);
    try std.testing.expectEqualStrings("notes.txt", memory.files[0].path);
    try std.testing.expectEqual(types.FileEvidenceAction.write, memory.files[0].action);
    try std.testing.expectEqualStrings(result.tool_call_id, memory.files[0].tool_call_id);
}

test "durable execution memory keeps a committed edit's captured review rows" {
    const alloc = std.testing.allocator;
    const call_id = "call_edit_rows";
    const preview_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .deletion, .old_line = 9, .text = "old" },
        .{ .kind = .addition, .new_line = 9, .text = "new" },
    };
    const review_rows = [_]types.CommittedFilePresentationLine{
        .{ .kind = .elision, .text = "8 unchanged lines ⋯" },
        .{ .kind = .deletion, .old_line = 9, .text = "old" },
        .{ .kind = .addition, .new_line = 9, .text = "new" },
    };
    const calls = [_]ToolCall{.{
        .id = call_id,
        .name = "edit_file",
        .arguments_json = "{\"path\":\"lock.yaml\",\"old_string\":\"old\",\"new_string\":\"new\"}",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "edited lock.yaml",
            .tool_call_id = call_id,
            .tool_name = "edit_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .committed_file_presentation = .{
                    .path = "lock.yaml",
                    .kind = .edited,
                    .lines = &preview_lines,
                    .additions = 1,
                    .deletions = 1,
                    .truncated = false,
                    .lifecycle_id = .{ .turn_id = 2, .call_id = call_id },
                    .review_lines = &review_rows,
                },
            },
        },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);
    const presentation = memory.tool_steps[0].tool_results[0].committed_file_presentation orelse
        return error.TestExpectedPresentation;

    const rows = presentation.review_lines orelse return error.TestExpectedReviewRows;
    try std.testing.expectEqual(review_rows.len, rows.len);
    for (review_rows, rows) |expected, actual| {
        try std.testing.expectEqual(expected.kind, actual.kind);
        try std.testing.expectEqual(expected.old_line, actual.old_line);
        try std.testing.expectEqual(expected.new_line, actual.new_line);
        try std.testing.expectEqualStrings(expected.text, actual.text);
    }
    try std.testing.expect(presentation.after_content == null);
    try std.testing.expectEqualStrings(call_id, presentation.lifecycle_id.?.call_id);
}

test "file evidence does not parse unknown tool arguments" {
    var failing_allocator = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const alloc = failing_allocator.allocator();
    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer files.deinit(alloc);

    try appendFileEvidenceForTool(
        alloc,
        &files,
        .{
            .id = "large_command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"" ++ text_utils.repeat("x\\n", 20_000) ++ "\"}",
        },
        .success,
        null,
    );

    try std.testing.expectEqual(@as(usize, 0), failing_allocator.alloc_index);
    try std.testing.expectEqual(@as(usize, 0), files.items.len);
}

test "search file evidence normalizes missing and empty roots" {
    const alloc = std.testing.allocator;
    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }

    const calls = [_]ToolCall{
        .{
            .id = "call_empty_root",
            .name = "grep_files",
            .arguments_json = "{\"pattern\":\"needle\",\"path\":\"\"}",
        },
        .{
            .id = "call_default_root",
            .name = "glob_files",
            .arguments_json = "{\"pattern\":\"*.zig\"}",
        },
    };
    for (calls) |call| {
        try appendFileEvidenceForTool(alloc, &files, call, .success, null);
    }

    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings(".", files.items[0].path);
    try std.testing.expectEqualStrings(".", files.items[1].path);
}

test "read evidence trusts typed model coverage instead of output text" {
    const alloc = std.testing.allocator;
    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }

    const call = ToolCall{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"notes.txt\"}",
    };
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        null,
    );
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        .{ .model_view_covers_full_file = false },
    );
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        .{ .model_view_covers_full_file = true },
    );
    try appendFileEvidenceForTool(
        alloc,
        &files,
        call,
        .success,
        .{
            .model_view_covers_full_file = true,
            .truncated = true,
        },
    );

    try std.testing.expectEqual(@as(usize, 4), files.items.len);
    try std.testing.expect(!files.items[0].model_view_covers_full_file);
    try std.testing.expect(!files.items[1].model_view_covers_full_file);
    try std.testing.expect(files.items[2].model_view_covers_full_file);
    try std.testing.expect(!files.items[3].model_view_covers_full_file);
}

test "a search's fallback root, from its directory or its query, outlives the scratch its arguments parse in" {
    const alloc = std.testing.allocator;
    var files: std.ArrayList(types.FileEvidence) = .empty;
    defer {
        for (files.items) |file| freeTransientFileEvidence(alloc, file);
        files.deinit(alloc);
    }
    const calls = [_]ToolCall{
        .{ .id = "call_directory", .name = "grep_files", .arguments_json = "{\"pattern\":\"needle\",\"directory\":\"src\\/lib\"}" },
        .{ .id = "call_query", .name = "grep_files", .arguments_json = "{\"query\":\"needle\"}" },
    };
    for (calls) |call| try appendFileEvidenceForTool(alloc, &files, call, .success, null);
    try std.testing.expectEqual(@as(usize, 2), files.items.len);
    try std.testing.expectEqualStrings("src/lib", files.items[0].path);
    try std.testing.expectEqualStrings("needle", files.items[1].path);
}

test "file evidence parses a call's arguments in scratch, so the evidence helper keeps only the evidence" {
    var turn: testing_allocator.TurnArena = .init();
    defer turn.deinit();
    const alloc = turn.allocator();
    var files: std.ArrayList(types.FileEvidence) = .empty;
    // A write whose 64 KB of content the evidence does not keep.
    const call = ToolCall{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"" ++ text_utils.repeat("line of the file\\n", 4_000) ++ "\"}",
    };
    try appendFileEvidenceForTool(alloc, &files, call, .success, null);
    try std.testing.expectEqual(@as(usize, 1), files.items.len);
    try std.testing.expectEqualStrings("notes.txt", files.items[0].path);
    try std.testing.expect(turn.requested_bytes < 1024);
}

test "normal execution memory attaches marked permission feedback to its tool result" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_feedback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\",\"content\":\"original\"}",
    }};
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "wrote note.txt",
            .tool_call_id = "call_feedback",
            .tool_name = "write_file",
            .tool_result_status = .success,
        },
        .{
            .role = .user,
            .content = "read it after writing",
            .permission_feedback = true,
        },
        .{
            .role = .user,
            .content = "then summarize the exact contents",
            .permission_feedback = true,
        },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);

    try std.testing.expectEqual(@as(usize, 1), memory.tool_steps.len);
    const result = memory.tool_steps[0].tool_results[0];
    try std.testing.expectEqual(@as(usize, 2), result.permission_feedback.len);
    try std.testing.expectEqualStrings("read it after writing", result.permission_feedback[0]);
    try std.testing.expectEqualStrings(
        "then summarize the exact contents",
        result.permission_feedback[1],
    );
}

test "normal execution memory scans the deferred user tail by source call" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{\"command\":\"printf first\"}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{\"command\":\"printf second\"}" },
    };
    const messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{ .role = .tool, .content = "first command completed", .tool_call_id = calls[0].id, .tool_name = calls[0].name, .tool_result_status = .success },
        .{ .role = .tool, .content = "second command completed", .tool_call_id = calls[1].id, .tool_name = calls[1].name, .tool_result_status = .success },
        .{ .role = .user, .content = "first command feedback marker", .permission_feedback = true, .permission_feedback_tool_call_id = calls[0].id },
        .{ .role = .user, .content = "custom hint", .permission_feedback = false },
        .{ .role = .user, .content = "second command feedback marker", .permission_feedback = true, .permission_feedback_tool_call_id = calls[1].id },
    };

    const memory = try buildNormalChatExecutionMemory(alloc, &messages);
    defer types.freeExecutionMemory(alloc, memory);

    const results = memory.tool_steps[0].tool_results;
    try std.testing.expectEqual(@as(usize, 1), results[0].permission_feedback.len);
    try std.testing.expectEqualStrings("first command feedback marker", results[0].permission_feedback[0]);
    try std.testing.expectEqual(@as(usize, 1), results[1].permission_feedback.len);
    try std.testing.expectEqualStrings("second command feedback marker", results[1].permission_feedback[0]);
}

test "normal execution-memory builders produce identical durable projection" {
    const alloc = std.testing.allocator;
    var first_calls = [_]ToolCall{
        .{
            .id = "sk-abcdefghijklmnop",
            .name = "read_file",
            .arguments_json = "{\"path\":\"notes.txt\"}",
        },
        .{
            .id = "call_search",
            .name = "grep_files",
            .arguments_json = "{\"path\":\"src\",\"query\":\"needle\"}",
        },
    };
    var second_calls = [_]ToolCall{.{
        .id = "call_write",
        .name = "write_file",
        .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"updated\"}",
    }};
    const chat_messages = [_]types.ChatMessage{
        .{
            .role = .assistant,
            .content = "first assistant sk-abcdefghijklmnop",
            .tool_calls = first_calls[0..],
        },
        .{
            .role = .tool,
            .content = "ignored unmatched result",
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = "sk-abcdefghijklmnop full file",
            .tool_call_id = first_calls[0].id,
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .model_view_covers_full_file = true,
            },
        },
        .{
            .role = .tool,
            .content = "search failed",
            .tool_call_id = first_calls[1].id,
            .tool_name = "grep_files",
            .tool_result_status = .failure,
            .tool_result_memory = .{
                .output_handle = "result-call_search-grep_files.txt",
                .preview = "search preview",
                .output_bytes = 128,
                .stored_output_bytes = 64,
                .truncated = true,
            },
        },
        .{
            .role = .user,
            .content = "after reading, summarize the file",
            .permission_feedback = true,
            .permission_feedback_tool_call_id = first_calls[0].id,
        },
        .{ .role = .user, .content = "separator" },
        .{
            .role = .assistant,
            .tool_calls = second_calls[0..],
        },
        .{
            .role = .tool,
            .tool_call_id = second_calls[0].id,
            .tool_name = "write_file",
            .tool_result_status = .success,
        },
    };
    const message_messages = [_]message.Message{
        message.Message.assistantBorrowed(
            "first assistant sk-abcdefghijklmnop",
            first_calls[0..],
        ),
        .{
            .role = .tool,
            .content = .{ .text = "ignored unmatched result" },
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = .{ .text = "sk-abcdefghijklmnop full file" },
            .tool_call_id = first_calls[0].id,
            .tool_name = "read_file",
            .tool_result_status = .success,
            .tool_result_memory = .{
                .model_view_covers_full_file = true,
            },
        },
        .{
            .role = .tool,
            .content = .{ .text = "search failed" },
            .tool_call_id = first_calls[1].id,
            .tool_name = "grep_files",
            .tool_result_status = .failure,
            .tool_result_memory = .{
                .output_handle = "result-call_search-grep_files.txt",
                .preview = "search preview",
                .output_bytes = 128,
                .stored_output_bytes = 64,
                .truncated = true,
            },
        },
        .{
            .role = .user,
            .content = .{ .text = "after reading, summarize the file" },
            .permission_feedback = true,
            .permission_feedback_tool_call_id = first_calls[0].id,
        },
        message.Message.userText("separator"),
        message.Message.assistantBorrowed(null, second_calls[0..]),
        .{
            .role = .tool,
            .tool_call_id = second_calls[0].id,
            .tool_name = "write_file",
            .tool_result_status = .success,
        },
    };

    const chat_memory = try buildNormalChatExecutionMemory(alloc, &chat_messages);
    defer types.freeExecutionMemory(alloc, chat_memory);
    const message_memory = try buildNormalMessageExecutionMemory(
        alloc,
        &message_messages,
    );
    defer types.freeExecutionMemory(alloc, message_memory);

    try expectEquivalentNormalExecutionMemory(chat_memory, message_memory);
    try std.testing.expectEqual(@as(usize, 2), chat_memory.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 3), chat_memory.files.len);
    try std.testing.expectEqualStrings(
        "read_file",
        chat_memory.tool_steps[0].tool_calls[0].name,
    );
    try std.testing.expectEqualStrings(
        "grep_files",
        chat_memory.tool_steps[0].tool_calls[1].name,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        chat_memory.tool_steps[0].tool_results[0].tool_name,
    );
    try std.testing.expectEqualStrings(
        "grep_files",
        chat_memory.tool_steps[0].tool_results[1].tool_name,
    );
    try std.testing.expectEqualStrings("notes.txt", chat_memory.files[0].path);
    try std.testing.expectEqualStrings("src", chat_memory.files[1].path);
    try std.testing.expectEqualStrings("notes.txt", chat_memory.files[2].path);
    try std.testing.expect(chat_memory.files[0].stale);
    try std.testing.expect(chat_memory.files[0].model_view_covers_full_file);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, chat_memory.tool_steps[0].tool_results[1].status);
    try std.testing.expectEqual(
        @as(usize, 1),
        chat_memory.tool_steps[0].tool_results[0].permission_feedback.len,
    );
    try std.testing.expectEqualStrings(
        "after reading, summarize the file",
        chat_memory.tool_steps[0].tool_results[0].permission_feedback[0],
    );
    try std.testing.expectEqual(
        @as(usize, 0),
        chat_memory.tool_steps[0].tool_results[1].permission_feedback.len,
    );
    try std.testing.expectEqualStrings("", chat_memory.tool_steps[1].tool_results[0].output);
    try std.testing.expectEqualStrings(
        chat_messages[2].content.?,
        chat_memory.tool_steps[0].tool_results[0].output,
    );
    try std.testing.expect(!std.mem.eql(
        u8,
        first_calls[0].id,
        chat_memory.tool_steps[0].tool_calls[0].id,
    ));
    try std.testing.expectEqualStrings(
        chat_memory.tool_steps[0].tool_results[0].tool_call_id,
        chat_memory.tool_steps[0].tool_calls[0].id,
    );
}

test "normal execution-memory builders reject missing tool result status identically" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_missing_status",
        .name = "read_file",
        .arguments_json = "{\"path\":\"missing.txt\"}",
    }};
    const chat_messages = [_]types.ChatMessage{
        .{ .role = .assistant, .tool_calls = calls[0..] },
        .{
            .role = .tool,
            .content = "ignored unmatched",
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = "missing status",
            .tool_call_id = calls[0].id,
            .tool_name = calls[0].name,
        },
    };
    const message_messages = [_]message.Message{
        message.Message.assistantBorrowed(null, calls[0..]),
        .{
            .role = .tool,
            .content = .{ .text = "ignored unmatched" },
            .tool_call_id = "unmatched",
        },
        .{
            .role = .tool,
            .content = .{ .text = "missing status" },
            .tool_call_id = calls[0].id,
            .tool_name = calls[0].name,
        },
    };

    try std.testing.expectError(
        error.MissingToolResultStatus,
        buildNormalChatExecutionMemory(alloc, &chat_messages),
    );
    try std.testing.expectError(
        error.MissingToolResultStatus,
        buildNormalMessageExecutionMemory(alloc, &message_messages),
    );
}

test "normal execution-memory builders clean every allocation failure" {
    const ChatCheck = struct {
        fn run(alloc: Allocator) !void {
            var calls = [_]ToolCall{
                .{
                    .id = "call_read",
                    .name = "read_file",
                    .arguments_json = "{\"path\":\"notes.txt\"}",
                },
                .{
                    .id = "call_write",
                    .name = "write_file",
                    .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"updated\"}",
                },
            };
            const messages = [_]types.ChatMessage{
                .{
                    .role = .assistant,
                    .content = "assistant",
                    .tool_calls = calls[0..],
                },
                .{
                    .role = .tool,
                    .content = "read result",
                    .tool_call_id = calls[0].id,
                    .tool_name = calls[0].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .model_view_covers_full_file = true,
                    },
                },
                .{
                    .role = .tool,
                    .content = "write result",
                    .tool_call_id = calls[1].id,
                    .tool_name = calls[1].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .output_handle = "result-call_write-write_file.txt",
                        .preview = "write preview",
                        .output_bytes = 256,
                        .stored_output_bytes = 128,
                        .truncated = true,
                    },
                },
            };

            const memory = buildNormalChatExecutionMemory(alloc, &messages) catch |err|
                return switch (err) {
                    else => err,
                };
            defer types.freeExecutionMemory(alloc, memory);
            try std.testing.expectEqual(@as(usize, 2), memory.files.len);
            try std.testing.expect(memory.files[0].stale);
        }
    };
    const MessageCheck = struct {
        fn run(alloc: Allocator) !void {
            var calls = [_]ToolCall{
                .{
                    .id = "call_read",
                    .name = "read_file",
                    .arguments_json = "{\"path\":\"notes.txt\"}",
                },
                .{
                    .id = "call_write",
                    .name = "write_file",
                    .arguments_json = "{\"path\":\"notes.txt\",\"content\":\"updated\"}",
                },
            };
            const messages = [_]message.Message{
                message.Message.assistantBorrowed("assistant", calls[0..]),
                .{
                    .role = .tool,
                    .content = .{ .text = "read result" },
                    .tool_call_id = calls[0].id,
                    .tool_name = calls[0].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .model_view_covers_full_file = true,
                    },
                },
                .{
                    .role = .tool,
                    .content = .{ .text = "write result" },
                    .tool_call_id = calls[1].id,
                    .tool_name = calls[1].name,
                    .tool_result_status = .success,
                    .tool_result_memory = .{
                        .output_handle = "result-call_write-write_file.txt",
                        .preview = "write preview",
                        .output_bytes = 256,
                        .stored_output_bytes = 128,
                        .truncated = true,
                    },
                },
            };

            const memory = buildNormalMessageExecutionMemory(alloc, &messages) catch |err|
                return switch (err) {
                    else => err,
                };
            defer types.freeExecutionMemory(alloc, memory);
            try std.testing.expectEqual(@as(usize, 2), memory.files.len);
            try std.testing.expect(memory.files[0].stale);
        }
    };

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        ChatCheck.run,
        .{},
    );
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        MessageCheck.run,
        .{},
    );
}

test "normal execution-memory builders skip non-tool messages without allocation" {
    const chat_messages = [_]types.ChatMessage{
        .{ .role = .system, .content = "ignored" },
        .{ .role = .user, .content = "ignored" },
        .{ .role = .assistant, .content = "ignored" },
    };
    const message_messages = [_]message.Message{
        message.Message.systemText("ignored"),
        message.Message.userText("ignored"),
        message.Message.assistantBorrowed("ignored", &.{}),
    };
    var chat_failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );
    var message_failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );

    const chat_memory = try buildNormalChatExecutionMemory(
        chat_failing.allocator(),
        &chat_messages,
    );
    defer types.freeExecutionMemory(chat_failing.allocator(), chat_memory);
    const message_memory = try buildNormalMessageExecutionMemory(
        message_failing.allocator(),
        &message_messages,
    );
    defer types.freeExecutionMemory(message_failing.allocator(), message_memory);

    try std.testing.expect(chat_memory.isEmpty());
    try std.testing.expect(message_memory.isEmpty());
}

fn expectEquivalentNormalExecutionMemory(
    expected: types.ExecutionMemory,
    actual: types.ExecutionMemory,
) !void {
    try std.testing.expectEqual(expected.tool_steps.len, actual.tool_steps.len);
    try std.testing.expectEqual(expected.files.len, actual.files.len);
    for (expected.tool_steps, actual.tool_steps) |expected_step, actual_step| {
        try expectOptionalStringEqual(expected_step.assistant, actual_step.assistant);
        try std.testing.expectEqual(expected_step.tool_calls.len, actual_step.tool_calls.len);
        try std.testing.expectEqual(expected_step.tool_results.len, actual_step.tool_results.len);
        for (expected_step.tool_calls, actual_step.tool_calls) |expected_call, actual_call| {
            try std.testing.expectEqualStrings(expected_call.id, actual_call.id);
            try std.testing.expectEqualStrings(expected_call.name, actual_call.name);
            try std.testing.expectEqualStrings(
                expected_call.arguments_json,
                actual_call.arguments_json,
            );
            try expectOptionalStringEqual(
                expected_call.provisional_id,
                actual_call.provisional_id,
            );
            try expectOptionalStringEqual(
                expected_call.provider_result,
                actual_call.provider_result,
            );
            try std.testing.expectEqual(
                expected_call.final_identity,
                actual_call.final_identity,
            );
            try std.testing.expectEqual(
                expected_call.provenance,
                actual_call.provenance,
            );
        }
        for (expected_step.tool_results, actual_step.tool_results) |expected_result, actual_result| {
            try std.testing.expectEqualStrings(
                expected_result.tool_call_id,
                actual_result.tool_call_id,
            );
            try std.testing.expectEqualStrings(
                expected_result.tool_name,
                actual_result.tool_name,
            );
            try std.testing.expectEqual(expected_result.status, actual_result.status);
            try std.testing.expectEqualStrings(expected_result.output, actual_result.output);
            try expectOptionalStringEqual(
                expected_result.output_handle,
                actual_result.output_handle,
            );
            try expectOptionalStringEqual(expected_result.preview, actual_result.preview);
            try std.testing.expectEqual(
                expected_result.output_bytes,
                actual_result.output_bytes,
            );
            try std.testing.expectEqual(
                expected_result.stored_output_bytes,
                actual_result.stored_output_bytes,
            );
            try std.testing.expectEqual(expected_result.truncated, actual_result.truncated);
            try std.testing.expectEqual(
                expected_result.provider_native,
                actual_result.provider_native,
            );
            try std.testing.expectEqual(
                expected_result.permission_feedback.len,
                actual_result.permission_feedback.len,
            );
            for (expected_result.permission_feedback, actual_result.permission_feedback) |expected_feedback, actual_feedback| {
                try std.testing.expectEqualStrings(expected_feedback, actual_feedback);
            }
            try std.testing.expect(expected_result.created_at_ms > 0);
            try std.testing.expect(actual_result.created_at_ms > 0);
        }
    }
    for (expected.files, actual.files) |expected_file, actual_file| {
        try std.testing.expectEqualStrings(expected_file.path, actual_file.path);
        try expectOptionalStringEqual(expected_file.new_path, actual_file.new_path);
        try std.testing.expectEqualStrings(
            expected_file.tool_call_id,
            actual_file.tool_call_id,
        );
        try std.testing.expectEqualStrings(expected_file.tool_name, actual_file.tool_name);
        try std.testing.expectEqual(expected_file.action, actual_file.action);
        try std.testing.expectEqual(expected_file.status, actual_file.status);
        try std.testing.expectEqual(
            expected_file.model_view_covers_full_file,
            actual_file.model_view_covers_full_file,
        );
        try std.testing.expectEqual(expected_file.stale, actual_file.stale);
    }
}

fn expectOptionalStringEqual(
    expected: ?[]const u8,
    actual: ?[]const u8,
) !void {
    if (expected) |expected_text| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualStrings(expected_text, actual.?);
    } else {
        try std.testing.expect(actual == null);
    }
}
