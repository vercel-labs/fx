const std = @import("std");
const collections = @import("../shared/collections.zig");
const agent_frame = @import("../shared/agent_frame.zig");
const recovery_prompt = @import("../shared/recovery_prompt.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const kernel_agent = @import("../agent/runtime/agent.zig");
const cache_warmer = @import("../agent/runtime/cache_warmer.zig");
const host_target = @import("../hosts/target.zig");
const core_types = @import("../shared/types.zig");
const history_range = @import("../shared/history_range.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const message = @import("../shared/message.zig");
const language_script = @import("../shared/language_script.zig");
const tool_result_errors = @import("../tooling/tool_result_errors.zig");
const toolbox = @import("../tooling/toolbox.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const image_attachments = @import("../images/image_attachments.zig");
const compactor = @import("../compactor/compactor.zig");
const model_provider = @import("../config/model_provider.zig");
const served_model = @import("../config/served_model.zig");
const web_fetch_artifacts = @import("web_fetch_artifacts.zig");
const command_replay_store = @import("command_replay_store.zig");
const session_child_store = @import("session_child_store.zig");
const managed_execution = @import("../execution/managed_execution.zig");
const sort_utils = @import("../shared/sort_utils.zig");
const text_utils = @import("../shared/text_utils.zig");
const Allocator = std.mem.Allocator;

const compact_continuation_preamble = "This session is being continued from earlier compacted context. The summary below covers the earlier portion of the conversation.\n\n";
const compact_recent_messages_note = "Recent conversation turns are preserved verbatim.";
const compact_direct_resume_instruction = "Continue the conversation from where it left off without asking the user to repeat context. Resume directly.";

const interrupted_turn_notice: core_types.SemanticNotice = .{
    .topic = "",
    .tone = .cancelled,
    .body = "Cancelled",
};

const failed_turn_notice: core_types.SemanticNotice = .{
    .topic = "",
    .tone = .@"error",
    .body = "Failed",
};

/// A turn fx itself stopped, by crashing or closing, which the next launch
/// sends again.
const stopped_turn_notice: core_types.SemanticNotice = .{
    .topic = "",
    .tone = .warning,
    .body = "fx stopped before this turn finished",
};

pub fn interruptedTurnNotice(entry: InterruptedHistoryTurn) core_types.SemanticNotice {
    if (entry.stopped_by_exit) return stopped_turn_notice;
    return switch (entry.terminal_reason) {
        .cancelled => interrupted_turn_notice,
        .failed => failed_turn_notice,
    };
}

const interrupted_turn_context =
    "<turn_aborted>\n" ++
    "The previous turn ended before completion. Any tools or commands may have partially executed. " ++
    "Do not continue this request unless the user explicitly asks to continue.\n" ++
    "</turn_aborted>";

/// What the model reads in place of a user message when the app resumes a
/// request a previous fx process left unfinished. The turn before it is the
/// interrupted one, and a tool that was running there is answered as
/// possibly run.
pub const resumed_request_prompt =
    "<session_resumed>\n" ++
    "fx stopped before the previous turn finished, because it crashed or its window was closed. " ++
    "A tool that was running may have partly run. Check what finished, rerun only what is safe to repeat, " ++
    "and continue the previous request.\n" ++
    "</session_resumed>";

/// What the model reads in place of `resumed_request_prompt` when the turn fx
/// stopped ran no tool: that turn is projected as the user's own message, so
/// there is nothing to check and nothing to say no to.
const resumed_request_note_no_tool =
    "<session_resumed>\n" ++
    "fx stopped before it answered the message above, because it crashed or its window was closed. " ++
    "Nothing ran. Answer that message now.\n" ++
    "</session_resumed>";

/// Whether an interrupted turn ran no tool at all. A tool fx stopped in the
/// middle of is not `tool_call`: the session repairs it into a step of its
/// own, answered as possibly run.
fn ranNothing(entry: core_types.InterruptedHistoryTurn) bool {
    return entry.tool_call == null and entry.completed_tool_names.len == 0 and entry.execution.tool_steps.len == 0;
}

/// Drops trailing interrupted turns that were themselves resumes and ran
/// nothing, so a request closed twice continues the turn fx stopped first.
pub fn withoutSupersededResumes(history: []const HistoryTurn) []const HistoryTurn {
    var end = history.len;
    while (end > 0) : (end -= 1) {
        switch (history[end - 1]) {
            .interrupted => |entry| if (ranNothing(entry) and std.mem.eql(u8, entry.user.text, resumed_request_prompt)) continue,
            else => {},
        }
        break;
    }
    return history[0..end];
}

/// Whether a prompt is the text fx sends for a resumed request.
pub fn isResumePrompt(text: []const u8) bool {
    return std.mem.eql(u8, text, resumed_request_prompt);
}

/// Whether a turn is a resume fx sent for a request it stopped. Its saved
/// text is always `resumed_request_prompt`; the projection picks the note.
fn isResumeTurn(turn: HistoryTurn) bool {
    const text = switch (turn) {
        .assistant => |entry| entry.user.text,
        .interrupted => |entry| entry.user.text,
        .compacted_summary => return false,
    };
    return isResumePrompt(text);
}

/// A resume that ran nothing before fx resumed the request again: the later
/// resume dropped it, so every later request drops it too.
pub fn isSupersededResume(history: []const HistoryTurn, index: usize) bool {
    if (index + 1 >= history.len) return false;
    return switch (history[index]) {
        .interrupted => |entry| ranNothing(entry) and isResumeTurn(history[index]) and isResumeTurn(history[index + 1]),
        else => false,
    };
}

/// A handoff or a later resume continues the task without an abort note.
fn continuesInterruptedTurn(history: []const HistoryTurn, index: usize) bool {
    if (history[index] != .interrupted) return false;
    if (history[index].interrupted.steering_handoff) return true;
    var next = index + 1;
    while (next < history.len and isSupersededResume(history, next)) next += 1;
    return next < history.len and isResumeTurn(history[next]);
}

/// The note a resumed request sends. A stopped turn that ran a tool keeps
/// the caveat that it may have partly run; one that ran nothing is the
/// user's message, still to answer.
pub fn resumedRequestNote(history: []const HistoryTurn) []const u8 {
    if (history.len == 0) return resumed_request_note_no_tool;
    return switch (history[history.len - 1]) {
        .interrupted => |entry| if (ranNothing(entry)) resumed_request_note_no_tool else resumed_request_prompt,
        else => resumed_request_note_no_tool,
    };
}

/// What the transcript shows in place of `resumed_request_prompt`, live and
/// when the session is replayed.
pub const resumed_request_notice: core_types.SemanticNotice = .{
    .topic = "session",
    .tone = .neutral,
    .body = "Resuming the interrupted request",
};

/// What the transcript shows, in place of `resumed_request_notice`, when a
/// turn that stopped for an upgrade's restart goes on after it.
pub const continued_turn_notice: core_types.SemanticNotice = .{
    .topic = "update",
    .tone = .neutral,
    .body = "continuing the turn after the update",
};

pub fn projectSnapshotLocator(buffer: []u8, path: []const u8) ![]const u8 {
    if (!std.Io.Dir.path.isAbsolute(path)) return path;
    return std.mem.print(buffer, "images/{s}", .{std.Io.Dir.path.basename(path)});
}

pub const interrupted_before_completion_output = "The previous response ended before completion.";
pub const aborted_tool_output = "aborted by user";

/// Conversation language tag stored in session records.
pub const ConversationLanguage = core_types.ConversationLanguage;
/// Image attachment metadata stored on user turns.
pub const ImageAttachment = core_types.ImageAttachment;
/// User-side text and image attachments for a stored history turn.
pub const UserTurn = core_types.UserTurn;
/// Gateway tool call metadata stored when an interrupted turn is cancelled during a tool call.
pub const ToolCall = core_types.ToolCall;
/// Stored assistant response paired with the user turn that produced it.
pub const AssistantHistoryTurn = core_types.AssistantHistoryTurn;
/// Stored background command metadata paired with the user turn that produced it.
pub const CancelledCommandPresentation = core_types.CancelledCommandPresentation;
/// Stored interrupted turn marker, optionally paired with the active tool call.
pub const InterruptedHistoryTurn = core_types.InterruptedHistoryTurn;
pub const InterruptedTerminalReason = core_types.InterruptedTerminalReason;

fn formatInterruptedToolOutput(
    alloc: Allocator,
    entry: InterruptedHistoryTurn,
) ![]u8 {
    const presentation = entry.cancelled_command orelse
        return alloc.dupe(u8, aborted_tool_output);
    const replay = presentation.output_replay orelse
        return alloc.dupe(u8, aborted_tool_output);
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return alloc.dupe(u8, aborted_tool_output),
    };
    return command_replay_store.appendModelHandleNotice(
        alloc,
        aborted_tool_output,
        descriptor.handle,
    ) catch |err| switch (err) {
        error.InvalidReplayHandle => {
            debug_trace.logf(
                "session",
                "cancelled command replay handle omitted from model context handle_bytes={d}",
                .{descriptor.handle.len},
            );
            return alloc.dupe(u8, aborted_tool_output);
        },
        else => return err,
    };
}

/// Stored compacted context summary produced by core history compaction.
pub const CompactedSummaryHistoryTurn = core_types.CompactedSummaryHistoryTurn;
/// One persisted session history record.
pub const HistoryTurn = core_types.HistoryTurn;
pub const freeUserTurn = core_types.freeUserTurn;
pub const dupeUserTurn = core_types.dupeUserTurn;
pub const max_work_id_bytes: usize = 128;

const WorkIdAssociation = enum {
    none,
    copy_event,
    already_associated,
};

const WorkIdError = error{
    InvalidWorkId,
    ConflictingWorkId,
};

pub fn validateWorkId(work_id: []const u8) WorkIdError!void {
    if (work_id.len == 0 or work_id.len > max_work_id_bytes or
        !std.unicode.utf8ValidateSlice(work_id) or
        std.mem.findScalar(u8, work_id, 0) != null)
    {
        return error.InvalidWorkId;
    }
}

pub fn historyTurnWorkId(turn: HistoryTurn) ?[]const u8 {
    return switch (turn) {
        .assistant => |entry| entry.user.work_id,
        .interrupted => |entry| entry.user.work_id,
        .compacted_summary => null,
    };
}

/// Purely decides how authoritative event provenance relates to one turn.
pub fn decideWorkIdAssociation(
    turn: HistoryTurn,
    event_work_id: ?[]const u8,
) WorkIdError!WorkIdAssociation {
    const turn_work_id = historyTurnWorkId(turn);
    if (turn_work_id) |work_id| try validateWorkId(work_id);
    if (event_work_id) |work_id| try validateWorkId(work_id);

    if (event_work_id == null) {
        return if (turn_work_id == null) .none else error.ConflictingWorkId;
    }
    if (turn == .compacted_summary) return error.ConflictingWorkId;
    if (turn_work_id) |work_id| {
        return if (std.mem.eql(u8, work_id, event_work_id.?))
            .already_associated
        else
            error.ConflictingWorkId;
    }
    return .copy_event;
}

/// Installs a separately owned work ID after pure association succeeds.
pub fn copyWorkIdToTurn(
    alloc: Allocator,
    turn: *HistoryTurn,
    work_id: []const u8,
) (Allocator.Error || WorkIdError)!void {
    if (try decideWorkIdAssociation(turn.*, work_id) != .copy_event) return;
    const owned = try alloc.dupe(u8, work_id);
    switch (turn.*) {
        .assistant => |*entry| entry.user.work_id = owned,
        .interrupted => |*entry| entry.user.work_id = owned,
        .compacted_summary => unreachable,
    }
}

pub const freeHistoryTurn = core_types.freeHistoryTurn;
pub const dupeToolCall = core_types.dupeToolCall;
pub const freeToolCall = core_types.freeToolCall;
pub const freeCompletedToolNames = core_types.freeCompletedToolNames;
pub const ExecutionMemory = core_types.ExecutionMemory;
pub const ToolExecutionStep = core_types.ToolExecutionStep;
pub const PersistedToolResult = core_types.PersistedToolResult;
pub const PersistedToolStatus = core_types.PersistedToolStatus;
pub const FileEvidence = core_types.FileEvidence;
pub const FileEvidenceAction = core_types.FileEvidenceAction;
pub const freeExecutionMemory = core_types.freeExecutionMemory;
pub const freeToolCallSlice = core_types.freeToolCallSlice;
pub const freePersistedToolResults = core_types.freePersistedToolResults;

/// Builds a sorted, independently owned attachment catalog from complete
/// canonical history plus current-turn images. The caller frees the returned
/// slice with `core_types.freeImageAttachmentSlice` using the same allocator.
pub fn collect_image_catalog(
    alloc: Allocator,
    canonical_history: []const HistoryTurn,
    current_images: []const ImageAttachment,
) (Allocator.Error || error{
    ImageCatalogTooLarge,
    InvalidImageId,
    DuplicateImageId,
})![]ImageAttachment {
    var attachment_count = current_images.len;
    for (canonical_history) |turn| {
        attachment_count = std.math.add(
            usize,
            attachment_count,
            images_for_history_turn(turn).len,
        ) catch return error.ImageCatalogTooLarge;
    }
    if (attachment_count == 0) return &.{};

    const catalog = try alloc.alloc(ImageAttachment, attachment_count);
    errdefer alloc.free(catalog);
    var copied: usize = 0;
    errdefer for (catalog[0..copied]) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    };

    for (canonical_history) |turn| {
        for (images_for_history_turn(turn)) |attachment| {
            catalog[copied] = try core_types.dupeImageAttachment(alloc, attachment);
            copied += 1;
        }
    }
    for (current_images) |attachment| {
        catalog[copied] = try core_types.dupeImageAttachment(alloc, attachment);
        copied += 1;
    }

    sort_utils.sort(ImageAttachment, catalog, {}, image_id_less_than);
    var previous_id: ?usize = null;
    for (catalog) |attachment| {
        if (attachment.id == 0) return error.InvalidImageId;
        if (previous_id == attachment.id) return error.DuplicateImageId;
        previous_id = attachment.id;
    }
    std.debug.assert(image_attachments.imageAttachmentsSortedById(catalog));
    return catalog;
}

/// Returns a new owned catalog containing any image authority introduced by a
/// completed history turn. Existing IDs must either match exactly or the
/// queued catalog is rejected as stale.
pub fn merge_image_catalog_history_turn(
    alloc: Allocator,
    catalog: []const ImageAttachment,
    turn: HistoryTurn,
) (Allocator.Error || error{
    ImageCatalogTooLarge,
    InvalidImageId,
    DuplicateImageId,
    StaleImageCatalog,
})![]ImageAttachment {
    try validate_image_catalog(catalog);
    const additions = images_for_history_turn(turn);
    var missing_count: usize = 0;
    for (additions, 0..) |addition, index| {
        if (addition.id == 0) return error.InvalidImageId;
        for (additions[0..index]) |prior| {
            if (prior.id == addition.id) return error.DuplicateImageId;
        }
        if (image_attachment_for_id(catalog, addition.id)) |existing| {
            if (!image_attachments_equal(existing, addition)) return error.StaleImageCatalog;
        } else {
            missing_count += 1;
        }
    }

    const attachment_count = std.math.add(usize, catalog.len, missing_count) catch
        return error.ImageCatalogTooLarge;
    if (attachment_count == 0) return &.{};
    const merged = try alloc.alloc(ImageAttachment, attachment_count);
    errdefer alloc.free(merged);
    var copied: usize = 0;
    errdefer for (merged[0..copied]) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    };
    for (catalog) |attachment| {
        merged[copied] = try core_types.dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    for (additions) |attachment| {
        if (image_attachment_for_id(catalog, attachment.id) != null) continue;
        merged[copied] = try core_types.dupeImageAttachment(alloc, attachment);
        copied += 1;
    }
    sort_utils.sort(ImageAttachment, merged, {}, image_id_less_than);
    try validate_image_catalog(merged);
    return merged;
}

fn validate_image_catalog(catalog: []const ImageAttachment) error{
    InvalidImageId,
    DuplicateImageId,
}!void {
    var previous_id: ?usize = null;
    for (catalog) |attachment| {
        if (attachment.id == 0) return error.InvalidImageId;
        if (previous_id != null and previous_id.? >= attachment.id) {
            if (previous_id.? == attachment.id) return error.DuplicateImageId;
            return error.InvalidImageId;
        }
        previous_id = attachment.id;
    }
}

fn image_attachment_for_id(
    attachments: []const ImageAttachment,
    id: usize,
) ?ImageAttachment {
    for (attachments) |attachment| {
        if (attachment.id == id) return attachment;
    }
    return null;
}

fn image_attachments_equal(lhs: ImageAttachment, rhs: ImageAttachment) bool {
    return lhs.id == rhs.id and
        std.mem.eql(u8, lhs.path, rhs.path) and
        std.mem.eql(u8, lhs.media_type, rhs.media_type) and
        optionalBytesEqual(lhs.snapshot_path, rhs.snapshot_path) and
        optionalBytesEqual(lhs.snapshot_sha256, rhs.snapshot_sha256);
}

fn optionalBytesEqual(lhs: ?[]const u8, rhs: ?[]const u8) bool {
    if (lhs == null or rhs == null) return lhs == null and rhs == null;
    return std.mem.eql(u8, lhs.?, rhs.?);
}

fn images_for_history_turn(turn: HistoryTurn) []const ImageAttachment {
    return switch (turn) {
        .compacted_summary => &.{},
        .assistant => |entry| entry.user.images,
        .interrupted => |entry| entry.user.images,
    };
}

fn mutable_images_for_history_turn(turn: *HistoryTurn) []ImageAttachment {
    return switch (turn.*) {
        .compacted_summary => &.{},
        .assistant => |*entry| entry.user.images,
        .interrupted => |*entry| entry.user.images,
    };
}

fn user_text_for_history_turn(turn: HistoryTurn) []const u8 {
    return switch (turn) {
        .compacted_summary => "",
        .assistant => |entry| entry.user.text,
        .interrupted => |entry| entry.user.text,
    };
}

const LegacyImagePlaceholderIterator = struct {
    text: []const u8,
    offset: usize = 0,

    const prefix = "[Image #";
    const Slot = struct {
        id: ?usize,
        start: usize,
        length: usize,
    };

    fn next(self: *@This()) ?Slot {
        const relative_start = std.mem.find(u8, self.text[self.offset..], prefix) orelse
            return null;
        const start = self.offset + relative_start;
        if (image_attachments.matchImagePlaceholder(self.text, start)) |match| {
            self.offset = start + match.length;
            return .{ .id = match.id, .start = start, .length = match.length };
        }

        const body_start = start + prefix.len;
        self.offset = if (std.mem.findScalar(u8, self.text[body_start..], ']')) |relative_end|
            body_start + relative_end + 1
        else
            body_start;
        return .{ .id = null, .start = start, .length = self.offset - start };
    }
};

const LegacyImageRepair = struct {
    turn_index: usize,
    image_index: usize,
    placeholder: ?LegacyImagePlaceholderIterator.Slot,
    assigned_id: usize = 0,
};

const LegacyTurnTextRepair = struct {
    turn_index: usize,
    text: []u8,
};

fn history_placeholder_id_count(history: []const HistoryTurn, id: usize) usize {
    var count: usize = 0;
    for (history) |turn| {
        var placeholders = LegacyImagePlaceholderIterator{
            .text = user_text_for_history_turn(turn),
        };
        while (placeholders.next()) |placeholder| {
            if (placeholder.id != null and placeholder.id.? == id) count += 1;
        }
    }
    return count;
}

fn legacy_placeholder_claim(
    history: []const HistoryTurn,
    placeholder: ?LegacyImagePlaceholderIterator.Slot,
) ?usize {
    const slot = placeholder orelse return null;
    const placeholder_id = slot.id orelse return null;
    if (placeholder_id == 0) return null;
    if (history_placeholder_id_count(history, placeholder_id) != 1) return null;
    if (history_contains_image_id(history, placeholder_id)) return null;
    return placeholder_id;
}

fn legacy_repairs_contain_id(repairs: []const LegacyImageRepair, id: usize) bool {
    for (repairs) |repair| {
        if (repair.assigned_id == id) return true;
    }
    return false;
}

fn assign_legacy_image_ids(
    history: []const HistoryTurn,
    repairs: []LegacyImageRepair,
) error{ImageIdOverflow}!void {
    for (repairs) |*repair| {
        repair.assigned_id = legacy_placeholder_claim(history, repair.placeholder) orelse 0;
    }

    var candidate: usize = 1;
    for (repairs) |*repair| {
        if (repair.assigned_id != 0) continue;
        while (history_contains_image_id(history, candidate) or
            legacy_repairs_contain_id(repairs, candidate))
        {
            candidate = std.math.add(usize, candidate, 1) catch
                return error.ImageIdOverflow;
        }
        repair.assigned_id = candidate;
    }
}

fn rebuilt_legacy_turn_text(
    alloc: Allocator,
    history: []const HistoryTurn,
    turn_index: usize,
    repairs: []const LegacyImageRepair,
) Allocator.Error!?[]u8 {
    const text = user_text_for_history_turn(history[turn_index]);
    var needs_rebuild = false;
    for (repairs) |repair| {
        if (repair.turn_index != turn_index) continue;
        const placeholder = repair.placeholder orelse continue;
        const legacy_id = placeholder.id orelse continue;
        if (legacy_id != repair.assigned_id) needs_rebuild = true;
    }
    if (!needs_rebuild) return null;

    var rebuilt: std.Io.Writer.Allocating = .init(alloc);
    errdefer rebuilt.deinit();
    var cursor: usize = 0;
    for (repairs) |repair| {
        if (repair.turn_index != turn_index) continue;
        const placeholder = repair.placeholder orelse continue;
        const legacy_id = placeholder.id orelse continue;
        if (legacy_id == repair.assigned_id) continue;

        std.debug.assert(placeholder.start >= cursor);
        std.debug.assert(placeholder.start + placeholder.length <= text.len);
        rebuilt.writer.writeAll(text[cursor..placeholder.start]) catch return error.OutOfMemory;
        image_attachments.writeImagePlaceholder(&rebuilt.writer, repair.assigned_id) catch return error.OutOfMemory;
        cursor = placeholder.start + placeholder.length;
    }
    rebuilt.writer.writeAll(text[cursor..]) catch return error.OutOfMemory;
    return rebuilt.toOwnedSlice() catch return error.OutOfMemory;
}

fn mutable_user_for_history_turn(turn: *HistoryTurn) ?*UserTurn {
    return switch (turn.*) {
        .compacted_summary => null,
        .assistant => |*entry| &entry.user,
        .interrupted => |*entry| &entry.user,
    };
}

/// Repairs image IDs omitted by the legacy session deep-copy path. This is
/// only for allocator-owned history loaded from durable storage. Rebuilt text
/// remains owned by its history turn. Returns whether any attachment changed.
pub fn repair_legacy_zero_image_ids(
    alloc: Allocator,
    history: []HistoryTurn,
) (Allocator.Error || error{ImageIdOverflow})!bool {
    var repairs: collections.List(LegacyImageRepair) = .empty;
    defer repairs.deinit(alloc);
    for (history, 0..) |*turn, turn_index| {
        var placeholders = LegacyImagePlaceholderIterator{
            .text = user_text_for_history_turn(turn.*),
        };
        for (mutable_images_for_history_turn(turn), 0..) |attachment, image_index| {
            const placeholder = placeholders.next();
            if (attachment.id != 0) continue;
            try repairs.append(alloc, .{
                .turn_index = turn_index,
                .image_index = image_index,
                .placeholder = placeholder,
            });
        }
    }
    if (repairs.items.len == 0) return false;

    try assign_legacy_image_ids(history, repairs.items);

    var text_repairs: collections.List(LegacyTurnTextRepair) = .empty;
    defer text_repairs.deinit(alloc);
    errdefer for (text_repairs.items) |repair| alloc.free(repair.text);
    for (history, 0..) |_, turn_index| {
        const rebuilt = try rebuilt_legacy_turn_text(
            alloc,
            history,
            turn_index,
            repairs.items,
        ) orelse continue;
        text_repairs.append(alloc, .{ .turn_index = turn_index, .text = rebuilt }) catch |err| {
            alloc.free(rebuilt);
            return err;
        };
    }

    for (repairs.items) |repair| {
        mutable_images_for_history_turn(&history[repair.turn_index])[repair.image_index].id =
            repair.assigned_id;
    }
    for (text_repairs.items) |repair| {
        const user = mutable_user_for_history_turn(&history[repair.turn_index]).?;
        alloc.free(user.text);
        user.text = repair.text;
    }
    return true;
}

fn make_owned_legacy_image_turn(
    alloc: Allocator,
    text: []const u8,
    assistant: []const u8,
    path: []const u8,
) !HistoryTurn {
    var turn = try makeAssistantTurn(alloc, text, assistant);
    errdefer freeHistoryTurn(alloc, turn);
    turn.assistant.user.images = try core_types.dupeImageAttachmentSlice(alloc, &.{.{
        .path = @constCast(path),
        .media_type = @constCast("image/png"),
    }});
    return turn;
}

test "a turn fx stopped by crashing or closing reads as stopped, not failed or cancelled" {
    const stopped: InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .terminal_reason = .failed, .stopped_by_exit = true };
    try std.testing.expectEqualStrings("fx stopped before this turn finished", interruptedTurnNotice(stopped).body);
    try std.testing.expectEqual(core_types.NoticeTone.warning, interruptedTurnNotice(stopped).tone);
    // Esc and a turn that failed keep their own notices.
    const cancelled: InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .terminal_reason = .cancelled };
    try std.testing.expectEqualStrings("Cancelled", interruptedTurnNotice(cancelled).body);
    const failed: InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("go") }, .terminal_reason = .failed };
    try std.testing.expectEqualStrings("Failed", interruptedTurnNotice(failed).body);
}

test "legacy image repair rewrites repeated per-turn ordinals to stable session ids" {
    const alloc = std.testing.allocator;
    const first = try make_owned_legacy_image_turn(
        alloc,
        "first prose [Image #1] tail",
        "first answer",
        "/tmp/legacy-first.png",
    );
    var first_owned = true;
    errdefer if (first_owned) freeHistoryTurn(alloc, first);
    const second = try make_owned_legacy_image_turn(
        alloc,
        "second prose [Image #1] tail",
        "second answer",
        "/tmp/legacy-second.png",
    );
    var second_owned = true;
    errdefer if (second_owned) freeHistoryTurn(alloc, second);
    var history = [_]HistoryTurn{
        first,
        second,
    };
    defer for (history) |turn| freeHistoryTurn(alloc, turn);
    first_owned = false;
    second_owned = false;

    try std.testing.expect(try repair_legacy_zero_image_ids(alloc, &history));

    try std.testing.expectEqual(@as(usize, 1), history[0].assistant.user.images[0].id);
    try std.testing.expectEqualStrings(
        "first prose [Image #1] tail",
        history[0].assistant.user.text,
    );
    try std.testing.expectEqual(@as(usize, 2), history[1].assistant.user.images[0].id);
    try std.testing.expectEqualStrings(
        "second prose [Image #2] tail",
        history[1].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "/tmp/legacy-first.png",
        history[0].assistant.user.images[0].path,
    );
    try std.testing.expectEqualStrings(
        "/tmp/legacy-second.png",
        history[1].assistant.user.images[0].path,
    );

    var first_badge: std.Io.Writer.Allocating = .init(alloc);
    defer first_badge.deinit();
    _ = try image_attachments.expandPlaceholdersWithBadges(
        alloc,
        &first_badge.writer,
        history[0].assistant.user.text,
        history[0].assistant.user.images,
        null,
    );
    try std.testing.expect(std.mem.find(u8, first_badge.written(), "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, first_badge.written(), "file://") == null);
    try std.testing.expect(std.mem.find(u8, first_badge.written(), "/tmp/legacy-first.png") == null);
    try std.testing.expect(std.mem.find(u8, first_badge.written(), "/tmp/legacy-second.png") == null);

    var second_badge: std.Io.Writer.Allocating = .init(alloc);
    defer second_badge.deinit();
    _ = try image_attachments.expandPlaceholdersWithBadges(
        alloc,
        &second_badge.writer,
        history[1].assistant.user.text,
        history[1].assistant.user.images,
        null,
    );
    try std.testing.expect(std.mem.find(u8, second_badge.written(), "[Image 2]") != null);
    try std.testing.expect(std.mem.find(u8, second_badge.written(), "file://") == null);
    try std.testing.expect(std.mem.find(u8, second_badge.written(), "/tmp/legacy-second.png") == null);
    try std.testing.expect(std.mem.find(u8, second_badge.written(), "/tmp/legacy-first.png") == null);

    const catalog = try collect_image_catalog(alloc, &history, &.{});
    defer freeImageAttachmentSlice(alloc, catalog);
    const authorized = try image_attachments.resolve_authorized_images(alloc, catalog, &.{2});
    defer alloc.free(authorized);
    try std.testing.expectEqual(@as(usize, 1), authorized.len);
    try std.testing.expectEqualStrings("/tmp/legacy-second.png", authorized[0].path);

    const bounds = try image_attachments.calculate_next_image_id(catalog);
    try std.testing.expectEqual(@as(?usize, 2), bounds.maximum_id);
    try std.testing.expectEqual(@as(usize, 3), bounds.next_id);
}

test "legacy image repair rewrites three repeated ordinals across persisted turn variants" {
    const alloc = std.testing.allocator;
    const assistant_text = try alloc.dupe(u8, "assistant [Image #1]");
    var assistant_text_owned = true;
    errdefer if (assistant_text_owned) alloc.free(assistant_text);
    const background_text = try alloc.dupe(u8, "background [Image #1]");
    var background_text_owned = true;
    errdefer if (background_text_owned) alloc.free(background_text);
    const interrupted_text = try alloc.dupe(u8, "interrupted [Image #1]");
    var interrupted_text_owned = true;
    errdefer if (interrupted_text_owned) alloc.free(interrupted_text);

    var assistant_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/assistant-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var background_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/background-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var interrupted_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/interrupted-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = assistant_text, .images = &assistant_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = background_text, .images = &background_images },
            .assistant = @constCast("historical command"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = interrupted_text, .images = &interrupted_images },
            .assistant = @constCast("partial"),
        } },
    };
    defer alloc.free(history[0].assistant.user.text);
    defer alloc.free(history[1].assistant.user.text);
    defer alloc.free(history[2].interrupted.user.text);
    assistant_text_owned = false;
    background_text_owned = false;
    interrupted_text_owned = false;

    try std.testing.expect(try repair_legacy_zero_image_ids(alloc, &history));

    try std.testing.expectEqual(@as(usize, 1), assistant_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), background_images[0].id);
    try std.testing.expectEqual(@as(usize, 3), interrupted_images[0].id);
    try std.testing.expectEqualStrings("assistant [Image #1]", history[0].assistant.user.text);
    try std.testing.expectEqualStrings(
        "background [Image #2]",
        history[1].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "interrupted [Image #3]",
        history[2].interrupted.user.text,
    );
}

test "legacy image repair leaves history unchanged when text reconstruction runs out of memory" {
    const alloc = testing_allocator.no_resize;
    var first_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/first.png"),
        .media_type = @constCast("image/png"),
    }};
    var second_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/second.png"),
        .media_type = @constCast("image/png"),
    }};
    var third_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/third.png"),
        .media_type = @constCast("image/png"),
    }};
    const first_text = try alloc.dupe(u8, "first [Image #1]");
    var first_text_owned = true;
    errdefer if (first_text_owned) alloc.free(first_text);
    const second_text = try alloc.dupe(u8, "second [Image #1]");
    var second_text_owned = true;
    errdefer if (second_text_owned) alloc.free(second_text);
    const third_text = try alloc.dupe(u8, "third [Image #1]");
    var third_text_owned = true;
    errdefer if (third_text_owned) alloc.free(third_text);
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = first_text, .images = &first_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = second_text, .images = &second_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = third_text, .images = &third_images },
            .assistant = @constCast("answer"),
        } },
    };
    defer alloc.free(history[0].assistant.user.text);
    defer alloc.free(history[1].assistant.user.text);
    defer alloc.free(history[2].assistant.user.text);
    first_text_owned = false;
    second_text_owned = false;
    third_text_owned = false;

    // Metadata and the first rebuilt turn succeed; the second rebuild fails.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 2 });
    try std.testing.expectError(
        error.OutOfMemory,
        repair_legacy_zero_image_ids(failing.allocator(), &history),
    );

    try std.testing.expectEqual(@as(usize, 0), first_images[0].id);
    try std.testing.expectEqual(@as(usize, 0), second_images[0].id);
    try std.testing.expectEqual(@as(usize, 0), third_images[0].id);
    try std.testing.expectEqualStrings("first [Image #1]", history[0].assistant.user.text);
    try std.testing.expectEqualStrings("second [Image #1]", history[1].assistant.user.text);
    try std.testing.expectEqualStrings("third [Image #1]", history[2].assistant.user.text);
}

test "legacy image repair preserves canonical placeholder identity by attachment order" {
    var first_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/five.png"),
        .media_type = @constCast("image/png"),
    }};
    var mixed_images = [_]ImageAttachment{
        .{
            .id = 0,
            .path = @constCast("/tmp/nine.png"),
            .media_type = @constCast("image/png"),
        },
        .{
            .id = 3,
            .path = @constCast("/tmp/three.png"),
            .media_type = @constCast("image/png"),
        },
    };
    var skipped_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/twelve.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("first [Image #5]"), .images = &first_images },
            .assistant = @constCast("first answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("mixed [Image #9] [Image #3]"), .images = &mixed_images },
            .assistant = @constCast("mixed answer"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("later [Image #12]"), .images = &skipped_images },
            .assistant = @constCast("partial"),
        } },
    };

    _ = try repair_legacy_zero_image_ids(std.testing.allocator, &history);

    try std.testing.expectEqual(@as(usize, 5), first_images[0].id);
    try std.testing.expectEqual(@as(usize, 9), mixed_images[0].id);
    try std.testing.expectEqual(@as(usize, 3), mixed_images[1].id);
    try std.testing.expectEqual(@as(usize, 12), skipped_images[0].id);
    try std.testing.expectEqualStrings("first [Image #5]", history[0].assistant.user.text);
    try std.testing.expectEqualStrings("/tmp/five.png", first_images[0].path);
}

test "legacy image repair reserves a later low placeholder before an earlier fallback" {
    var fallback_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/fallback.png"),
        .media_type = @constCast("image/png"),
    }};
    var reserved_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("missing placeholder"), .images = &fallback_images },
            .assistant = @constCast("fallback answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("reserved [Image #1]"), .images = &reserved_images },
            .assistant = @constCast("reserved answer"),
        } },
    };

    _ = try repair_legacy_zero_image_ids(std.testing.allocator, &history);

    try std.testing.expectEqual(@as(usize, 2), fallback_images[0].id);
    try std.testing.expectEqual(@as(usize, 1), reserved_images[0].id);
}

test "legacy image repair preserves a low reservation before a later fallback" {
    var reserved_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var fallback_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/fallback.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("reserved [Image #1]"), .images = &reserved_images },
            .assistant = @constCast("reserved answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("missing placeholder"), .images = &fallback_images },
            .assistant = @constCast("fallback answer"),
        } },
    };

    _ = try repair_legacy_zero_image_ids(std.testing.allocator, &history);

    try std.testing.expectEqual(@as(usize, 1), reserved_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), fallback_images[0].id);
}

test "legacy image repair reserves low ids before interleaved fallbacks across turns" {
    var missing_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/missing.png"),
        .media_type = @constCast("image/png"),
    }};
    var reserved_one_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var malformed_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/malformed.png"),
        .media_type = @constCast("image/png"),
    }};
    var reserved_two_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-two.png"),
        .media_type = @constCast("image/png"),
    }};
    var later_missing_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/later-missing.png"),
        .media_type = @constCast("image/png"),
    }};
    var reserved_four_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-four.png"),
        .media_type = @constCast("image/png"),
    }};
    var positive_images = [_]ImageAttachment{.{
        .id = 5,
        .path = @constCast("/tmp/positive-five.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("missing placeholder"), .images = &missing_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("reserved [Image #1]"), .images = &reserved_one_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("malformed [Image #oops]"), .images = &malformed_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("reserved [Image #2]"), .images = &reserved_two_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("later missing placeholder"), .images = &later_missing_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("reserved [Image #4]"), .images = &reserved_four_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("existing positive"), .images = &positive_images },
            .assistant = @constCast("answer"),
        } },
    };

    _ = try repair_legacy_zero_image_ids(std.testing.allocator, &history);

    try std.testing.expectEqual(@as(usize, 3), missing_images[0].id);
    try std.testing.expectEqual(@as(usize, 1), reserved_one_images[0].id);
    try std.testing.expectEqual(@as(usize, 6), malformed_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), reserved_two_images[0].id);
    try std.testing.expectEqual(@as(usize, 7), later_missing_images[0].id);
    try std.testing.expectEqual(@as(usize, 4), reserved_four_images[0].id);
    try std.testing.expectEqual(@as(usize, 5), positive_images[0].id);
}

test "legacy image repair gives existing positive ids priority over placeholder claims" {
    const alloc = std.testing.allocator;
    const conflicting_text = try alloc.dupe(u8, "conflicting [Image #1]");
    var positive_images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/positive-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var conflicting_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/conflicting-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("existing positive"), .images = &positive_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = conflicting_text, .images = &conflicting_images },
            .assistant = @constCast("answer"),
        } },
    };
    defer alloc.free(history[1].assistant.user.text);

    _ = try repair_legacy_zero_image_ids(alloc, &history);

    try std.testing.expectEqual(@as(usize, 1), positive_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), conflicting_images[0].id);
    try std.testing.expectEqualStrings("conflicting [Image #2]", history[1].assistant.user.text);
}

test "legacy image repair falls back for missing malformed zero duplicate and conflicting placeholders" {
    const alloc = std.testing.allocator;
    const conflicting_text = try alloc.dupe(u8, "conflict [Image #3]");
    var conflicting_text_owned = true;
    errdefer if (conflicting_text_owned) alloc.free(conflicting_text);
    const zero_text = try alloc.dupe(u8, "zero [Image #0]");
    var zero_text_owned = true;
    errdefer if (zero_text_owned) alloc.free(zero_text);
    const duplicate_text = try alloc.dupe(u8, "duplicate [Image #50] [Image #50]");
    var duplicate_text_owned = true;
    errdefer if (duplicate_text_owned) alloc.free(duplicate_text);
    var positive_images = [_]ImageAttachment{.{
        .id = 3,
        .path = @constCast("/tmp/positive.png"),
        .media_type = @constCast("image/png"),
    }};
    var conflicting_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/conflicting.png"),
        .media_type = @constCast("image/png"),
    }};
    var missing_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/missing.png"),
        .media_type = @constCast("image/png"),
    }};
    var malformed_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/malformed.png"),
        .media_type = @constCast("image/png"),
    }};
    var zero_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/zero.png"),
        .media_type = @constCast("image/png"),
    }};
    var duplicate_images = [_]ImageAttachment{
        .{
            .id = 0,
            .path = @constCast("/tmp/duplicate-a.png"),
            .media_type = @constCast("image/png"),
        },
        .{
            .id = 0,
            .path = @constCast("/tmp/duplicate-b.png"),
            .media_type = @constCast("image/png"),
        },
    };
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("owned [Image #3]"), .images = &positive_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = conflicting_text, .images = &conflicting_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("missing placeholder"), .images = &missing_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("malformed [Image #oops]"), .images = &malformed_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = zero_text, .images = &zero_images },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = duplicate_text, .images = &duplicate_images },
            .assistant = @constCast("answer"),
        } },
    };
    defer alloc.free(history[1].assistant.user.text);
    defer alloc.free(history[4].assistant.user.text);
    defer alloc.free(history[5].assistant.user.text);
    conflicting_text_owned = false;
    zero_text_owned = false;
    duplicate_text_owned = false;

    _ = try repair_legacy_zero_image_ids(alloc, &history);

    try std.testing.expectEqual(@as(usize, 3), positive_images[0].id);
    try std.testing.expectEqual(@as(usize, 1), conflicting_images[0].id);
    try std.testing.expectEqual(@as(usize, 2), missing_images[0].id);
    try std.testing.expectEqual(@as(usize, 4), malformed_images[0].id);
    try std.testing.expectEqual(@as(usize, 5), zero_images[0].id);
    try std.testing.expectEqual(@as(usize, 6), duplicate_images[0].id);
    try std.testing.expectEqual(@as(usize, 7), duplicate_images[1].id);
    try std.testing.expectEqualStrings("owned [Image #3]", history[0].assistant.user.text);
    try std.testing.expectEqualStrings("conflict [Image #1]", history[1].assistant.user.text);
    try std.testing.expectEqualStrings("missing placeholder", history[2].assistant.user.text);
    try std.testing.expectEqualStrings("malformed [Image #oops]", history[3].assistant.user.text);
    try std.testing.expectEqualStrings("zero [Image #5]", history[4].assistant.user.text);
    try std.testing.expectEqualStrings(
        "duplicate [Image #6] [Image #7]",
        history[5].assistant.user.text,
    );
}

test "legacy image repair binds transcript and Vision authorization to reserved paths" {
    const alloc = std.testing.allocator;
    var fallback_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/fallback.png"),
        .media_type = @constCast("image/png"),
    }};
    var reserved_images = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/reserved-one.png"),
        .media_type = @constCast("image/png"),
    }};
    var history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("missing placeholder"), .images = &fallback_images },
            .assistant = @constCast("fallback answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect [Image #1]"), .images = &reserved_images },
            .assistant = @constCast("reserved answer"),
        } },
    };

    _ = try repair_legacy_zero_image_ids(std.testing.allocator, &history);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    const expanded = try image_attachments.expandPlaceholdersWithBadges(
        alloc,
        &out.writer,
        history[1].assistant.user.text,
        history[1].assistant.user.images,
        null,
    );
    const catalog = try collect_image_catalog(alloc, &history, &.{});
    defer freeImageAttachmentSlice(alloc, catalog);
    const authorized = try image_attachments.resolve_authorized_images(alloc, catalog, &.{ 1, 2 });
    defer alloc.free(authorized);

    try std.testing.expect(expanded.expanded_any);
    try std.testing.expect(std.mem.find(u8, out.written(), "[Image 1]") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "file://") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "/tmp/reserved-one.png") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "/tmp/fallback.png") == null);
    try std.testing.expect(std.mem.find(u8, out.written(), "[Image #1]") == null);
    try std.testing.expectEqualStrings("/tmp/reserved-one.png", authorized[0].path);
    try std.testing.expectEqualStrings("/tmp/fallback.png", authorized[1].path);
}

fn history_contains_image_id(history: []const HistoryTurn, id: usize) bool {
    for (history) |turn| {
        for (images_for_history_turn(turn)) |attachment| {
            if (attachment.id == id) return true;
        }
    }
    return false;
}

fn image_id_less_than(_: void, lhs: ImageAttachment, rhs: ImageAttachment) bool {
    return lhs.id < rhs.id;
}

const PersistedToolArgumentsSource = enum {
    schema_v3,
    legacy,
};

pub fn repairPersistedToolArguments(
    alloc: Allocator,
    calls: []ToolCall,
    results: []PersistedToolResult,
    source: PersistedToolArgumentsSource,
) !void {
    for (calls) |call| {
        if (call.argument_integrity != .valid) {
            _ = try persistedResultForMalformedCall(calls, results, call);
        }
    }

    for (calls) |*call| {
        if (call.argument_integrity == .valid) continue;
        const result = try persistedResultForMalformedCall(calls, results, call.*);
        const integrity = call.argument_integrity;
        if (integrity == .non_object_json) {
            // Repair replay input without changing what the stored result says happened.
            if (call.provenance == .provider_executed or call.provider_result != null or result.provider_native) {
                call.provenance = .provider_executed;
                call.provenance_known = true;
                call.argument_integrity = .valid;
                continue;
            }
            const safe_arguments = try alloc.dupe(u8, "{}");
            alloc.free(call.arguments_json);
            call.arguments_json = safe_arguments;
            call.argument_integrity = .valid;
            tracePersistedToolArgumentsRepair(call.*, source, true, integrity);
            continue;
        }
        const failure_output = try tool_result_errors.malformedToolArgumentsJson(alloc, call.name, null);

        alloc.free(result.output);
        if (result.output_handle) |handle| alloc.free(handle);
        if (result.preview) |preview| alloc.free(preview);
        result.status = .failure;
        result.output = failure_output;
        result.output_handle = null;
        result.preview = null;
        result.output_bytes = failure_output.len;
        result.stored_output_bytes = failure_output.len;
        result.truncated = false;
        result.provider_native = false;
        call.argument_integrity = .valid;
        tracePersistedToolArgumentsRepair(call.*, source, true, integrity);
    }
}

pub fn repairPersistedInterruptedToolArguments(
    alloc: Allocator,
    call: *ToolCall,
    source: PersistedToolArgumentsSource,
) Allocator.Error!void {
    if (call.argument_integrity == .valid) return;
    const integrity = call.argument_integrity;
    if (integrity == .non_object_json) {
        if (call.provenance == .provider_executed or call.provider_result != null) {
            call.provenance = .provider_executed;
            call.provenance_known = true;
            call.argument_integrity = .valid;
            return;
        }
        const safe_arguments = try alloc.dupe(u8, "{}");
        alloc.free(call.arguments_json);
        call.arguments_json = safe_arguments;
    }
    call.argument_integrity = .valid;
    tracePersistedToolArgumentsRepair(call.*, source, false, integrity);
}

fn persistedResultForMalformedCall(
    calls: []ToolCall,
    results: []PersistedToolResult,
    call: ToolCall,
) !*PersistedToolResult {
    var matching_calls: usize = 0;
    for (calls) |candidate| {
        if (std.mem.eql(u8, candidate.id, call.id)) matching_calls += 1;
    }
    if (matching_calls != 1) return error.InvalidSessionFormat;

    var matched_result: ?*PersistedToolResult = null;
    for (results) |*result| {
        if (!std.mem.eql(u8, result.tool_call_id, call.id)) continue;
        if (matched_result != null) return error.InvalidSessionFormat;
        matched_result = result;
    }

    const result = matched_result orelse return error.InvalidSessionFormat;
    if (!std.mem.eql(u8, result.tool_name, call.name)) return error.InvalidSessionFormat;
    return result;
}

fn tracePersistedToolArgumentsRepair(
    call: ToolCall,
    source: PersistedToolArgumentsSource,
    paired_result: bool,
    integrity: core_types.ToolArgumentIntegrity,
) void {
    debug_trace.eventf(
        "session",
        "persisted_tool_arguments_repaired",
        .{},
        "source={s} call_id={s} tool={s} failure={s} paired_result={s}",
        .{ @tagName(source), call.id, call.name, @tagName(integrity), if (paired_result) "true" else "false" },
    );
}

pub const WebFetchArtifactState = union(enum) {
    none,
    store: web_fetch_artifacts.Store,
    unavailable: anyerror,
};

const shell_id_key_raw = "\"session_id\":\"shell-";
const shell_id_key_escaped = "\\\"session_id\\\":\\\"shell-";

/// Collect every shell execution id referenced by restored history turns into
/// `out` (deduplicated; slices borrow from the turns, so history must outlive
/// the list). Matches both raw and JSON-escaped tool result envelopes.
fn collectReferencedShellIds(
    alloc: Allocator,
    history: []const HistoryTurn,
    out: *std.ArrayList([]const u8),
) !void {
    for (history) |turn| {
        switch (turn) {
            .assistant => |entry| {
                if (entry.provider_replay) |replay|
                    try collectShellIdsFromText(alloc, replay.parts_json, out);
                try collectShellIdsFromExecution(alloc, entry.execution, out);
            },
            .interrupted => |entry| {
                if (entry.tool_call) |call| {
                    try collectShellIdsFromText(alloc, call.arguments_json, out);
                    if (call.provider_result) |result|
                        try collectShellIdsFromText(alloc, result, out);
                }
                try collectShellIdsFromExecution(alloc, entry.execution, out);
            },
            .compacted_summary => {},
        }
    }
}

fn collectShellIdsFromExecution(
    alloc: Allocator,
    execution: core_types.ExecutionMemory,
    out: *std.ArrayList([]const u8),
) !void {
    for (execution.tool_steps) |step| {
        for (step.tool_calls) |call| {
            try collectShellIdsFromText(alloc, call.arguments_json, out);
            if (call.provider_result) |result|
                try collectShellIdsFromText(alloc, result, out);
        }
        for (step.tool_results) |result| {
            try collectShellIdsFromText(alloc, result.output, out);
            if (result.preview) |preview|
                try collectShellIdsFromText(alloc, preview, out);
        }
        if (step.provider_replay) |replay|
            try collectShellIdsFromText(alloc, replay.parts_json, out);
    }
}

/// True when restored history references shell execution handles that `exec`
/// does not own. Registry membership, not the resume event, decides staleness:
/// in-process resumes share the registry with executions started by this
/// process, so those handles stay valid and stay quiet.
/// What the first turn after such a resume tells the model, as a context
/// note at the start of that turn (D93): the instructions stay as they were
/// cached.
pub const stale_shell_handles_note =
    "Runtime context: fx restarted since this session was last active, so earlier shell session_id handles no longer exist; stopping or interacting with them fails with ExecutionNotFound. Their processes are normally terminated when fx exits but can survive an unclean exit, so check for a survivor before starting a duplicate. Otherwise start fresh shell sessions instead of reusing earlier handles.";

pub fn detectStaleShellHandles(
    alloc: Allocator,
    history: []const HistoryTurn,
    exec: *managed_execution.Runtime,
) !bool {
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, history, &ids);
    for (ids.items) |id| {
        if (exec.stateFor(id) == null) return true;
    }
    return false;
}

fn collectShellIdsFromText(alloc: Allocator, text: []const u8, out: *std.ArrayList([]const u8)) !void {
    try collectShellIdsWithKey(alloc, text, shell_id_key_raw, out);
    try collectShellIdsWithKey(alloc, text, shell_id_key_escaped, out);
}

fn collectShellIdsWithKey(alloc: Allocator, text: []const u8, key: []const u8, out: *std.ArrayList([]const u8)) !void {
    var from: usize = 0;
    while (std.mem.find(u8, text[from..], key)) |rel| {
        const at = from + rel;
        from = at + key.len;
        const id_start = at + key.len - "shell-".len;
        var id_end = id_start + "shell-".len;
        // Counter ids are digits; interactive terminal ids are base64url. Both
        // share the charset checked by validHistoricalSessionId.
        while (id_end < text.len) : (id_end += 1) {
            const byte = text[id_end];
            if (!std.ascii.isAlphanumeric(byte) and byte != '-' and byte != '_') break;
        }
        if (id_end == id_start + "shell-".len) continue;
        const id = text[id_start..id_end];
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing, id)) break;
        } else try out.append(alloc, id);
    }
}

pub const SessionRuntime = struct {
    agent: kernel_agent.Agent = .{},
    /// The conversation's cache warmer, created on first use. Every history
    /// rewrite disarms it, since the next request no longer starts with the
    /// armed one. Guarded by `cache_warmer_mutex` (lock order:
    /// `cache_warmer_mutex -> Warmer.mutex`; always released before `destroy`
    /// or `leave`).
    cache_warmer_mutex: std.Io.Mutex = .init,
    warming_epoch: std.atomic.Value(u64) = .init(0),
    cache_warmer: ?*cache_warmer.Warmer = null,
    context_notice_hashes: std.AutoHashMapUnmanaged(u64, void) = .empty,
    context_notice_lock: std.Io.Mutex = .init,
    web_fetch_artifacts: WebFetchArtifactState = .none,
    language_lock: std.Io.Mutex = .init,
    conversation_language: ConversationLanguage = ConversationLanguage.default(),
    permission_state_lock: std.Io.Mutex = .init,
    permission_state: session_permission_state.State = .{},
    /// Count limit for owned model-context snapshots; canonical history is not truncated.
    max_history_turns: usize,
    /// In-memory boundary for handle-free history loaded without writer
    /// provenance. It is never persisted; accepted checkpoints move the model
    /// window beyond it.
    unversioned_history_len: usize = 0,
    /// True when restored history references shell execution handles that this
    /// process does not own. Resume seams set it once after restore, before the
    /// first agent turn of the resumed session, so no lock is required. The
    /// next prompt takes it with `takeStaleShellHandles`.
    has_stale_shell_handles: bool = false,

    pub fn init(max_history_turns: usize) SessionRuntime {
        return .{ .max_history_turns = max_history_turns };
    }

    /// `init` in place, for a runtime too large to build on the stack.
    pub fn initInto(self: *SessionRuntime, max_history_turns: usize) void {
        const session_runtime_info = @typeInfo(SessionRuntime).@"struct";
        inline for (session_runtime_info.field_names, session_runtime_info.field_types, session_runtime_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "max_history_turns")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.max_history_turns = max_history_turns;
    }

    pub fn deinit(self: *SessionRuntime, alloc: Allocator) void {
        self.closeCacheWarmer();
        self.clearWebFetchArtifacts();
        self.permission_state.deinit(alloc);
        self.agent.deinit(alloc);
        self.context_notice_hashes.deinit(alloc);
    }

    /// Whether the prompt being queued should tell the model that earlier shell
    /// handles are gone. True once per resume: the turn that carries the note
    /// keeps it in the conversation, so later turns need no copy.
    pub fn takeStaleShellHandles(self: *SessionRuntime) bool {
        defer self.has_stale_shell_handles = false;
        return self.has_stale_shell_handles;
    }

    /// Gives the stale shell handles note back when the prompt that took it
    /// is dropped before its turn runs: removed from the queue, or refused
    /// at admission. The next prompt carries it instead.
    pub fn returnStaleShellHandles(self: *SessionRuntime, turn_id: u64) void {
        self.has_stale_shell_handles = true;
        debug_trace.logf("session", "stale shell handles note returned from dropped prompt turn_id={d}", .{turn_id});
    }

    /// The conversation's cache warmer, created on first use. Null on
    /// WebAssembly, which has no threads, or when it cannot be created.
    pub fn cacheWarmer(self: *SessionRuntime) ?*cache_warmer.Warmer {
        if (comptime host_target.is_wasm) return null;
        const io = io_mod.getIo();
        self.cache_warmer_mutex.lockUncancelable(io);
        defer self.cache_warmer_mutex.unlock(io);
        if (self.cache_warmer == null) {
            self.cache_warmer = cache_warmer.Warmer.createWithEpoch(self.warming_epoch.load(.monotonic)) catch |err| {
                debug_trace.logf("cache_warming", "event=unavailable err={s}", .{@errorName(err)});
                return null;
            };
        }
        return self.cache_warmer;
    }

    /// Current cache-warming epoch for this session. Stamped once when a turn
    /// is queued so completions from before an invalidation cannot arm.
    pub fn warmingEpoch(self: *const SessionRuntime) u64 {
        if (comptime host_target.is_wasm) return 0;
        return self.warming_epoch.load(.acquire);
    }

    /// Advances `warming_epoch` and disarms (or cancels when `cancel_in_flight`
    /// is true) the session's warmer in place without freeing it while a worker
    /// may still hold a borrowed pointer (`RULES.md` A4, RULES H3).
    pub fn invalidateCacheWarming(self: *SessionRuntime, why: []const u8, cancel_in_flight: bool) void {
        if (comptime host_target.is_wasm) return;
        const io = io_mod.getIo();
        self.cache_warmer_mutex.lockUncancelable(io);
        defer self.cache_warmer_mutex.unlock(io);
        const next_epoch = self.warming_epoch.load(.monotonic) +% 1;
        self.warming_epoch.store(next_epoch, .release);
        if (self.cache_warmer) |warmer| warmer.invalidate(why, cancel_in_flight);
    }

    /// Stops the warmer and its pings. The warmer is created again if the
    /// conversation is used after this. Call only after the agent's worker
    /// has been joined (or on an idle ACP session).
    pub fn closeCacheWarmer(self: *SessionRuntime) void {
        if (comptime host_target.is_wasm) return;
        const io = io_mod.getIo();
        self.cache_warmer_mutex.lockUncancelable(io);
        const warmer = self.cache_warmer;
        self.cache_warmer = null;
        self.cache_warmer_mutex.unlock(io);
        if (warmer) |owned| owned.destroy();
    }

    /// `closeCacheWarmer` for an agent's close on the input loop: warming
    /// stops at once, and its task is never waited for there
    /// (`cache_warmer.Warmer.leave`).
    pub fn leaveCacheWarmer(self: *SessionRuntime) void {
        if (comptime host_target.is_wasm) return;
        const io = io_mod.getIo();
        self.cache_warmer_mutex.lockUncancelable(io);
        const warmer = self.cache_warmer;
        self.cache_warmer = null;
        self.cache_warmer_mutex.unlock(io);
        if (warmer) |owned| owned.leave();
    }

    fn disarmCacheWarming(self: *SessionRuntime, why: []const u8) void {
        if (comptime host_target.is_wasm) return;
        const io = io_mod.getIo();
        self.cache_warmer_mutex.lockUncancelable(io);
        defer self.cache_warmer_mutex.unlock(io);
        if (self.cache_warmer) |warmer| warmer.disarm(why);
    }

    pub fn reset(self: *SessionRuntime, alloc: Allocator) void {
        self.clearWebFetchArtifacts();
        self.clearPermissionState(alloc);
        self.clearHistory(alloc);
        self.clearContextNotices();
        self.setConversationLanguage(ConversationLanguage.default());
        self.has_stale_shell_handles = false;
    }

    pub fn restore(self: *SessionRuntime, alloc: Allocator, language: ConversationLanguage, history: []const HistoryTurn) !void {
        self.clearWebFetchArtifacts();
        self.clearPermissionState(alloc);
        self.clearHistory(alloc);
        self.clearContextNotices();
        self.setConversationLanguage(language);
        self.has_stale_shell_handles = false;

        for (history) |turn| {
            try self.appendHistoryEntry(alloc, turn);
        }
        self.unversioned_history_len = if (self.agent.history.items.len > 0 and
            isCurrentCompactionCheckpoint(self.agent.history.items[0]))
            0
        else
            self.agent.history.items.len;
        try self.claimSavedServedModelNotices(alloc, history);
    }

    /// Marks the served-model notices that the restored turns' model calls
    /// already showed, so a resumed session does not show them again in any
    /// host (`config/served_model.zig`).
    fn claimSavedServedModelNotices(self: *SessionRuntime, alloc: Allocator, history: []const HistoryTurn) !void {
        for (history) |turn| switch (turn) {
            .assistant => |entry| try self.claimServedModelNotices(alloc, entry.execution, entry.saved_execution),
            .interrupted => |entry| try self.claimServedModelNotices(alloc, entry.execution, entry.saved_execution),
            .compacted_summary => {},
        };
    }

    fn claimServedModelNotices(self: *SessionRuntime, alloc: Allocator, execution: core_types.ExecutionMemory, saved: ?core_types.ExecutionMemory) !void {
        for (execution.model_calls) |call| try self.claimServedModelNotice(alloc, call);
        if (saved) |whole| for (whole.model_calls) |call| try self.claimServedModelNotice(alloc, call);
    }

    fn claimServedModelNotice(self: *SessionRuntime, alloc: Allocator, call: core_types.ModelCallRecord) !void {
        const served = call.served_model orelse return;
        const text = try served_model.notice(alloc, call.model, served);
        defer alloc.free(text);
        _ = try self.claimContextNotice(alloc, text);
    }

    pub fn restoreWithPermissionState(
        self: *SessionRuntime,
        alloc: Allocator,
        language: ConversationLanguage,
        history: []const HistoryTurn,
        permission_state: session_permission_state.State,
    ) !void {
        var permission_copy = try session_permission_state.dupe(
            alloc,
            permission_state,
        );
        errdefer permission_copy.deinit(alloc);
        try self.restore(alloc, language, history);
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
        self.permission_state = permission_copy;
    }

    pub fn snapshotPermissionState(
        self: *SessionRuntime,
        alloc: Allocator,
    ) !session_permission_state.State {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        return session_permission_state.dupe(alloc, self.permission_state);
    }

    pub fn applyPermissionEvent(
        self: *SessionRuntime,
        alloc: Allocator,
        event: session_permission_state.ConfirmedRuleEvent,
    ) !session_permission_state.ApplyStatus {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        const result = try session_permission_state.apply(
            alloc,
            self.permission_state,
            event,
        );
        return switch (result) {
            .applied => |next| blk: {
                self.permission_state.deinit(alloc);
                self.permission_state = next;
                break :blk .applied;
            },
            .stale => .stale,
            .full => .full,
            .invalid => .invalid,
        };
    }

    pub fn replacePermissionStateOwned(
        self: *SessionRuntime,
        alloc: Allocator,
        state: *session_permission_state.State,
    ) void {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
        self.permission_state = state.*;
        state.* = .{};
    }

    fn clearPermissionState(self: *SessionRuntime, alloc: Allocator) void {
        self.permission_state_lock.lockUncancelable(io_mod.getIo());
        defer self.permission_state_lock.unlock(io_mod.getIo());
        self.permission_state.deinit(alloc);
    }

    /// Keeps a v2 session's web-fetch downloads as its blobs (D44, D49), or
    /// records why they can't be kept.
    pub fn configureWebFetchArtifactBlobs(
        self: *SessionRuntime,
        alloc: Allocator,
        capability: *const session_child_store.SessionChildCapability,
        session_id: []const u8,
    ) void {
        self.clearWebFetchArtifacts();
        const store = web_fetch_artifacts.Store.initBlobs(alloc, capability, session_id) catch |err| {
            self.web_fetch_artifacts = .{ .unavailable = err };
            return;
        };
        self.web_fetch_artifacts = .{ .store = store };
    }

    pub fn clearWebFetchArtifacts(self: *SessionRuntime) void {
        switch (self.web_fetch_artifacts) {
            .store => |*store| store.deinit(),
            .none, .unavailable => {},
        }
        self.web_fetch_artifacts = .none;
    }

    /// Returns true once for each distinct source-limit notice in this live
    /// session. Size and limit are part of the rendered notice, so either
    /// changing makes the updated condition visible again.
    pub fn claimContextNotice(self: *SessionRuntime, alloc: Allocator, notice: []const u8) !bool {
        self.context_notice_lock.lockUncancelable(io_mod.getIo());
        defer self.context_notice_lock.unlock(io_mod.getIo());
        const result = try self.context_notice_hashes.getOrPut(
            alloc,
            std.hash.Wyhash.hash(0, notice),
        );
        return !result.found_existing;
    }

    pub fn clearContextNotices(self: *SessionRuntime) void {
        self.context_notice_lock.lockUncancelable(io_mod.getIo());
        defer self.context_notice_lock.unlock(io_mod.getIo());
        self.context_notice_hashes.clearRetainingCapacity();
    }

    pub fn webFetchArtifactStore(self: *SessionRuntime) ?*web_fetch_artifacts.Store {
        return switch (self.web_fetch_artifacts) {
            .store => |*store| store,
            .none, .unavailable => null,
        };
    }

    pub fn webFetchArtifactError(self: *SessionRuntime) ?anyerror {
        return switch (self.web_fetch_artifacts) {
            .unavailable => |err| err,
            .none, .store => null,
        };
    }

    /// The newest turn, taken out of the history (`takeNewestTurn`), and
    /// whether it was loaded without writer provenance.
    pub const TakenTurn = struct {
        turn: HistoryTurn,
        unversioned: bool,
    };

    pub fn clearHistory(self: *SessionRuntime, alloc: Allocator) void {
        self.disarmCacheWarming("history_cleared");
        self.agent.clearHistory(alloc);
        self.unversioned_history_len = 0;
    }

    /// Takes the newest turn out of the history, for a turn that continues
    /// it in its place. The caller owns the turn: it frees it with
    /// `freeHistoryTurn`, or gives it back with `returnNewestTurn`. Null when
    /// the history is empty.
    pub fn takeNewestTurn(self: *SessionRuntime) ?TakenTurn {
        const turn = self.agent.history.pop() orelse return null;
        const len = self.agent.history.items.len;
        const unversioned = self.unversioned_history_len > len;
        // The turn that takes its place is this process's own.
        self.unversioned_history_len = @min(self.unversioned_history_len, len);
        self.disarmCacheWarming("history_turn_taken");
        return .{ .turn = turn, .unversioned = unversioned };
    }

    /// Puts back the turn `takeNewestTurn` took, when what was to continue
    /// it could not start. Only right after the take: nothing may have been
    /// appended since, so the history still has room for it.
    pub fn returnNewestTurn(self: *SessionRuntime, taken: TakenTurn) void {
        self.agent.history.appendAssumeCapacity(taken.turn);
        if (taken.unversioned) self.unversioned_history_len = self.agent.history.items.len;
    }

    /// Puts back a turn `takeNewestTurn` took, once turns may have been added
    /// or the history replaced since, as a compaction replaces it: the
    /// history may need to grow. On failure the caller still owns the turn.
    pub fn restoreTakenTurn(self: *SessionRuntime, alloc: Allocator, taken: TakenTurn) Allocator.Error!void {
        try self.agent.history.append(alloc, taken.turn);
        if (taken.unversioned) self.unversioned_history_len = self.agent.history.items.len;
    }

    pub fn historyLen(self: *const SessionRuntime) usize {
        return self.agent.history.items.len;
    }

    pub fn unversionedHistoryEnd(self: *const SessionRuntime) usize {
        return @min(self.unversioned_history_len, self.agent.history.items.len);
    }

    pub fn hasContextToCompact(self: *const SessionRuntime) bool {
        for (self.agent.history.items) |turn| {
            if (turn != .compacted_summary) return true;
        }
        return false;
    }

    pub fn compactionCount(self: *const SessionRuntime) usize {
        if (self.agent.history.items.len == 0) return 0;
        return switch (self.agent.history.items[0]) {
            .compacted_summary => |entry| entry.compaction_count,
            else => 0,
        };
    }

    pub fn snapshotHistory(self: *const SessionRuntime, alloc: Allocator) ![]HistoryTurn {
        return self.agent.snapshotHistory(alloc);
    }

    pub fn snapshotImageCatalog(
        self: *const SessionRuntime,
        alloc: Allocator,
        current_images: []const ImageAttachment,
    ) ![]ImageAttachment {
        return collect_image_catalog(alloc, self.agent.history.items, current_images);
    }

    pub fn snapshotContextHistory(self: *const SessionRuntime, alloc: Allocator) ![]HistoryTurn {
        return snapshotOwnedContextHistory(
            alloc,
            self.agent.history.items,
            0,
            self.max_history_turns,
        );
    }

    pub fn appendHistoryEntry(self: *SessionRuntime, alloc: Allocator, turn: HistoryTurn) !void {
        const prepared = try self.prepareHistoryEntry(alloc, turn);
        self.commitPreparedHistoryEntry(alloc, prepared);
    }

    pub fn prepareHistoryEntry(
        self: *SessionRuntime,
        alloc: Allocator,
        turn: HistoryTurn,
    ) !HistoryTurn {
        try self.agent.history.ensureUnusedCapacity(alloc, 1);
        return dupeHistoryTurn(alloc, turn);
    }

    pub fn commitPreparedHistoryEntry(
        self: *SessionRuntime,
        alloc: Allocator,
        prepared: HistoryTurn,
    ) void {
        var turn = prepared;
        self.agent.notePeerSeenForTurn(turn);
        core_types.dropSavedExecution(alloc, &turn);
        if (isCurrentCompactionCheckpoint(turn)) {
            self.disarmCacheWarming("history_compacted");
            // The conversation goes on after compacting: it keeps its toolbox
            // menu (`tests/tla/toolbox/Toolbox.tla` MenuFixed).
            self.agent.dropHistory(alloc);
            self.unversioned_history_len = 0;
        }
        self.agent.history.appendAssumeCapacity(turn);
        self.agent.fresh = false;
        if (turn == .compacted_summary and isCurrentCompactionCheckpoint(turn)) {
            self.unversioned_history_len = 0;
        }
    }

    /// Takes ownership of a fully prepared replacement only after durable commit.
    pub fn commitCompactedHistory(self: *SessionRuntime, alloc: Allocator, history: []HistoryTurn) void {
        const uncertain = self.unversioned_history_len != 0;
        self.disarmCacheWarming("history_compacted");
        self.agent.dropHistory(alloc);
        self.agent.history.deinit(alloc);
        self.agent.history = std.ArrayList(HistoryTurn).fromOwnedSlice(history);
        self.agent.notePeerSeenInHistory(self.agent.history.items);
        self.agent.fresh = false;
        self.unversioned_history_len = if (uncertain) history.len else 0;
    }

    pub fn appendAssistantHistoryTurn(self: *SessionRuntime, alloc: Allocator, user: []const u8, assistant: []const u8) !void {
        const turn = try makeAssistantTurn(alloc, user, assistant);
        var owns_turn = true;
        errdefer if (owns_turn) freeHistoryTurn(alloc, turn);

        try self.agent.history.append(alloc, turn);
        self.agent.notePeerSeenForTurn(turn);
        owns_turn = false;
    }

    pub fn appendHistoryMessages(
        alloc: Allocator,
        messages: *std.ArrayList(message.Message),
        history: []const HistoryTurn,
    ) !void {
        try appendHistoryMessagesImpl(alloc, messages, history);
    }

    pub fn appendHistoryChatMessages(
        alloc: Allocator,
        messages: *std.ArrayList(core_types.ChatMessage),
        history: []const HistoryTurn,
    ) !void {
        try appendHistoryChatMessagesImpl(alloc, messages, history, .closed);
    }

    pub fn setConversationLanguageFromUserMessage(self: *SessionRuntime, text: []const u8) void {
        const fallback = self.languageSnapshot();
        self.setConversationLanguage(inferConversationLanguage(text, fallback));
    }

    pub fn languageSnapshot(self: *const SessionRuntime) ConversationLanguage {
        const mutable: *SessionRuntime = @constCast(self);
        mutable.language_lock.lockUncancelable(io_mod.getIo());
        defer mutable.language_lock.unlock(io_mod.getIo());
        return mutable.conversation_language;
    }

    /// Returns up to `buffer.len` nonempty replies, newest first. The slice uses
    /// buffer; its text borrows from history until that history changes.
    pub fn copyReplies(self: *const SessionRuntime, buffer: [][]const u8) []const []const u8 {
        var count: usize = 0;
        var i = self.agent.history.items.len;
        while (i > 0 and count < buffer.len) {
            i -= 1;
            switch (self.agent.history.items[i]) {
                .assistant => |entry| if (entry.assistant.len > 0) {
                    buffer[count] = entry.assistant;
                    count += 1;
                },
                else => {},
            }
        }
        return buffer[0..count];
    }

    pub fn lastSummary(self: *const SessionRuntime) ?[]const u8 {
        var index = self.agent.history.items.len;
        while (index > 0) {
            index -= 1;
            if (self.agent.history.items[index] == .compacted_summary) {
                return self.agent.history.items[index].compacted_summary.summary;
            }
        }
        return null;
    }
    fn setConversationLanguage(self: *SessionRuntime, language: ConversationLanguage) void {
        self.language_lock.lockUncancelable(io_mod.getIo());
        defer self.language_lock.unlock(io_mod.getIo());
        self.conversation_language = language;
    }
};

test "session initInto preserves runtime defaults" {
    var actual: SessionRuntime = undefined;
    @memset(std.mem.asBytes(&actual), 0xa5);
    actual.initInto(17);
    try std.testing.expectEqualDeep(SessionRuntime.init(17), actual);
}

fn appendHistoryCopies(
    alloc: Allocator,
    destination: *std.ArrayList(HistoryTurn),
    history: []const HistoryTurn,
) !void {
    try destination.ensureUnusedCapacity(alloc, history.len);
    for (history) |turn| {
        const copy = try dupeHistoryTurn(alloc, turn);
        destination.appendAssumeCapacity(copy);
    }
}

/// Builds an independently owned prompt-history snapshot from canonical history.
pub fn snapshotOwnedContextHistory(
    alloc: Allocator,
    canonical_history: []const HistoryTurn,
    _: usize,
    _: usize,
) ![]HistoryTurn {
    var copy: std.ArrayList(HistoryTurn) = .empty;
    errdefer {
        for (copy.items) |turn| freeHistoryTurn(alloc, turn);
        copy.deinit(alloc);
    }
    try appendHistoryCopies(alloc, &copy, canonical_history);
    return copy.toOwnedSlice(alloc);
}

pub fn prepareCompactedHistory(
    alloc: Allocator,
    history: []const HistoryTurn,
    summary: CompactedSummaryHistoryTurn,
    cut: core_types.ContextHistoryCut,
) ![]HistoryTurn {
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const kept = try history_range.contextHistoryRange(arena_state.allocator(), history, cut, null);
    // The same turns the compaction kept, and without their reasoning when
    // it says so, as every later request sends them.
    const retained = if (summary.kept_without_reasoning) try compactor.withoutReasoning(arena_state.allocator(), kept) else kept;
    var next: std.ArrayList(HistoryTurn) = .empty;
    errdefer {
        for (next.items) |turn| freeHistoryTurn(alloc, turn);
        next.deinit(alloc);
    }
    try next.ensureTotalCapacity(alloc, retained.len + 1);
    next.appendAssumeCapacity(try dupeHistoryTurn(alloc, .{ .compacted_summary = summary }));
    for (retained) |turn| next.appendAssumeCapacity(try dupeHistoryTurn(alloc, turn));
    return next.toOwnedSlice(alloc);
}

test "the session's history after fx's own summary drops the kept turns' reasoning only when the summary says so" {
    const alloc = std.testing.allocator;
    const replay = core_types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "anthropic/claude-sonnet-5" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"signed\"}]" };
    var steps = [_]core_types.ToolExecutionStep{.{ .assistant = @constCast("reading"), .provider_replay = replay }};
    const source = [_]HistoryTurn{
        .{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older reply"), .provider_replay = replay } },
        .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent reply"), .provider_replay = replay, .execution = .{ .tool_steps = &steps } } },
    };
    for ([_]bool{ true, false }) |drop| {
        const prepared = try prepareCompactedHistory(alloc, &source, .{
            .summary = @constCast("summary"),
            .removed_turn_count = 1,
            .compaction_count = 1,
            .kept_turns = 1,
            .kept_without_reasoning = drop,
        }, .{ .turns = 1 });
        defer freeHistoryTurnSlice(alloc, prepared);
        try std.testing.expectEqual(@as(usize, 2), prepared.len);
        const kept = prepared[1].assistant;
        try std.testing.expectEqualStrings("recent reply", kept.assistant);
        try std.testing.expectEqualStrings("reading", kept.execution.tool_steps[0].assistant.?);
        try std.testing.expectEqual(drop, kept.provider_replay == null);
        try std.testing.expectEqual(drop, kept.execution.tool_steps[0].provider_replay == null);
    }
    // The history it was built from keeps its reasoning.
    try std.testing.expect(source[1].assistant.provider_replay != null);
    // A copy of the summary keeps saying so, as the worker's copy of a
    // compaction it hands the main thread does.
    const copy = try core_types.dupeHistoryTurn(alloc, .{ .compacted_summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 1, .kept_without_reasoning = true } });
    defer freeHistoryTurn(alloc, copy);
    try std.testing.expect(copy.compacted_summary.kept_without_reasoning);
}

test "retained context history replacement is allocation-failure atomic" {
    const Fixture = struct {
        fn run(alloc: Allocator) !void {
            const replay = core_types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"retained\"}]" };
            const source = [_]HistoryTurn{
                .{ .assistant = .{ .user = .{ .text = @constCast("older request") }, .assistant = @constCast("older reply") } },
                .{ .assistant = .{ .user = .{ .text = @constCast("recent request") }, .assistant = @constCast("recent reply"), .provider_replay = replay } },
            };
            const prepared = try prepareCompactedHistory(alloc, &source, .{
                .summary = @constCast("<context_handoff>older facts</context_handoff>"),
                .removed_turn_count = 1,
                .compaction_count = 1,
            }, .{ .turns = 1 });
            defer freeHistoryTurnSlice(alloc, prepared);
            try std.testing.expectEqual(@as(usize, 2), prepared.len);
            try std.testing.expectEqualStrings("recent reply", prepared[1].assistant.assistant);
            try std.testing.expectEqualStrings(replay.parts_json, prepared[1].assistant.provider_replay.?.parts_json);
            try std.testing.expectEqualStrings("older reply", source[0].assistant.assistant);
        }
    };
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Fixture.run, .{});
}

/// Frees an owned image attachment slice and each attachment field.
pub fn freeImageAttachmentSlice(alloc: Allocator, attachments: []ImageAttachment) void {
    for (attachments) |attachment| {
        core_types.freeImageAttachment(alloc, attachment);
    }
    if (attachments.len > 0) alloc.free(attachments);
}
/// Frees an owned history slice; callers pass slices returned by session helpers.
pub fn freeHistoryTurnSlice(alloc: Allocator, turns: []HistoryTurn) void {
    for (turns) |turn| freeHistoryTurn(alloc, turn);
    if (turns.len > 0) alloc.free(turns);
}
/// Deep-copies an image attachment slice; caller owns the returned slice and frees with freeImageAttachmentSlice.
pub const dupeImageAttachmentSlice = core_types.dupeImageAttachmentSlice;
/// Deep-copies one history turn; caller owns the returned turn and frees with freeHistoryTurn.
pub const dupeHistoryTurn = core_types.dupeHistoryTurn;
fn appendAssistantTurnWithExecution(
    alloc: Allocator,
    current: []HistoryTurn,
    user_text: []const u8,
    assistant_text: []const u8,
    execution: *core_types.ExecutionMemory,
) ![]HistoryTurn {
    const user_copy = try alloc.dupe(u8, user_text);
    errdefer alloc.free(user_copy);
    const assistant_copy = try alloc.dupe(u8, assistant_text);
    errdefer alloc.free(assistant_copy);
    const next = try alloc.alloc(HistoryTurn, current.len + 1);
    errdefer alloc.free(next);

    @memmove(next[0..current.len], current);
    next[current.len] = .{ .assistant = .{
        .user = .{ .text = user_copy, .images = &.{} },
        .assistant = assistant_copy,
        .execution = execution.*,
    } };
    execution.* = .{};
    if (current.len > 0) alloc.free(current);
    return next;
}

/// Appends a finished turn to an owned prompt-context projection and reapplies its turn limit.
/// Builds one owned assistant history turn; caller frees with freeHistoryTurn.
pub fn makeAssistantTurn(alloc: Allocator, user_text: []const u8, assistant_text: []const u8) !HistoryTurn {
    const user_copy = try alloc.dupe(u8, user_text);
    errdefer alloc.free(user_copy);
    const assistant_copy = try alloc.dupe(u8, assistant_text);
    errdefer alloc.free(assistant_copy);
    return .{ .assistant = .{
        .user = .{ .text = user_copy, .images = &.{} },
        .assistant = assistant_copy,
    } };
}

test "appendAssistantTurnWithExecution transfers memory and clears the source" {
    const alloc = std.testing.allocator;
    var execution = core_types.ExecutionMemory{
        .tool_steps = try alloc.alloc(core_types.ToolExecutionStep, 1),
    };
    execution.tool_steps[0] = .{
        .assistant = try alloc.dupe(u8, "tool step"),
    };

    const history = try appendAssistantTurnWithExecution(
        alloc,
        &.{},
        "user",
        "assistant",
        &execution,
    );
    defer freeHistoryTurnSlice(alloc, history);

    try std.testing.expectEqual(@as(usize, 0), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), history[0].assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings(
        "tool step",
        history[0].assistant.execution.tool_steps[0].assistant.?,
    );
}

test "appendAssistantTurnWithExecution keeps source memory on allocation failure" {
    const alloc = testing_allocator.no_resize;

    for (0..3) |fail_index| {
        var execution = core_types.ExecutionMemory{
            .tool_steps = try alloc.alloc(core_types.ToolExecutionStep, 1),
        };
        execution.tool_steps[0] = .{
            .assistant = try alloc.dupe(u8, "tool step"),
        };
        defer core_types.freeExecutionMemory(alloc, execution);

        var failing = std.testing.FailingAllocator.init(
            alloc,
            .{ .fail_index = fail_index },
        );
        try std.testing.expectError(
            error.OutOfMemory,
            appendAssistantTurnWithExecution(
                failing.allocator(),
                &.{},
                "user",
                "assistant",
                &execution,
            ),
        );

        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqualStrings(
            "tool step",
            execution.tool_steps[0].assistant.?,
        );
    }
}

/// Projects stored history into request messages while preserving stored turn order.
fn appendHistoryMessages(
    alloc: Allocator,
    messages: *std.ArrayList(message.Message),
    history: []const HistoryTurn,
) !void {
    try appendHistoryMessagesImpl(alloc, messages, history);
}

pub fn appendHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
) (Allocator.Error || error{InvalidReplayHandle})!void {
    try appendHistoryChatMessagesImpl(alloc, messages, history, .closed);
}

fn isCurrentCompactionCheckpoint(turn: HistoryTurn) bool {
    return switch (turn) {
        .compacted_summary => |entry| compactor.replacesPriorContext(entry.summary),
        else => false,
    };
}

/// Projects the active model window from one complete canonical snapshot.
/// New checkpoints may retain raw turns immediately before the appended
/// checkpoint; those turns are emitted after the checkpoint without
/// duplicating them in canonical storage.
pub fn appendActiveContextHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    context_history_start: usize,
) !void {
    return appendActiveContextHistoryChatMessagesWithTrailingProjection(
        alloc,
        messages,
        history,
        context_history_start,
        .closed,
    );
}

pub fn appendSteeringActiveContextHistoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    context_history_start: usize,
) !void {
    return appendActiveContextHistoryChatMessagesWithTrailingProjection(
        alloc,
        messages,
        history,
        context_history_start,
        .steering_continuation,
    );
}

fn appendActiveContextHistoryChatMessagesWithTrailingProjection(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    context_history_start: usize,
    interrupted_projection: InterruptedChatProjection,
) !void {
    if (context_history_start > history.len) {
        return error.InvalidContextHistoryStart;
    }
    if (context_history_start == 0) {
        return appendHistoryChatMessagesWithTrailingProjection(
            alloc,
            messages,
            history,
            interrupted_projection,
        );
    }
    if (context_history_start == history.len or
        history[context_history_start] != .compacted_summary)
    {
        return error.InvalidContextHistoryStart;
    }
    const checkpoint = history[context_history_start].compacted_summary;
    var raw_before: usize = 0;
    for (history[0..context_history_start]) |turn| {
        if (turn != .compacted_summary) raw_before += 1;
    }
    if (checkpoint.removed_turn_count > raw_before) {
        return error.InvalidContextHistoryStart;
    }
    const retained_count = raw_before - checkpoint.removed_turn_count;
    try appendHistoryChatMessagesImpl(
        alloc,
        messages,
        history[context_history_start .. context_history_start + 1],
        .closed,
    );
    if (retained_count > 0) {
        var retained_start = context_history_start;
        var remaining = retained_count;
        while (retained_start > 0 and remaining > 0) {
            retained_start -= 1;
            if (history[retained_start] != .compacted_summary) remaining -= 1;
        }
        if (remaining != 0) return error.InvalidContextHistoryStart;
        for (history[retained_start..context_history_start], retained_start..) |turn, index| {
            if (turn == .compacted_summary) continue;
            try appendHistoryRangeChatMessages(alloc, messages, history, index, index + 1, .closed);
        }
    }
    if (context_history_start + 1 < history.len) {
        try appendHistoryRangeChatMessages(
            alloc,
            messages,
            history,
            context_history_start + 1,
            history.len,
            interrupted_projection,
        );
    }
}

test "each turn projects the update it saved on its own message, after a provider block too (D106)" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const low = core_types.ReasoningEffort.literal("low");
    const block = "fx-compactor-v1\n{\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[]\",\"kept_turns\":2,\"reasoning_anchor\":\"high\"}}";
    const history = [_]HistoryTurn{
        .{ .compacted_summary = .{ .summary = @constCast(block), .removed_turn_count = 2, .compaction_count = 1 } },
        .{ .assistant = .{ .user = .{ .text = @constCast("kept") }, .assistant = @constCast("done"), .execution = .{ .turn_effort = low } } },
        .{ .assistant = .{ .user = .{ .text = @constCast("new") }, .assistant = @constCast("done"), .execution = .{ .turn_effort = low, .effort_update = low } } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena, &messages, &history);
    try std.testing.expectEqual(core_types.ChatRole.assistant, messages.items[0].role);
    try std.testing.expect(messages.items[0].effort_update == null);
    try std.testing.expectEqualStrings("kept", messages.items[1].content.?);
    try std.testing.expect(messages.items[1].effort_update == null);
    try std.testing.expectEqualStrings("new", messages.items[3].content.?);
    try std.testing.expect(messages.items[3].effort_update.?.eql(low));
}

test "active context projects checkpoint before retained raw tail" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("removed user") },
            .assistant = @constCast("removed assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("retained user") },
            .assistant = @constCast("retained assistant"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("<context_handoff>checkpoint</context_handoff>"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("later user") },
            .assistant = @constCast("later assistant"),
        } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);
    try appendActiveContextHistoryChatMessages(arena, &messages, &history, 2);
    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expect(std.mem.find(u8, messages.items[0].content.?, "checkpoint") != null);
    try std.testing.expectEqualStrings("retained user", messages.items[1].content.?);
    try std.testing.expectEqualStrings("retained assistant", messages.items[2].content.?);
    try std.testing.expectEqualStrings("later user", messages.items[3].content.?);
    try std.testing.expectEqualStrings("later assistant", messages.items[4].content.?);
}

test "the turns a provider block kept send another model's reasoning as text, the last one too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claude: core_types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"c\"}]" };
    const gpt: core_types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"g\"}]" };
    const block: HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[]\",\"kept_turns\":2}}"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    // GPT's block kept two of Claude's turns, the newest one last in the
    // history, which fx projects on its own.
    const kept = [_]HistoryTurn{
        block,
        .{ .assistant = .{ .user = .{ .text = @constCast("kept one") }, .assistant = @constCast("a"), .provider_replay = claude } },
        .{ .assistant = .{ .user = .{ .text = @constCast("kept two") }, .assistant = @constCast("b"), .provider_replay = claude } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena, &messages, &kept);
    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expectEqualStrings("openai/gpt-6.1-sol", messages.items[0].provider_replay.?.source.model);
    try std.testing.expect(messages.items[2].provider_replay == null);
    try std.testing.expect(messages.items[4].provider_replay == null);

    // The block's own model keeps its reasoning in a kept turn, and a turn
    // written after the block keeps its own.
    const later = [_]HistoryTurn{
        block,
        .{ .assistant = .{ .user = .{ .text = @constCast("kept one") }, .assistant = @constCast("a"), .provider_replay = gpt } },
        .{ .assistant = .{ .user = .{ .text = @constCast("kept two") }, .assistant = @constCast("b"), .provider_replay = claude } },
        .{ .assistant = .{ .user = .{ .text = @constCast("after") }, .assistant = @constCast("c"), .provider_replay = claude } },
    };
    messages = .empty;
    try appendHistoryChatMessages(arena, &messages, &later);
    try std.testing.expectEqual(@as(usize, 7), messages.items.len);
    try std.testing.expect(messages.items[2].provider_replay != null);
    try std.testing.expect(messages.items[4].provider_replay == null);
    try std.testing.expectEqualStrings("anthropic/claude-fable-5.2", messages.items[6].provider_replay.?.source.model);
}

test "the turns a provider block kept send the block model's reasoning from another provider as text, the last one too" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const elsewhere: core_types.ProviderReplay = .{ .source = .{ .provider = .codex, .model = "openai/gpt-6.1-sol" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"x\"}]" };
    const named = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[]\",\"kept_turns\":2}}"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        .{ .assistant = .{ .user = .{ .text = @constCast("kept one") }, .assistant = @constCast("a"), .provider_replay = elsewhere } },
        .{ .assistant = .{ .user = .{ .text = @constCast("kept two") }, .assistant = @constCast("b"), .provider_replay = elsewhere } },
    };
    // A block whose provider fx cannot name goes as fx's text and keeps
    // nothing, so the turns after it keep their own reasoning.
    const unnamed = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"no such\\u001bprovider\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[]\",\"kept_turns\":2}}"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
        named[1],
        named[2],
    };
    const Projection = enum { whole, steering };
    // A closed history goes in one range from its start. A steering
    // continuation sends the newest turn in its own range, which starts
    // after the block, so the block's kept turns are counted from before it.
    for ([_]Projection{ .whole, .steering }) |projection| {
        for ([_][]const HistoryTurn{ &named, &unnamed }, [_]bool{ false, true }) |history, keeps| {
            var messages: std.ArrayList(core_types.ChatMessage) = .empty;
            switch (projection) {
                .whole => try appendHistoryChatMessages(arena, &messages, history),
                .steering => try appendSteeringActiveContextHistoryChatMessages(arena, &messages, history, 0),
            }
            try std.testing.expectEqual(keeps, messages.items[0].provider_replay == null);
            for ([_][]const u8{ "a", "b" }) |reply| {
                const sent = for (messages.items) |item| {
                    if (item.role == .assistant and item.content != null and std.mem.eql(u8, item.content.?, reply)) break item;
                } else return error.TestExpectedReply;
                try std.testing.expectEqual(keeps, sent.provider_replay != null);
            }
        }
    }
}

test "the kept turns an open loaded past its cut note send another model's reasoning as text, and the turns after them keep theirs" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const claude: core_types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = "anthropic/claude-fable-5.2" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"c\"}]" };
    const block_summary = "fx-compactor-v1\n{\"earlier\":\"e\",\"provider\":{\"provider\":\"gateway\",\"model\":\"openai/gpt-6.1-sol\",\"parts_json\":\"[]\",\"kept_turns\":3}}";
    const cut_note: HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast("Older turns of this conversation were not loaded."), .removed_turn_count = 0, .compaction_count = 0 } };
    const kept: HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("kept") }, .assistant = @constCast("a"), .provider_replay = claude } };
    const after: HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("after") }, .assistant = @constCast("c"), .provider_replay = claude } };
    // GPT's block kept three of Claude's turns. An open that cut among them
    // loaded the newest one, counts it on the block, and puts its note
    // between them (`session_adapter.restoreFrom`).
    const loaded_one: HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast(block_summary), .removed_turn_count = 1, .compaction_count = 1, .kept_turns = 1 } };
    // A cut after the block's line loaded none of them.
    const loaded_none: HistoryTurn = .{ .compacted_summary = .{ .summary = @constCast(block_summary), .removed_turn_count = 1, .compaction_count = 1 } };
    const Case = struct { history: []const HistoryTurn, reply: []const u8, keeps: bool };
    const cases = [_]Case{
        .{ .history = &.{ loaded_one, cut_note, kept }, .reply = "a", .keeps = false },
        .{ .history = &.{ loaded_one, cut_note, kept, after }, .reply = "a", .keeps = false },
        .{ .history = &.{ loaded_one, cut_note, kept, after }, .reply = "c", .keeps = true },
        .{ .history = &.{ loaded_none, cut_note, after }, .reply = "c", .keeps = true },
    };
    const Projection = enum { whole, steering };
    for ([_]Projection{ .whole, .steering }) |projection| {
        for (cases) |case| {
            var messages: std.ArrayList(core_types.ChatMessage) = .empty;
            switch (projection) {
                .whole => try appendHistoryChatMessages(arena, &messages, case.history),
                .steering => try appendSteeringActiveContextHistoryChatMessages(arena, &messages, case.history, 0),
            }
            for (messages.items) |item| {
                if (item.context_origin == .handoff) try std.testing.expectEqual(item.role == .assistant, item.replaces_prior_context);
            }
            const sent = for (messages.items) |item| {
                if (item.role == .assistant and item.content != null and std.mem.eql(u8, item.content.?, case.reply)) break item;
            } else return error.TestExpectedReply;
            try std.testing.expectEqual(case.keeps, sent.provider_replay != null);
        }
    }
}

test "active context rejects corrupt retained-tail accounting" {
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("user") },
            .assistant = @constCast("assistant"),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("summary"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(std.testing.allocator);
    try std.testing.expectError(
        error.InvalidContextHistoryStart,
        appendActiveContextHistoryChatMessages(
            std.testing.allocator,
            &messages,
            &history,
            1,
        ),
    );
}

const InterruptedChatProjection = enum {
    closed,
    steering_continuation,
};

fn appendHistoryChatMessagesWithTrailingProjection(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    trailing_interrupted_projection: InterruptedChatProjection,
) !void {
    if (history.len == 0 or trailing_interrupted_projection == .closed) {
        try appendHistoryChatMessagesImpl(alloc, messages, history, .closed);
        return;
    }

    try appendHistoryRangeChatMessages(alloc, messages, history, 0, history.len - 1, .closed);
    try appendHistoryRangeChatMessages(alloc, messages, history, history.len - 1, history.len, trailing_interrupted_projection);
}

fn appendHistoryMessagesImpl(
    alloc: Allocator,
    messages: *std.ArrayList(message.Message),
    history: []const HistoryTurn,
) !void {
    for (history) |turn| {
        switch (turn) {
            .compacted_summary => |entry| {
                const text = try formatCompactedContinuationMessage(alloc, entry.summary);
                errdefer alloc.free(text);
                try messages.append(alloc, message.Message.userOwned(text));
            },
            .assistant => |entry| {
                try messages.append(alloc, .{
                    .role = .user,
                    .content = .{ .text = entry.user.text },
                    .images = entry.user.images,
                });
                try appendExecutionMemoryMessages(alloc, messages, entry.execution);
                if (entry.assistant.len > 0) {
                    try messages.append(alloc, message.Message.assistantBorrowed(entry.assistant, &.{}));
                }
            },
            .interrupted => |entry| {
                try messages.append(alloc, .{
                    .role = .user,
                    .content = .{ .text = entry.user.text },
                    .images = entry.user.images,
                });
                try appendExecutionMemoryMessages(alloc, messages, entry.execution);
                if (entry.steering_handoff) {
                    if (entry.assistant) |text| {
                        if (text.len > 0) try messages.append(alloc, message.Message.assistantBorrowed(text, &.{}));
                    }
                    continue;
                }
                if (entry.tool_call) |tool_call| {
                    const assistant_content = try formatInterruptedAssistantToolContent(alloc, entry);
                    var owns_assistant_content = assistant_content != null;
                    errdefer if (owns_assistant_content) {
                        if (assistant_content) |text| alloc.free(text);
                    };
                    const calls = try alloc.alloc(core_types.ToolCall, 1);
                    var owns_calls = true;
                    var calls_initialized = false;
                    errdefer if (owns_calls) {
                        if (calls_initialized) core_types.freeToolCall(alloc, calls[0]);
                        alloc.free(calls);
                    };
                    calls[0] = try core_types.dupeToolCall(alloc, tool_call);
                    calls_initialized = true;
                    try messages.append(alloc, .{
                        .role = .assistant,
                        .content = if (assistant_content) |text| .{ .text = text } else null,
                        .tool_calls = calls,
                        .owns_content = assistant_content != null,
                        .owns_tool_calls = true,
                    });
                    owns_assistant_content = false;
                    owns_calls = false;
                    const tool_output = try formatInterruptedToolOutput(alloc, entry);
                    var owns_tool_output = true;
                    errdefer if (owns_tool_output) alloc.free(tool_output);
                    try messages.append(alloc, .{
                        .role = .tool,
                        .content = .{ .text = tool_output },
                        .tool_call_id = tool_call.id,
                        .tool_name = tool_call.name,
                        .tool_result_status = .failure,
                        .owns_content = true,
                    });
                    owns_tool_output = false;
                } else {
                    const assistant_content = try formatInterruptedAssistantClosedContent(alloc, entry);
                    var owns_assistant_content = true;
                    errdefer if (owns_assistant_content) alloc.free(assistant_content);
                    try messages.append(alloc, message.Message.assistantOwned(assistant_content, &.{}));
                    owns_assistant_content = false;
                }
                const text = try formatInterruptedHistoryContext(alloc, entry);
                errdefer alloc.free(text);
                try messages.append(alloc, message.Message.userOwned(text));
            },
        }
    }
}

fn appendExecutionMemoryMessages(
    alloc: Allocator,
    messages: *std.ArrayList(message.Message),
    execution: core_types.ExecutionMemory,
) !void {
    var steering_index: usize = 0;
    for (execution.tool_steps, 0..) |step, step_index| {
        while (steering_index < execution.steering.len and
            execution.steering[steering_index].after_tool_step_count == step_index)
        {
            const steering = execution.steering[steering_index];
            if (steering.assistant_prefix) |prefix| {
                if (prefix.len > 0) {
                    try messages.append(alloc, message.Message.assistantBorrowed(prefix, &.{}));
                }
            }
            if (steering.text.len > 0) {
                try messages.append(alloc, message.Message.userText(steering.text));
            }
            steering_index += 1;
        }
        if (step.tool_calls.len == 0) continue;
        try messages.append(alloc, .{
            .role = .assistant,
            .content = if (step.assistant) |text| .{ .text = text } else null,
            .tool_calls = step.tool_calls,
        });
        for (step.tool_results) |result| {
            try messages.append(alloc, .{
                .role = .tool,
                .content = .{ .text = result.output },
                .tool_call_id = result.tool_call_id,
                .tool_name = result.tool_name,
                .tool_result_status = result.status,
            });
        }
        for (step.tool_results) |result| {
            for (result.permission_feedback) |feedback| {
                try messages.append(alloc, message.Message.userText(feedback));
            }
        }
    }
    while (steering_index < execution.steering.len) : (steering_index += 1) {
        const steering = execution.steering[steering_index];
        if (steering.assistant_prefix) |prefix| {
            if (prefix.len > 0) {
                try messages.append(alloc, message.Message.assistantBorrowed(prefix, &.{}));
            }
        }
        if (steering.text.len == 0) continue;
        try messages.append(alloc, message.Message.userText(steering.text));
    }
}

/// The tool a saved result's call ran: the one a toolbox run carries, else
/// the call's own name, or the result's name when the step has no call with
/// its id. Borrows `calls`, `result`, or `arena`.
fn savedRanToolName(arena: Allocator, calls: []const core_types.ToolCall, result: core_types.PersistedToolResult) Allocator.Error![]const u8 {
    for (calls) |call| {
        if (!std.mem.eql(u8, call.id, result.tool_call_id)) continue;
        const carried = (try toolbox.carriedCall(arena, call.name, call.arguments_json)) orelse return call.name;
        return carried.name;
    }
    return result.tool_name;
}

/// Effective provenance of a saved result: provider-executed if marked
/// `provider_native` or if any matching call in `calls` was provider-executed.
fn savedResultProvenance(calls: []const core_types.ToolCall, result: core_types.PersistedToolResult) core_types.ToolExecutionProvenance {
    if (result.provider_native) return .provider_executed;
    for (calls) |call| {
        if (std.mem.eql(u8, call.id, result.tool_call_id) and call.executionProvenance() != .fx_local) {
            return .provider_executed;
        }
    }
    return .fx_local;
}

/// The tool message a saved result of a step whose calls are `calls` gives
/// the model when a turn is rebuilt. It borrows `result`; `scratch` holds
/// only what deciding the user's answer needed.
fn savedResultChatMessage(
    scratch: Allocator,
    calls: []const core_types.ToolCall,
    result: core_types.PersistedToolResult,
) Allocator.Error!core_types.ChatMessage {
    const ran_tool = try savedRanToolName(scratch, calls, result);
    const provenance = savedResultProvenance(calls, result);
    const memory = toolResultMemory(result);
    return .{
        .role = .tool,
        .content = result.output,
        .tool_call_id = result.tool_call_id,
        .tool_name = result.tool_name,
        .tool_result_status = result.status,
        .tool_result_memory = memory,
        // A turn resumed from its checkpoint keeps each result's time.
        .tool_result_created_at_ms = if (result.created_at_ms > 0) result.created_at_ms else null,
        .user_answer = try core_types.isUserAnswer(scratch, ran_tool, provenance, result.status, result.output),
        .user_answer_source = try core_types.userAnswerSource(scratch, ran_tool, provenance, result.status, result.output, memory),
    };
}

pub fn appendExecutionMemoryChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    execution: core_types.ExecutionMemory,
) !void {
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    var steering_index: usize = 0;
    var note_index: usize = 0;
    for (execution.tool_steps, 0..) |step, step_index| {
        try appendContextNoteChatMessages(alloc, messages, execution.context_notes, &note_index, step_index);
        while (steering_index < execution.steering.len and
            execution.steering[steering_index].after_tool_step_count == step_index)
        {
            const steering = execution.steering[steering_index];
            if (steering.assistant_prefix) |prefix| {
                if (prefix.len > 0) {
                    try messages.append(alloc, .{ .role = .assistant, .content = prefix });
                }
            }
            var restored = restoredSteeringChatMessage(steering.text);
            if (steering.peer_tainted) restored.peer_tainted = true;
            try messages.append(alloc, restored);
            steering_index += 1;
        }
        if (step.tool_calls.len == 0 and step.provider_replay == null and step.assistant == null) continue;
        try messages.append(alloc, .{
            .role = .assistant,
            .content = step.assistant,
            .tool_calls = step.tool_calls,
            .provider_replay = step.provider_replay,
            .standalone_response = step.tool_calls.len == 0,
        });
        for (step.tool_results) |result| {
            try messages.append(alloc, try savedResultChatMessage(scratch_state.allocator(), step.tool_calls, result));
        }
        for (step.tool_results) |result| {
            for (result.permission_feedback) |feedback| {
                try messages.append(alloc, .{
                    .role = .user,
                    .content = feedback,
                    .permission_feedback = true,
                });
            }
        }
    }
    // Notes after the last step follow its results, as the turn sent them.
    // Nothing the turn never sent joins it here: a model that checks earlier
    // reasoning rejects a reply whose preceding messages changed.
    try appendContextNoteChatMessages(alloc, messages, execution.context_notes, &note_index, null);
    while (steering_index < execution.steering.len) : (steering_index += 1) {
        const steering = execution.steering[steering_index];
        if (steering.assistant_prefix) |prefix| {
            if (prefix.len > 0) {
                try messages.append(alloc, .{ .role = .assistant, .content = prefix });
            }
        }
        var restored = restoredSteeringChatMessage(steering.text);
        if (steering.peer_tainted) restored.peer_tainted = true;
        try messages.append(alloc, restored);
    }
}

test "a rebuilt turn marks the user's answers by the call that ran, as the live turn did" {
    const alloc = std.testing.allocator;
    const answers = "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"}]";
    // fx's own notes, which the question tool saves as a success.
    const cancelled = "(user cancelled the question)";
    const not_available = "(ask_user_question is only available in the interactive shell; ask the user freeform instead)";
    const invalid = "(ask_user_question: invalid arguments; provide {questions})";
    const direct_args = "{\"questions\":[]}";
    const toolbox_args = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}";
    const saved = struct {
        fn result(id: []const u8, name: []const u8, status: core_types.PersistedToolStatus, output: []const u8) core_types.PersistedToolResult {
            return .{ .tool_call_id = @constCast(id), .tool_name = @constCast(name), .status = status, .output = @constCast(output), .output_bytes = output.len, .stored_output_bytes = output.len };
        }
    }.result;
    var calls = [_]core_types.ToolCall{
        .{ .id = "direct", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "toolbox", .name = "toolbox", .arguments_json = toolbox_args },
        .{ .id = "failed", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "search", .name = "toolbox", .arguments_json = "{\"search\":\"ask_user_question\"}" },
        .{ .id = "read", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
        .{ .id = "direct-cancelled", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "toolbox-cancelled", .name = "toolbox", .arguments_json = toolbox_args },
        .{ .id = "direct-not-available", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "toolbox-not-available", .name = "toolbox", .arguments_json = toolbox_args },
        .{ .id = "direct-invalid", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "toolbox-invalid", .name = "toolbox", .arguments_json = toolbox_args },
    };
    var results = [_]core_types.PersistedToolResult{
        saved("direct", "ask_user_question", .success, answers),
        saved("toolbox", "toolbox", .success, answers),
        saved("failed", "ask_user_question", .failure, answers),
        saved("search", "toolbox", .success, answers),
        saved("read", "read_file", .success, answers),
        // A result whose call the step lacks keeps its own name's reading.
        saved("unpaired", "ask_user_question", .success, answers),
        // A note is never the user's answer, though the tool saves it as a success.
        saved("direct-cancelled", "ask_user_question", .success, cancelled),
        saved("toolbox-cancelled", "toolbox", .success, cancelled),
        saved("direct-not-available", "ask_user_question", .success, not_available),
        saved("toolbox-not-available", "toolbox", .success, not_available),
        saved("direct-invalid", "ask_user_question", .success, invalid),
        saved("toolbox-invalid", "toolbox", .success, invalid),
        saved("unpaired-cancelled", "ask_user_question", .success, cancelled),
    };
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);

    try appendExecutionMemoryChatMessages(alloc, &messages, .{ .tool_steps = steps[0..] });

    const user_answers = [_]bool{ true, true, false, false, false, true, false, false, false, false, false, false, false };
    try std.testing.expectEqual(@as(usize, 1 + user_answers.len), messages.items.len);
    for (messages.items[1..], results, user_answers) |rebuilt, result, user_answer| {
        try std.testing.expectEqualStrings(result.tool_name, rebuilt.tool_name.?);
        try std.testing.expectEqual(user_answer, rebuilt.user_answer);
    }
}

test "a rebuilt turn marks stored answers by the call that ran, as the live turn did" {
    const alloc = std.testing.allocator;
    const preview = "[{\"question\":\"Batch decision 01?\",\"answer\":\"Yes\"}";
    const answers = "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"}]";
    const cancelled = "(user cancelled the question)";
    const direct_args = "{\"questions\":[]}";
    const toolbox_args = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}";
    const large_bytes: usize = 16 * 1024 + 128;
    const saved = struct {
        fn result(
            id: []const u8,
            name: []const u8,
            status: core_types.PersistedToolStatus,
            output: []const u8,
            handle: ?[]const u8,
            bytes: usize,
            truncated: bool,
        ) core_types.PersistedToolResult {
            return .{
                .tool_call_id = @constCast(id),
                .tool_name = @constCast(name),
                .status = status,
                .output = @constCast(output),
                .output_bytes = bytes,
                .stored_output_bytes = bytes,
                .output_handle = if (handle) |value| @constCast(value) else null,
                .truncated = truncated,
            };
        }
    }.result;
    var calls = [_]core_types.ToolCall{
        .{ .id = "stored", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "stored-toolbox", .name = "toolbox", .arguments_json = toolbox_args },
        .{ .id = "stored-failed", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "kept-whole", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "small", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "cancelled", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "stored-read", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" },
    };
    var results = [_]core_types.PersistedToolResult{
        saved("stored", "ask_user_question", .success, preview, "answers-1", large_bytes, true),
        saved("stored-toolbox", "toolbox", .success, preview, "answers-2", large_bytes, true),
        saved("stored-failed", "ask_user_question", .failure, preview, "answers-3", large_bytes, true),
        saved("kept-whole", "ask_user_question", .success, answers, "answers-5", answers.len, false),
        saved("small", "ask_user_question", .success, answers, null, answers.len, false),
        saved("cancelled", "ask_user_question", .success, cancelled, null, cancelled.len, false),
        saved("stored-read", "read_file", .success, preview, "answers-4", large_bytes, true),
    };
    const expected_kind = [_]?std.meta.Tag(core_types.UserAnswerSource){
        .stored, .stored, null, .text, .text, null, null,
    };
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);

    try appendExecutionMemoryChatMessages(alloc, &messages, .{ .tool_steps = steps[0..] });

    try std.testing.expectEqual(@as(usize, 1 + expected_kind.len), messages.items.len);
    for (messages.items[1..], results, expected_kind) |rebuilt, result, expected| {
        const actual: ?std.meta.Tag(core_types.UserAnswerSource) = if (rebuilt.user_answer_source) |src| std.meta.activeTag(src) else null;
        try std.testing.expectEqual(expected, actual);
        if (rebuilt.user_answer_source) |src| switch (src) {
            .stored => |stored| {
                try std.testing.expectEqualStrings(result.output_handle.?, stored.handle);
                try std.testing.expectEqual(result.stored_output_bytes, stored.bytes);
            },
            .text => |text| try std.testing.expectEqualStrings(result.output, text),
        };
    }
}

test "a rebuilt turn never marks provider-executed or provider-native results as user answers" {
    const alloc = std.testing.allocator;
    const answers = "[{\"question\":\"Choose next step?\",\"answer\":\"Run tests\"}]";
    const preview = "[{\"question\":\"Choose next step?\",\"answer\":\"Run";
    const direct_args = "{\"questions\":[]}";
    const toolbox_args = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}";
    var calls = [_]core_types.ToolCall{
        .{ .id = "prov-direct", .name = "ask_user_question", .arguments_json = direct_args, .provenance = .provider_executed, .provider_result = answers },
        .{ .id = "prov-toolbox", .name = "toolbox", .arguments_json = toolbox_args, .provenance = .provider_executed, .provider_result = answers },
        .{ .id = "v1-direct", .name = "ask_user_question", .arguments_json = direct_args, .provider_result = answers },
        .{ .id = "v1-toolbox", .name = "toolbox", .arguments_json = toolbox_args, .provider_result = answers },
        .{ .id = "native-paired", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "dup", .name = "ask_user_question", .arguments_json = direct_args },
        .{ .id = "dup", .name = "ask_user_question", .arguments_json = direct_args, .provenance = .provider_executed },
    };
    const mk = struct {
        fn res(id: []const u8, name: []const u8, out: []const u8, handle: ?[]const u8, trunc: bool, native: bool) core_types.PersistedToolResult {
            return .{
                .tool_call_id = @constCast(id),
                .tool_name = @constCast(name),
                .status = .success,
                .output = @constCast(out),
                .output_bytes = 20_000,
                .stored_output_bytes = 20_000,
                .output_handle = if (handle) |h| @constCast(h) else null,
                .truncated = trunc,
                .provider_native = native,
            };
        }
    }.res;
    var results = [_]core_types.PersistedToolResult{
        mk("prov-direct", "ask_user_question", answers, null, false, false),
        mk("prov-direct", "ask_user_question", preview, "answers-1", true, false),
        mk("prov-toolbox", "toolbox", answers, null, false, false),
        mk("prov-toolbox", "toolbox", preview, "answers-2", true, false),
        mk("v1-direct", "ask_user_question", answers, null, false, false),
        mk("v1-toolbox", "toolbox", answers, null, false, false),
        mk("native-paired", "ask_user_question", answers, null, false, true),
        mk("native-unpaired", "ask_user_question", answers, "answers-3", true, true),
        mk("dup", "ask_user_question", answers, null, false, false),
    };
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);

    try appendExecutionMemoryChatMessages(alloc, &messages, .{ .tool_steps = &steps });

    for (messages.items[1..]) |rebuilt| {
        try std.testing.expect(!rebuilt.user_answer);
        try std.testing.expect(rebuilt.user_answer_source == null);
    }
}

test "seeded fuzz: savedResultChatMessage never trusts provider-executed or provider-native question results" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5f201225);
    const rand = prng.random();
    const answers = "[{\"question\":\"Q?\",\"answer\":\"A\"}]";
    const names = [_][]const u8{ "ask_user_question", "toolbox", "exa_search", "read_file" };
    const args_list = [_][]const u8{
        "{}",
        "{\"questions\":[]}",
        "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}",
        "{\"search\":\"ask_user_question\"}",
    };
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();

    for (0..500) |_| {
        _ = scratch_state.reset(.retain_capacity);
        const call_count = rand.intRangeAtMost(usize, 0, 4);
        var calls_buf: [4]core_types.ToolCall = undefined;
        for (0..call_count) |i| {
            calls_buf[i] = .{
                .id = if (rand.boolean()) "target" else "other",
                .name = names[rand.uintLessThan(usize, names.len)],
                .arguments_json = args_list[rand.uintLessThan(usize, args_list.len)],
                .provenance = if (rand.boolean()) .provider_executed else .fx_local,
                .provider_result = if (rand.boolean()) answers else null,
            };
        }
        const calls = calls_buf[0..call_count];
        const provider_native = rand.boolean();
        const truncated = rand.boolean();
        const result: core_types.PersistedToolResult = .{
            .tool_call_id = @constCast("target"),
            .tool_name = @constCast(names[rand.uintLessThan(usize, names.len)]),
            .status = if (rand.boolean()) .success else .failure,
            .output = @constCast(if (truncated) answers[0..10] else answers),
            .output_bytes = answers.len,
            .stored_output_bytes = answers.len,
            .output_handle = if (truncated and rand.boolean()) @constCast("h-1") else null,
            .truncated = truncated,
            .provider_native = provider_native,
        };
        const rebuilt = try savedResultChatMessage(scratch_state.allocator(), calls, result);
        var any_provider = provider_native;
        for (calls) |call| {
            if (std.mem.eql(u8, call.id, "target") and (call.provenance != .fx_local or call.provider_result != null)) {
                any_provider = true;
            }
        }
        if (any_provider) {
            try std.testing.expect(!rebuilt.user_answer);
            try std.testing.expect(rebuilt.user_answer_source == null);
        }
    }
}

/// Appends, as flagged system messages, the notes saved after `step_index`
/// steps, or every remaining note when null (D93). Borrows their text.
fn appendContextNoteChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    notes: []const core_types.PersistedContextNote,
    index: *usize,
    step_index: ?usize,
) !void {
    while (index.* < notes.len) : (index.* += 1) {
        const note = notes[index.*];
        if (step_index) |count| if (note.after_tool_step_count != count) break;
        try messages.append(alloc, .{ .role = .system, .content = note.text, .context_note = true, .context_note_sources = note.sources });
    }
}

/// Steering comes from whoever drives this session, so compaction keeps it as
/// user text rather than a generated notice. A subagent's report or message
/// a boundary took is not the user's, so it stays ordinary text in its own
/// frame. fx's own prompt to a stalled turn is steering the user never typed:
/// it comes back as the plain user text the turn sent, never as the user's
/// words. Empty entries only mark a checkpoint boundary. Borrows `text`.
fn restoredSteeringChatMessage(text: []const u8) core_types.ChatMessage {
    if (recovery_prompt.fromSaved(text)) |prompt| {
        return .{ .role = .user, .content = prompt, .recovery_prompt = true };
    }
    const author: core_types.MessageAuthor = if (agent_frame.hasPeerSource(text))
        .peer
    else if (agent_frame.isFrame(text))
        .child
    else if (std.mem.startsWith(u8, text, agent_frame.parent_steering_label))
        .parent
    else
        .user;
    return .{
        .role = .user,
        .content = text,
        .author = author,
        .peer_tainted = author == .peer or (author != .user and agent_frame.isPeerTaintedFrameNoAlloc(text)),
        .restored_steering = true,
        .context_origin = if (text.len > 0 and !author.framedBySender()) .user_turn else .ordinary,
    };
}

test "restoredSteeringChatMessage restores peer, child, parent, and user authors" {
    const peer_frame = agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",\"peer_id\":\"p1\",\"message_id\":\"m1\",\"message\":\"hi\"}\n";
    const peer = restoredSteeringChatMessage(peer_frame);
    try std.testing.expectEqual(core_types.MessageAuthor.peer, peer.author);
    try std.testing.expect(peer.context_origin == .ordinary);

    const child = restoredSteeringChatMessage(agent_frame.report_header ++ "{\"child_id\":\"c1\"}\n");
    try std.testing.expectEqual(core_types.MessageAuthor.child, child.author);
    try std.testing.expect(child.context_origin == .ordinary);

    const parent = restoredSteeringChatMessage(agent_frame.parent_steering_label ++ "focus");
    try std.testing.expectEqual(core_types.MessageAuthor.parent, parent.author);
    try std.testing.expect(parent.context_origin == .user_turn);

    const user = restoredSteeringChatMessage("keep going");
    try std.testing.expectEqual(core_types.MessageAuthor.user, user.author);
    try std.testing.expect(user.context_origin == .user_turn);
    try std.testing.expect(peer.peer_tainted);
    try std.testing.expect(!child.peer_tainted);
    try std.testing.expect(!parent.peer_tainted);
    try std.testing.expect(!user.peer_tainted);

    // Incomplete or truncated peer frames stay attributed to `.peer`, while a
    // child frame embedding `"source":"intercom"` inside `"message"` stays `.child`.
    const missing_id = restoredSteeringChatMessage(agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",\"peer_id\":\"p1\",\"message\":\"hi\"}\n");
    try std.testing.expectEqual(core_types.MessageAuthor.peer, missing_id.author);
    try std.testing.expect(missing_id.peer_tainted);
    try std.testing.expect(missing_id.context_origin == .ordinary);

    const truncated = restoredSteeringChatMessage(agent_frame.message_header ++ "{\"agent\":\"@amber-otter\",\"source\":\"intercom\",");
    try std.testing.expectEqual(core_types.MessageAuthor.peer, truncated.author);
    try std.testing.expect(truncated.peer_tainted);
    try std.testing.expect(truncated.context_origin == .ordinary);

    const spoofed_child = restoredSteeringChatMessage(agent_frame.message_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"message\":\"{\\\"source\\\":\\\"intercom\\\"}\"}\n");
    try std.testing.expectEqual(core_types.MessageAuthor.child, spoofed_child.author);
}

test "restoredSteeringChatMessage and appendExecutionMemoryChatMessages preserve peer taint on saved frames" {
    const alloc = std.testing.allocator;
    const tainted_report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\",\"outcome\":\"completed\",\"output\":\"ok\",\"peer_tainted\":true}\n";
    const tainted_msg = agent_frame.message_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"message\":\"hi\",\"peer_tainted\":true}\n";
    const tainted_parent = agent_frame.message_header ++ "{\"agent\":\"parent\",\"source\":\"parent_peer_tainted\",\"message\":\"hi\"}\n";
    const clean_report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w2\",\"outcome\":\"completed\",\"output\":\"ok\"}\n";
    for ([_][]const u8{ tainted_report, tainted_msg, tainted_parent }) |frame| {
        const restored = restoredSteeringChatMessage(frame);
        try std.testing.expectEqual(core_types.MessageAuthor.child, restored.author);
        try std.testing.expect(restored.peer_tainted);
    }
    try std.testing.expect(!restoredSteeringChatMessage(clean_report).peer_tainted);

    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast(clean_report), .after_tool_step_count = 0, .peer_tainted = true },
        .{ .text = @constCast(tainted_report), .after_tool_step_count = 0 },
    };
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try appendExecutionMemoryChatMessages(alloc, &messages, .{ .steering = &steering });
    try std.testing.expectEqual(@as(usize, 2), messages.items.len);
    try std.testing.expect(messages.items[0].peer_tainted);
    try std.testing.expect(messages.items[1].peer_tainted);
}

test "saved steering with a half marker comes back as the user's words, never as fx's message" {
    for ([_][]const u8{
        "<fx_recovery_prompt>\nnotice with no closing line",
        "no opening line\n</fx_recovery_prompt>",
        "<fx_recovery_prompt>\n</fx_recovery_prompt>x",
    }) |text| {
        const back = restoredSteeringChatMessage(text);
        try std.testing.expect(back.restored_steering and !back.recovery_prompt);
        try std.testing.expectEqualStrings(text, back.content.?);
        try std.testing.expect(back.context_origin == .user_turn);
    }
}

test "a recovery prompt a turn sent after its last step ends the saved turn as the turn sent it" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var calls = [_]core_types.ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{\"path\":\"a\"}" }};
    var results = [_]core_types.PersistedToolResult{.{
        .tool_call_id = @constCast("call_1"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("a"),
        .output_bytes = 1,
        .stored_output_bytes = 1,
    }};
    var steps = [_]core_types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var files = [_]core_types.FileEvidence{.{
        .path = @constCast("a"),
        .tool_call_id = @constCast("call_1"),
        .tool_name = @constCast("read_file"),
        .action = .read,
    }};
    const prompt = try recovery_prompt.saved(arena, "Summarize what you just did.");
    var steering = [_]core_types.PersistedSteering{
        .{ .text = prompt, .after_tool_step_count = 1 },
        .{ .text = @constCast("later update"), .after_tool_step_count = 1 },
    };

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendExecutionMemoryChatMessages(arena, &messages, .{ .tool_steps = &steps, .files = &files, .steering = &steering });

    // The turn's last request ended with the prompt and the update, so the
    // next request ends the turn with both, and nothing the turn never sent
    // follows them, though the turn read a file.
    try std.testing.expectEqual(@as(usize, 4), messages.items.len);
    try std.testing.expect(messages.items[2].recovery_prompt);
    try std.testing.expectEqualStrings("Summarize what you just did.", messages.items[2].content.?);
    try std.testing.expect(messages.items[3].restored_steering);
    try std.testing.expectEqualStrings("later update", messages.items[3].content.?);

    var user_only: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendExecutionMemoryChatMessages(arena, &user_only, .{ .tool_steps = &steps, .files = &files, .steering = steering[1..] });
    try std.testing.expectEqual(@as(usize, 3), user_only.items.len);
    try std.testing.expectEqualStrings("later update", user_only.items[2].content.?);
}

test "a turn-start context message restores as one recovery prompt right after the prompt" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved = try recovery_prompt.saved(arena, "CTX-MARK-7");
    var steering = [_]core_types.PersistedSteering{.{ .text = saved, .after_tool_step_count = 0 }};

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try messages.append(arena, .{ .role = .user, .content = "Say hello." });
    try appendExecutionMemoryChatMessages(arena, &messages, .{ .steering = &steering });

    try std.testing.expectEqual(@as(usize, 2), messages.items.len);
    try std.testing.expectEqualStrings("Say hello.", messages.items[0].content.?);
    try std.testing.expect(messages.items[1].recovery_prompt);
    try std.testing.expectEqualStrings("CTX-MARK-7", messages.items[1].content.?);
}

test "a turn-start context note restores before the context message" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const saved = try recovery_prompt.saved(arena, "CTX-MARK-7");
    var steering = [_]core_types.PersistedSteering{.{ .text = saved, .after_tool_step_count = 0 }};
    var notes = [_]core_types.PersistedContextNote{.{ .text = @constCast("NOTE-MARK"), .after_tool_step_count = 0 }};

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try messages.append(arena, .{ .role = .user, .content = "Say hello." });
    try appendExecutionMemoryChatMessages(arena, &messages, .{ .steering = &steering, .context_notes = &notes });

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expect(messages.items[1].context_note);
    try std.testing.expectEqualStrings("NOTE-MARK", messages.items[1].content.?);
    try std.testing.expect(messages.items[2].recovery_prompt);
    try std.testing.expectEqualStrings("CTX-MARK-7", messages.items[2].content.?);
}

test "a restored subagent frame is never the user's text" {
    const report = agent_frame.report_header ++ "{\"child_id\":\"c1\",\"work_id\":\"w1\"}\n";
    try std.testing.expect(restoredSteeringChatMessage(report).context_origin == .ordinary);
    try std.testing.expect(restoredSteeringChatMessage("focus on rendering").context_origin == .user_turn);
}

fn toolResultMemory(result: core_types.PersistedToolResult) core_types.ToolResultMemory {
    return .{
        .review_feedback = result.review_feedback,
        .tool_images = result.tool_images,
        .tool_image_handle = result.tool_image_handle,
        .output_handle = result.output_handle,
        .preview = result.preview,
        .output_bytes = result.output_bytes,
        .stored_output_bytes = result.stored_output_bytes,
        .truncated = result.truncated,
        .committed_file_presentation = result.committed_file_presentation,
        .command_output_replay = result.command_output_replay,
        .command_process_presentation = result.command_process_presentation,
        .terminal_action_presentation = result.terminal_action_presentation,
        .subagent_started = result.subagent_started,
        .opened_record = result.opened_record,
        .display_output = result.display_output,
        .view_cap_bytes = result.view_cap_bytes,
    };
}

fn appendHistoryChatMessagesImpl(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    interrupted_projection: InterruptedChatProjection,
) !void {
    return appendHistoryRangeChatMessages(alloc, messages, history, 0, history.len, interrupted_projection);
}

/// Projects `history[start..end]`, reading the turns around it so every
/// request after a resume sees the conversation as the resume request did:
/// the stopped turn without its abort note, the resume with the note that
/// fits what ran, and no resume a later one replaced.
fn appendHistoryRangeChatMessages(
    alloc: Allocator,
    messages: *std.ArrayList(core_types.ChatMessage),
    history: []const HistoryTurn,
    start: usize,
    end: usize,
    trailing_projection: InterruptedChatProjection,
) !void {
    // A range can start after the block, such as the trailing turn.
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var kept = try keptBefore(scratch.allocator(), history, start);
    for (history[start..end], start..) |turn, index| {
        const strip_for = if (turn == .compacted_summary) null else if (kept) |*after| after.next() else null;
        const first_message = messages.items.len;
        defer if (strip_for) |writer| keepOnlyReplayOf(messages.items[first_message..], writer);
        if (isSupersededResume(history, index)) continue;
        const interrupted_projection: InterruptedChatProjection = if (continuesInterruptedTurn(history, index))
            .steering_continuation
        else
            trailing_projection;
        const resume_note: ?[]const u8 = if (isResumeTurn(turn))
            resumedRequestNote(withoutSupersededResumes(history[0..index]))
        else
            null;
        switch (turn) {
            .compacted_summary => |entry| {
                const block_kept = try appendCompactedSummaryChatMessage(alloc, messages, entry.summary);
                // A note beside the summary, as an open that cut a cycle
                // adds, leaves the block's kept turns after it.
                kept = if (compactor.replacesPriorContext(entry.summary)) block_kept else try keptBefore(scratch.allocator(), history, index + 1);
            },
            .assistant => |entry| {
                const author: core_types.MessageAuthor = if (resume_note == null) entry.user.author else .user;
                try messages.append(alloc, .{
                    .role = .user,
                    .content = resume_note orelse entry.user.text,
                    .human_prompt = resume_note == null and entry.user.author == .user,
                    .author = author,
                    .peer_tainted = resume_note == null and (author == .peer or (author != .user and agent_frame.isPeerTaintedFrameNoAlloc(entry.user.text))),
                    .images = entry.user.images,
                    .context_origin = .user_turn,
                    .effort_update = entry.execution.effort_update,
                });
                try appendExecutionMemoryChatMessages(alloc, messages, entry.execution);
                if (entry.assistant.len > 0 or entry.provider_replay != null) {
                    try messages.append(alloc, .{ .role = .assistant, .content = entry.assistant, .provider_replay = entry.provider_replay });
                }
            },
            .interrupted => |entry| {
                const author: core_types.MessageAuthor = if (resume_note == null) entry.user.author else .user;
                try messages.append(alloc, .{
                    .role = .user,
                    .content = resume_note orelse entry.user.text,
                    .human_prompt = resume_note == null and entry.user.author == .user,
                    .author = author,
                    .peer_tainted = resume_note == null and (author == .peer or (author != .user and agent_frame.isPeerTaintedFrameNoAlloc(entry.user.text))),
                    .images = entry.user.images,
                    .context_origin = .user_turn,
                    .effort_update = entry.execution.effort_update,
                });
                try appendExecutionMemoryChatMessages(alloc, messages, entry.execution);
                if (entry.tool_call) |tool_call| {
                    const assistant_content = try formatInterruptedAssistantToolContent(alloc, entry);
                    const calls = try alloc.alloc(core_types.ToolCall, 1);
                    calls[0] = try core_types.dupeToolCall(alloc, tool_call);
                    try messages.append(alloc, .{ .role = .assistant, .content = assistant_content, .tool_calls = calls });
                    const tool_output = try formatInterruptedToolOutput(alloc, entry);
                    try messages.append(alloc, .{
                        .role = .tool,
                        .content = tool_output,
                        .tool_call_id = tool_call.id,
                        .tool_name = tool_call.name,
                        .tool_result_status = .failure,
                        .tool_result_memory = .{
                            .output_bytes = tool_output.len,
                            .stored_output_bytes = tool_output.len,
                            .truncated = false,
                        },
                    });
                } else if (interrupted_projection == .steering_continuation) {
                    if (entry.assistant) |assistant| {
                        if (assistant.len > 0) {
                            try messages.append(alloc, .{ .role = .assistant, .content = assistant });
                        }
                    }
                } else {
                    const assistant_content = try formatInterruptedAssistantClosedContent(alloc, entry);
                    try messages.append(alloc, .{ .role = .assistant, .content = assistant_content });
                }
                if (interrupted_projection == .steering_continuation) continue;
                const text = try formatInterruptedHistoryContext(alloc, entry);
                errdefer alloc.free(text);
                try messages.append(alloc, .{ .role = .user, .content = text });
            },
        }
    }
}
/// Infers a conversation language tag from text using core's script-counting heuristic.
fn inferConversationLanguage(text: []const u8, fallback: ConversationLanguage) ConversationLanguage {
    const script = language_script.profile(text).script orelse return fallback;
    return switch (script) {
        .japanese => ConversationLanguage.literal("ja"),
        .hangul => ConversationLanguage.literal("ko"),
        .han => ConversationLanguage.literal("und-Hani"),
        .arabic => ConversationLanguage.literal("und-Arab"),
        .hebrew => ConversationLanguage.literal("und-Hebr"),
        .cyrillic => ConversationLanguage.literal("und-Cyrl"),
        .greek => ConversationLanguage.literal("und-Grek"),
        .devanagari => ConversationLanguage.literal("und-Deva"),
        .thai => ConversationLanguage.literal("und-Thai"),
        .latin => ConversationLanguage.literal("und-Latn"),
    };
}

/// The whole turns a provider block kept right after it, and the provider
/// and model that wrote the block: their reasoning from any other provider
/// or model goes as text.
const KeptAfterBlock = struct {
    writer: model_provider.ProviderSelection,
    left: usize,

    /// The block's writer for the next raw turn while it is a kept one.
    fn next(self: *KeptAfterBlock) ?model_provider.ProviderSelection {
        if (self.left == 0) return null;
        self.left -= 1;
        return self.writer;
    }
};

/// What the newest provider block before `start` still keeps from `start` on.
/// A note beside it, as an open that cut among its kept turns adds, is no
/// kept turn, and only the kept turns the open loaded follow it: the block's
/// entry counts them (`session_adapter.restoreFrom`).
fn keptBefore(arena: Allocator, history: []const HistoryTurn, start: usize) !?KeptAfterBlock {
    var index = start;
    var raw: usize = 0;
    var cut = false;
    while (index > 0) {
        index -= 1;
        const entry = switch (history[index]) {
            .compacted_summary => |entry| entry,
            else => {
                raw += 1;
                continue;
            },
        };
        if (!compactor.replacesPriorContext(entry.summary)) {
            cut = true;
            continue;
        }
        const block = (try compactor.providerBlock(arena, entry.summary)) orelse return null;
        // A block whose provider fx cannot name went as text, so it keeps nothing.
        const provider = model_provider.parse(block.provider) orelse return null;
        const kept_turns = if (cut) @min(block.kept_turns, entry.kept_turns) else block.kept_turns;
        return .{ .writer = .{ .provider = provider, .model = block.model }, .left = kept_turns -| raw };
    }
    return null;
}

/// Sends `projected`'s reasoning from any provider and model but `writer`
/// as text: it followed what a block of `writer` replaced, and only `writer`
/// reads that block (ProviderCompaction.tla KeptAfterBlock, whose model
/// stands for the provider and model). The replay is borrowed, so nothing is
/// freed.
fn keepOnlyReplayOf(projected: []core_types.ChatMessage, writer: model_provider.ProviderSelection) void {
    for (projected) |*sent| {
        const replay = sent.provider_replay orelse continue;
        if (!replay.matches(writer)) sent.provider_replay = null;
    }
}

test "only the provider and model that wrote a kept block keep their reasoning after it" {
    const writer: model_provider.ProviderSelection = .{ .provider = .gateway, .model = "shared/model" };
    var messages = [_]core_types.ChatMessage{
        .{ .role = .assistant, .content = "same writer", .provider_replay = .{ .source = writer, .parts_json = "[]" } },
        .{ .role = .assistant, .content = "same model elsewhere", .provider_replay = .{ .source = .{ .provider = .codex, .model = "shared/model" }, .parts_json = "[]" } },
        .{ .role = .assistant, .content = "other model", .provider_replay = .{ .source = .{ .provider = .gateway, .model = "other/model" }, .parts_json = "[]" } },
    };
    keepOnlyReplayOf(&messages, writer);
    try std.testing.expect(messages[0].provider_replay != null);
    try std.testing.expect(messages[1].provider_replay == null);
    try std.testing.expect(messages[2].provider_replay == null);
}

/// Appends a checkpoint as a request sends it. A provider's compaction block
/// goes to the model that wrote it in place of the compacted turns, and any
/// other model gets fx's exact text of them instead
/// (`types.projectProviderReplay`). Otherwise fx's text is a user message.
/// Returns what a provider block kept.
fn appendCompactedSummaryChatMessage(alloc: Allocator, messages: *std.ArrayList(core_types.ChatMessage), summary: []const u8) !?KeptAfterBlock {
    const text = try formatCompactedContinuationMessage(alloc, summary);
    errdefer alloc.free(text);
    const replaces_prior = compactor.replacesPriorContext(summary);
    if (std.mem.find(u8, summary, "\"provider\":{") != null) block: {
        var scratch = std.heap.ArenaAllocator.init(alloc);
        defer scratch.deinit();
        const block = (try compactor.providerBlock(scratch.allocator(), summary)) orelse break :block;
        const provider = model_provider.parse(block.provider) orelse break :block;
        const content = try alloc.dupe(u8, block.text);
        errdefer alloc.free(content);
        const model = try alloc.dupe(u8, block.model);
        errdefer alloc.free(model);
        const parts = try alloc.dupe(u8, block.parts_json);
        errdefer alloc.free(parts);
        try messages.append(alloc, .{
            .role = .assistant,
            .content = content,
            .provider_replay = .{ .source = .{ .provider = provider, .model = model }, .parts_json = parts },
            .replay_fallback = text,
            .context_origin = .handoff,
            .replaces_prior_context = replaces_prior,
        });
        return .{ .writer = .{ .provider = provider, .model = model }, .left = block.kept_turns };
    }
    try messages.append(alloc, .{
        .role = .user,
        .content = text,
        .context_origin = .handoff,
        .replaces_prior_context = replaces_prior,
    });
    return null;
}

pub fn formatCompactedContinuationMessage(alloc: Allocator, summary: []const u8) ![]u8 {
    if (try compactor.modelText(alloc, summary, toolbox.call_name)) |text| return text;
    return alloc.print(
        "{s}{s}\n\n{s}\n{s}",
        .{ compact_continuation_preamble, summary, compact_recent_messages_note, compact_direct_resume_instruction },
    );
}

fn formatInterruptedHistoryContext(alloc: Allocator, entry: InterruptedHistoryTurn) ![]u8 {
    _ = entry;
    return alloc.dupe(u8, interrupted_turn_context);
}

fn formatCompletedToolSummary(alloc: Allocator, names: []const []u8) Allocator.Error![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();

    out.writer.print(
        "Interrupted by user after completing {d} tool call{s}: ",
        .{ names.len, if (names.len == 1) "" else "s" },
    ) catch return error.OutOfMemory;
    for (names, 0..) |name, i| {
        if (i > 0) out.writer.writeAll(", ") catch return error.OutOfMemory;
        out.writer.writeAll(name) catch return error.OutOfMemory;
    }
    out.writer.writeByte('.') catch return error.OutOfMemory;
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

fn formatInterruptedAssistantToolContent(alloc: Allocator, entry: InterruptedHistoryTurn) Allocator.Error!?[]u8 {
    const assistant = entry.assistant;
    const has_assistant = assistant != null and assistant.?.len > 0;
    const has_completed_tools = entry.completed_tool_names.len > 0;
    if (!has_assistant and !has_completed_tools) return null;

    if (!has_completed_tools) return @as(?[]u8, try alloc.dupe(u8, assistant.?));

    const summary = try formatCompletedToolSummary(alloc, entry.completed_tool_names);
    var owns_summary = true;
    errdefer if (owns_summary) alloc.free(summary);
    if (!has_assistant) return @as(?[]u8, summary);

    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    out.writer.print("{s}\n\n{s}", .{ assistant.?, summary }) catch return error.OutOfMemory;
    alloc.free(summary);
    owns_summary = false;
    return @as(?[]u8, out.toOwnedSlice() catch return error.OutOfMemory);
}

fn formatInterruptedAssistantClosedContent(alloc: Allocator, entry: InterruptedHistoryTurn) Allocator.Error![]u8 {
    if (entry.completed_tool_names.len > 0) {
        if (try formatInterruptedAssistantToolContent(alloc, entry)) |text| return text;
    }
    if (entry.assistant) |assistant| {
        if (assistant.len > 0) return formatInterruptedPartialAssistantClosedContent(alloc, assistant);
    }
    return alloc.dupe(u8, interrupted_before_completion_output);
}

fn formatInterruptedPartialAssistantClosedContent(alloc: Allocator, assistant: []const u8) Allocator.Error![]u8 {
    return alloc.print("{s}\n\n{s}", .{ assistant, interrupted_before_completion_output });
}

test "resume-history-to-request conversion preserves user assistant ordering" {
    const alloc = std.testing.allocator;
    var history = try alloc.alloc(HistoryTurn, 2);
    history[0] = try makeAssistantTurn(alloc, "first", "one");
    history[1] = try makeAssistantTurn(alloc, "second", "two");
    defer freeHistoryTurnSlice(alloc, history);
    var messages: std.ArrayList(message.Message) = .empty;
    defer {
        for (messages.items) |*msg| msg.deinit(alloc);
        messages.deinit(alloc);
    }
    try appendHistoryMessages(alloc, &messages, history);
    try std.testing.expectEqual(@as(usize, 4), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("first", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings("one", messages.items[1].content.?.asText());
    try std.testing.expectEqual(.user, messages.items[2].role);
    try std.testing.expectEqualStrings("second", messages.items[2].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[3].role);
    try std.testing.expectEqualStrings("two", messages.items[3].content.?.asText());
}
test "appendHistoryMessages frees owned projection text when append fails" {
    const compact = [_]HistoryTurn{.{ .compacted_summary = .{ .summary = @constCast("summary"), .removed_turn_count = 1, .compaction_count = 1 } }};
    var compact_failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 1 });
    var compact_messages: std.ArrayList(message.Message) = .empty;
    try std.testing.expectError(error.OutOfMemory, appendHistoryMessages(compact_failing.allocator(), &compact_messages, &compact));
}
test "conversation-language inference matches script signals" {
    try std.testing.expectEqual(ConversationLanguage.literal("und-Latn"), inferConversationLanguage("puoi aprire la landing page", ConversationLanguage.default()));
    try std.testing.expectEqual(ConversationLanguage.literal("ja"), inferConversationLanguage("ランディングページを開いて", ConversationLanguage.default()));
    try std.testing.expectEqual(ConversationLanguage.literal("und-Arab"), inferConversationLanguage("افتح الصفحة الرئيسية", ConversationLanguage.default()));
    try std.testing.expectEqual(ConversationLanguage.literal("und-Latn"), inferConversationLanguage("12345 !!!", ConversationLanguage.literal("und-Latn")));
}
test "history projection keeps system role only for leading summaries" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const history = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("leading summary"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("old request " ++ text_utils.repeat("u", 800)) },
            .assistant = @constCast("old answer " ++ text_utils.repeat("a", 800)),
        } },
        .{ .compacted_summary = .{
            .summary = @constCast("nonleading summary marker"),
            .removed_turn_count = 1,
            .compaction_count = 2,
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("interrupt me") },
            .assistant = @constCast("partial answer"),
        } },
    };

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 7), messages.items.len);
    try std.testing.expectEqual(messages.items.len, chat_messages.items.len);
    for (messages.items, chat_messages.items) |projected, chat| {
        try std.testing.expectEqualStrings(@tagName(projected.role), @tagName(chat.role));
        try std.testing.expectEqualStrings(projected.content.?.asText(), chat.content.?);
    }
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqual(.user, messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, messages.items[3].content.?.asText(), "nonleading summary marker") != null);
    try std.testing.expectEqual(.user, messages.items[6].role);
    try std.testing.expect(std.mem.find(u8, messages.items[6].content.?.asText(), "<turn_aborted>") != null);
}

test "resume history projects steering before the final assistant" {
    const alloc = std.testing.allocator;
    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast("use file B instead"), .after_tool_step_count = 0 },
        .{ .text = @constCast("keep the result concise"), .after_tool_step_count = 0 },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("modify file A") },
        .assistant = @constCast("updated file B"),
        .execution = .{ .steering = steering[0..] },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 4), messages.items.len);
    try std.testing.expectEqual(messages.items.len, chat_messages.items.len);
    const expected_roles = [_]message.Role{ .user, .user, .user, .assistant };
    const expected_text = [_][]const u8{
        "modify file A",
        "use file B instead",
        "keep the result concise",
        "updated file B",
    };
    for (messages.items, chat_messages.items, expected_roles, expected_text) |projected, chat, role, text| {
        try std.testing.expectEqual(role, projected.role);
        try std.testing.expectEqualStrings(@tagName(role), @tagName(chat.role));
        try std.testing.expectEqualStrings(text, projected.content.?.asText());
        try std.testing.expectEqualStrings(text, chat.content.?);
    }
}

test "resume history preserves steering between tool episodes" {
    const alloc = std.testing.allocator;
    var first_calls = [_]ToolCall{.{
        .id = "call_first",
        .name = "read_file",
        .arguments_json = "{\"path\":\"first\"}",
    }};
    var first_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_first"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("first result"),
        .output_bytes = "first result".len,
        .stored_output_bytes = "first result".len,
    }};
    var second_calls = [_]ToolCall{.{
        .id = "call_second",
        .name = "read_file",
        .arguments_json = "{\"path\":\"second\"}",
    }};
    var second_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_second"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("second result"),
        .output_bytes = "second result".len,
        .stored_output_bytes = "second result".len,
    }};
    var steps = [_]ToolExecutionStep{
        .{ .tool_calls = &first_calls, .tool_results = &first_results },
        .{ .tool_calls = &second_calls, .tool_results = &second_results },
    };
    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast("after first"), .after_tool_step_count = 1 },
        .{ .text = @constCast("after second"), .after_tool_step_count = 2 },
    };
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("run both") },
        .assistant = @constCast("finished"),
        .execution = .{
            .tool_steps = &steps,
            .steering = &steering,
        },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 8), messages.items.len);
    const expected_roles = [_]message.Role{
        .user,
        .assistant,
        .tool,
        .user,
        .assistant,
        .tool,
        .user,
        .assistant,
    };
    for (messages.items, expected_roles) |projected, role| {
        try std.testing.expectEqual(role, projected.role);
    }
    try std.testing.expectEqualStrings("after first", messages.items[3].content.?.asText());
    try std.testing.expectEqualStrings("after second", messages.items[6].content.?.asText());
}

test "resume history keeps context notes between tool episodes and before steering (D93)" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var first_calls = [_]ToolCall{.{ .id = "call_first", .name = "read_file", .arguments_json = "{\"path\":\"first\"}" }};
    var first_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_first"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("first result"),
        .output_bytes = "first result".len,
        .stored_output_bytes = "first result".len,
    }};
    var second_calls = [_]ToolCall{.{ .id = "call_second", .name = "read_file", .arguments_json = "{\"path\":\"second\"}" }};
    var second_results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_second"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("second result"),
        .output_bytes = "second result".len,
        .stored_output_bytes = "second result".len,
    }};
    var steps = [_]ToolExecutionStep{
        .{ .tool_calls = &first_calls, .tool_results = &first_results },
        .{ .tool_calls = &second_calls, .tool_results = &second_results },
    };
    var steering = [_]core_types.PersistedSteering{
        .{ .text = @constCast("after first"), .after_tool_step_count = 1 },
        .{ .text = @constCast("after second"), .after_tool_step_count = 2 },
    };
    var notes = [_]core_types.PersistedContextNote{
        .{ .text = @constCast("note after first"), .after_tool_step_count = 1 },
        .{ .text = @constCast("note after second"), .after_tool_step_count = 2 },
    };
    var files = [_]core_types.FileEvidence{.{
        .path = @constCast("first"),
        .tool_call_id = @constCast("call_first"),
        .tool_name = @constCast("read_file"),
        .action = .read,
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("run both") },
        .assistant = @constCast("finished"),
        .execution = .{
            .tool_steps = &steps,
            .files = &files,
            .steering = &steering,
            .context_notes = &notes,
        },
    } }};

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena, &messages, &history);
    const expected = [_]struct { core_types.ChatRole, ?[]const u8 }{
        .{ .user, "run both" },
        .{ .assistant, null },
        .{ .tool, "first result" },
        .{ .system, "note after first" },
        .{ .user, "after first" },
        .{ .assistant, null },
        .{ .tool, "second result" },
        .{ .system, "note after second" },
        .{ .user, "after second" },
        .{ .assistant, "finished" },
    };
    // The saved file list adds no message: the turn never sent one, and a
    // message it never sent would change what came before its reply.
    try std.testing.expectEqual(expected.len, messages.items.len);
    for (expected, messages.items) |want, got| {
        try std.testing.expectEqual(want[0], got.role);
        try std.testing.expectEqual(want[0] == .system, got.context_note);
        if (want[1]) |text| try std.testing.expectEqualStrings(text, got.content.?);
    }
}

test "resume projection replays assistant tool execution memory before final answer" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file contents"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("I'll read it."),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/main.zig"),
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .success,
        .model_view_covers_full_file = true,
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("inspect main") },
        .assistant = @constCast("main wires the app"),
        .execution = .{ .tool_steps = steps[0..], .files = files[0..] },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    // The final answer directly follows the last tool result, as the turn
    // sent them; the saved file list adds nothing between.
    try std.testing.expectEqual(@as(usize, 4), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings("call_read", messages.items[1].tool_calls[0].id);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expectEqualStrings("file contents", messages.items[2].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[3].role);
    try std.testing.expectEqualStrings("main wires the app", messages.items[3].content.?.asText());
}

test "resume projections omit empty terminal assistant after completed execution" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_read",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/main.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_read"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("file contents"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("inspect main") },
        .assistant = @constCast(""),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);
    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings("call_read", messages.items[1].tool_calls[0].id);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expectEqualStrings("file contents", messages.items[2].content.?.asText());

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 3), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expectEqualStrings("call_read", chat_messages.items[1].tool_calls[0].id);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqualStrings("file contents", chat_messages.items[2].content.?);
}

test "resume projections place permission feedback after its tool result" {
    const alloc = std.testing.allocator;
    var feedback = [_][]u8{@constCast("read it after writing")};
    var calls = [_]ToolCall{.{
        .id = "call_feedback",
        .name = "write_file",
        .arguments_json = "{\"path\":\"note.txt\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_feedback"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("wrote note.txt"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .permission_feedback = feedback[0..],
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("write a note") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);
    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expectEqual(.user, messages.items[3].role);
    try std.testing.expectEqualStrings(
        "read it after writing",
        messages.items[3].content.?.asText(),
    );
    try std.testing.expectEqual(.assistant, messages.items[4].role);

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 5), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[3].role);
    try std.testing.expectEqualStrings("read it after writing", chat_messages.items[3].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[4].role);
}

test "resume projections group two tool results before their feedback" {
    const alloc = std.testing.allocator;
    var first_feedback = [_][]u8{@constCast("first command feedback marker")};
    var second_feedback = [_][]u8{@constCast("second command feedback marker")};
    var calls = [_]ToolCall{
        .{ .id = "call_first", .name = "run_command", .arguments_json = "{\"command\":\"printf first\"}" },
        .{ .id = "call_second", .name = "run_command", .arguments_json = "{\"command\":\"printf second\"}" },
    };
    var results = [_]PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_first"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("first command completed"),
            .output_bytes = 23,
            .stored_output_bytes = 23,
            .permission_feedback = first_feedback[0..],
        },
        .{
            .tool_call_id = @constCast("call_second"),
            .tool_name = @constCast("run_command"),
            .status = .success,
            .output = @constCast("second command completed"),
            .output_bytes = 24,
            .stored_output_bytes = 24,
            .permission_feedback = second_feedback[0..],
        },
    };
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("run both commands") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = steps[0..] },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);
    try std.testing.expectEqual(@as(usize, 7), messages.items.len);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expectEqual(.tool, messages.items[3].role);
    try std.testing.expectEqual(.user, messages.items[4].role);
    try std.testing.expectEqual(.user, messages.items[5].role);

    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(alloc);
    try appendHistoryChatMessages(alloc, &chat_messages, &history);
    try std.testing.expectEqual(@as(usize, 7), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[3].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[4].role);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[5].role);
}

test "active context snapshot preserves large result handles exactly" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 2 };
    defer runtime.deinit(alloc);

    var calls = [_]ToolCall{.{
        .id = "call_large",
        .name = "run_command",
        .arguments_json = "{\"command\":\"large\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_large"),
        .tool_name = @constCast("run_command"),
        .status = .success,
        .output = @constCast("<tool_result_preview handle=\"result-call_large-abc.txt\">important preview</tool_result_preview>"),
        .output_bytes = 70_000,
        .stored_output_bytes = 70_000,
        .truncated = true,
        .provider_native = false,
        .created_at_ms = 1,
        .output_handle = @constCast("result-call_large-abc.txt"),
        .preview = @constCast("important preview"),
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const old_turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("old") },
        .assistant = @constCast("old answer"),
        .execution = .{ .tool_steps = steps[0..] },
    } };
    try runtime.appendHistoryEntry(alloc, old_turn);
    try runtime.appendAssistantHistoryTurn(alloc, "middle", "middle answer");
    try runtime.appendAssistantHistoryTurn(alloc, "latest", "latest answer");

    try std.testing.expectEqual(@as(usize, 3), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "call_large",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "result-call_large-abc.txt",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );

    const context = try runtime.snapshotContextHistory(alloc);
    defer freeHistoryTurnSlice(alloc, context);
    try std.testing.expectEqual(@as(usize, 3), context.len);
    try std.testing.expectEqual(HistoryTurn.assistant, std.meta.activeTag(context[0]));
    try std.testing.expectEqualStrings(
        "result-call_large-abc.txt",
        context[0].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );
    try std.testing.expectEqualStrings(
        "important preview",
        context[0].assistant.execution.tool_steps[0].tool_results[0].preview.?,
    );
}

test "interrupted history projects marker and aborted tool result" {
    const alloc = std.testing.allocator;
    const replay_sentinel = "PRESENTATION_REPLAY_SENTINEL.bin";
    const artifact_sentinel = "PRESENTATION_ARTIFACT_SENTINEL.log";
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("run a command") },
        .tool_call = .{
            .id = "call-command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"slow\"}",
        },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = replay_sentinel,
                .framed_bytes = 42,
            } },
            .command_artifact_handle = artifact_sentinel,
        },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 4), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("run a command", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expect(messages.items[1].content == null);
    try std.testing.expectEqual(@as(usize, 1), messages.items[1].tool_calls.len);
    try std.testing.expectEqualStrings("call-command", messages.items[1].tool_calls[0].id);
    try std.testing.expectEqualStrings("run_command", messages.items[1].tool_calls[0].name);
    try std.testing.expectEqual(.tool, messages.items[2].role);
    try std.testing.expect(
        std.mem.find(u8, messages.items[2].content.?.asText(), aborted_tool_output) != null,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, messages.items[2].content.?.asText(), replay_sentinel),
    );
    try std.testing.expectEqualStrings("call-command", messages.items[2].tool_call_id.?);
    try std.testing.expectEqual(.user, messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, messages.items[3].content.?.asText(), "<turn_aborted>") != null);
    try std.testing.expect(std.mem.find(u8, messages.items[3].content.?.asText(), "Do not continue") != null);
    for (messages.items) |entry| {
        if (entry.content) |content| {
            try std.testing.expect(std.mem.find(u8, content.asText(), artifact_sentinel) == null);
        }
    }

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 4), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expect(chat_messages.items[1].content == null);
    try std.testing.expectEqualStrings("run_command", chat_messages.items[1].tool_calls[0].name);
    try std.testing.expectEqual(core_types.ChatRole.tool, chat_messages.items[2].role);
    try std.testing.expect(
        std.mem.find(u8, chat_messages.items[2].content.?, aborted_tool_output) != null,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        std.mem.count(u8, chat_messages.items[2].content.?, replay_sentinel),
    );
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[3].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[3].content.?, "<turn_aborted>") != null);
    for (chat_messages.items) |entry| {
        if (entry.content) |content| {
            try std.testing.expect(std.mem.find(u8, content, artifact_sentinel) == null);
        }
    }
}

test "interrupted tool diagnostics remain complete for compaction" {
    const replay_handle = "cancelled-output.bin";
    const oversized_handle = text_utils.repeat("h", 129);
    const presentations = [_]?CancelledCommandPresentation{
        null,
        .{},
        .{ .output_replay = .unavailable },
        .{ .output_replay = .{ .available = .{ .handle = replay_handle, .framed_bytes = 42 } } },
        .{ .output_replay = .{ .available = .{ .handle = oversized_handle, .framed_bytes = 42 } } },
    };
    for (presentations, 0..) |presentation, index| {
        for ([_]InterruptedTerminalReason{ .cancelled, .failed }) |reason| {
            for ([_]InterruptedChatProjection{ .closed, .steering_continuation }) |projection| {
                var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
                defer arena_state.deinit();
                const alloc = arena_state.allocator();
                const history = [_]HistoryTurn{.{ .interrupted = .{
                    .user = .{ .text = @constCast("Stop the current tool.") },
                    .tool_call = .{ .id = "cancelled-call", .name = "subagent", .arguments_json = "{}" },
                    .cancelled_command = presentation,
                    .terminal_reason = reason,
                } }};
                var messages: std.ArrayList(core_types.ChatMessage) = .empty;
                try appendHistoryChatMessagesImpl(alloc, &messages, &history, projection);
                // Compaction saves this diagnostic as the tool's output; it must
                // say the tool did not complete.
                const result = messages.items[2];
                try std.testing.expectEqual(.failure, result.tool_result_status.?);
                try std.testing.expectEqualStrings("cancelled-call", result.tool_call_id.?);
                try std.testing.expect(std.mem.startsWith(u8, result.content.?, aborted_tool_output));
                try std.testing.expectEqual(@as(usize, if (index == 3) 1 else 0), std.mem.count(u8, result.content.?, replay_handle));
                try std.testing.expect(std.mem.find(u8, result.content.?, oversized_handle) == null);
                try std.testing.expectEqual(reason, history[0].interrupted.terminal_reason);
            }
        }
    }
}

test "no-output interrupted history projects synthetic assistant before marker" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("create test.md with 200 lines") },
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("create test.md with 200 lines", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings(interrupted_before_completion_output, messages.items[1].content.?.asText());
    try std.testing.expectEqual(.user, messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "<turn_aborted>") != null);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "user interrupted") == null);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "Do not continue this request unless") != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 3), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqualStrings("create test.md with 200 lines", chat_messages.items[0].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expectEqualStrings(interrupted_before_completion_output, chat_messages.items[1].content.?);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[2].content.?, "<turn_aborted>") != null);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[2].content.?, "user interrupted") == null);
}

test "a steering handoff preserves partial text but only a real cancel closes the task" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .interrupted = .{ .user = .{ .text = @constCast("start") }, .steering_handoff = true } },
        .{ .interrupted = .{ .user = .{ .text = @constCast("redirect") }, .assistant = @constCast("partial"), .steering_handoff = true } },
        .{ .interrupted = .{ .user = .{ .text = @constCast("stop") } } },
    };
    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var chat: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena.allocator(), &chat, &history);
    const expected = [_][]const u8{ "start", "redirect", "partial", "stop", interrupted_before_completion_output, interrupted_turn_context };
    try std.testing.expectEqual(expected.len, messages.items.len);
    try std.testing.expectEqual(expected.len, chat.items.len);
    for (expected, messages.items, chat.items) |text, item, sent| {
        try std.testing.expectEqualStrings(text, item.content.?.asText());
        try std.testing.expectEqualStrings(text, sent.content.?);
    }
}

// A handoff with no partial reply saves an empty assistant text, which never
// becomes an assistant message that the model's request did not have.
test "a steering handoff with an empty partial reply adds no assistant message" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .interrupted = .{ .user = .{ .text = @constCast("start") }, .assistant = @constCast(""), .steering_handoff = true } },
        .{ .interrupted = .{ .user = .{ .text = @constCast("next") } } },
    };
    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var chat: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendHistoryChatMessages(arena.allocator(), &chat, &history);
    const expected = [_][]const u8{ "start", "next", interrupted_before_completion_output, interrupted_turn_context };
    try std.testing.expectEqual(expected.len, messages.items.len);
    try std.testing.expectEqual(expected.len, chat.items.len);
    for (expected, messages.items, chat.items) |text, item, sent| {
        try std.testing.expectEqualStrings(text, item.content.?.asText());
        try std.testing.expectEqualStrings(text, sent.content.?);
    }
}

test "steering continuation omits only the trailing interrupted closure" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("older interrupted request") },
            .assistant = @constCast("older partial"),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("active request") },
            .assistant = @constCast("active partial"),
        } },
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);

    try appendSteeringActiveContextHistoryChatMessages(
        arena,
        &messages,
        &history,
        0,
    );

    try std.testing.expectEqual(@as(usize, 5), messages.items.len);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?, "<turn_aborted>") != null);
    try std.testing.expectEqual(core_types.ChatRole.user, messages.items[3].role);
    try std.testing.expectEqualStrings("active request", messages.items[3].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, messages.items[4].role);
    try std.testing.expectEqualStrings("active partial", messages.items[4].content.?);
    try std.testing.expect(std.mem.find(u8, messages.items[4].content.?, interrupted_before_completion_output) == null);
}

test "partial-text interrupted history projects partial assistant with closure before marker" {
    const alloc = std.testing.allocator;
    const expected_assistant =
        "Once there was a partial answer.\n\n" ++
        interrupted_before_completion_output;
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("tell me a story") },
        .assistant = @constCast("Once there was a partial answer."),
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("tell me a story", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings(expected_assistant, messages.items[1].content.?.asText());
    try std.testing.expectEqual(.user, messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "<turn_aborted>") != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 3), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqualStrings("tell me a story", chat_messages.items[0].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expectEqualStrings(expected_assistant, chat_messages.items[1].content.?);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[2].content.?, "<turn_aborted>") != null);
}

test "completed-tool interrupted history projects summary before marker" {
    const alloc = std.testing.allocator;
    var completed_tool_names = [_][]u8{ @constCast("glob_files"), @constCast("glob_files") };
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("use all ur tools 1 by 1 - I need u to test them") },
        .completed_tool_names = completed_tool_names[0..],
    } }};

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 3), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("use all ur tools 1 by 1 - I need u to test them", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings("Interrupted by user after completing 2 tool calls: glob_files, glob_files.", messages.items[1].content.?.asText());
    try std.testing.expectEqual(.user, messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "<turn_aborted>") != null);

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var chat_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer chat_messages.deinit(arena);
    try appendHistoryChatMessages(arena, &chat_messages, &history);

    try std.testing.expectEqual(@as(usize, 3), chat_messages.items.len);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[0].role);
    try std.testing.expectEqualStrings("use all ur tools 1 by 1 - I need u to test them", chat_messages.items[0].content.?);
    try std.testing.expectEqual(core_types.ChatRole.assistant, chat_messages.items[1].role);
    try std.testing.expectEqualStrings("Interrupted by user after completing 2 tool calls: glob_files, glob_files.", chat_messages.items[1].content.?);
    try std.testing.expectEqual(core_types.ChatRole.user, chat_messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, chat_messages.items[2].content.?, "<turn_aborted>") != null);
}

test "two interrupted text turns project in order with partial assistant text" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .interrupted = .{
            .user = .{ .text = @constCast("tell me a story in 200 words") },
            .assistant = @constCast("Once there was a quiet signal in the woods."),
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("go on") },
            .assistant = @constCast("The signal crossed the valley and found a door."),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("go on") },
            .assistant = @constCast("The door opened, and the story ended in daylight."),
        } },
    };

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, &history);

    try std.testing.expectEqual(@as(usize, 8), messages.items.len);
    try std.testing.expectEqual(.user, messages.items[0].role);
    try std.testing.expectEqualStrings("tell me a story in 200 words", messages.items[0].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[1].role);
    try std.testing.expectEqualStrings(
        "Once there was a quiet signal in the woods.\n\n" ++ interrupted_before_completion_output,
        messages.items[1].content.?.asText(),
    );
    try std.testing.expectEqual(.user, messages.items[2].role);
    try std.testing.expect(std.mem.find(u8, messages.items[2].content.?.asText(), "<turn_aborted>") != null);
    try std.testing.expectEqual(.user, messages.items[3].role);
    try std.testing.expectEqualStrings("go on", messages.items[3].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[4].role);
    try std.testing.expectEqualStrings(
        "The signal crossed the valley and found a door.\n\n" ++ interrupted_before_completion_output,
        messages.items[4].content.?.asText(),
    );
    try std.testing.expectEqual(.user, messages.items[5].role);
    try std.testing.expect(std.mem.find(u8, messages.items[5].content.?.asText(), "<turn_aborted>") != null);
    try std.testing.expectEqual(.user, messages.items[6].role);
    try std.testing.expectEqualStrings("go on", messages.items[6].content.?.asText());
    try std.testing.expectEqual(.assistant, messages.items[7].role);
    try std.testing.expectEqualStrings("The door opened, and the story ended in daylight.", messages.items[7].content.?.asText());

    var joined = std.ArrayList(u8).empty;
    defer joined.deinit(alloc);
    for (messages.items) |msg| {
        if (msg.content) |content| try joined.appendSlice(alloc, content.asText());
    }
    try std.testing.expect(std.mem.find(u8, joined.items, "storygo ongo on") == null);
    try std.testing.expect(std.mem.find(u8, joined.items, "tell me a story in 200 wordsgo on") == null);
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, joined.items, interrupted_before_completion_output));
}

test "SessionRuntime.restore replaces history, updates language, and preserves exact deep copies" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 2 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "old", "old reply");

    var restore_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "one", "reply one"),
        try makeAssistantTurn(alloc, "two", "reply two"),
        try makeAssistantTurn(alloc, "three", "reply three"),
    };
    defer {
        for (&restore_history) |turn| freeHistoryTurn(alloc, turn);
    }

    try runtime.restore(alloc, ConversationLanguage.literal("es"), &restore_history);

    try std.testing.expectEqual(ConversationLanguage.literal("es"), runtime.languageSnapshot());
    try std.testing.expectEqual(@as(usize, 3), runtime.historyLen());
    try std.testing.expectEqualStrings("one", runtime.agent.history.items[0].assistant.user.text);
    try std.testing.expectEqualStrings("reply one", runtime.agent.history.items[0].assistant.assistant);
    try std.testing.expectEqualStrings("three", runtime.agent.history.items[2].assistant.user.text);
    try std.testing.expectEqualStrings("reply three", runtime.agent.history.items[2].assistant.assistant);
    try std.testing.expect(runtime.agent.history.items[0].assistant.user.text.ptr != restore_history[0].assistant.user.text.ptr);
    try std.testing.expect(runtime.agent.history.items[2].assistant.assistant.ptr != restore_history[2].assistant.assistant.ptr);
}

test "collectReferencedShellIds extracts raw and escaped envelopes from restored history" {
    const alloc = std.testing.allocator;

    var replay_turn = try makeAssistantTurn(alloc, "restart the server", "starting it");
    replay_turn.assistant.provider_replay = .{
        .source = .{ .provider = .gateway, .model = try alloc.dupe(u8, "test") },
        .parts_json = try alloc.dupe(
            u8,
            "[{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":\\\"shell-3\\\",\\\"state\\\":\\\"running\\\"}\"}," ++
                "{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":\\\"shell-3\\\"}\"}," ++
                "{\"type\":\"tool_result\",\"content\":\"{\\\"session_id\\\":null}\"}]",
        ),
    };
    const tool_turn: HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = try alloc.dupe(u8, "stop it") },
        .tool_call = .{
            .id = try alloc.dupe(u8, "call-1"),
            .name = try alloc.dupe(u8, "shell"),
            .arguments_json = try alloc.dupe(u8, "{\"action\":\"stop\",\"session_id\":\"shell-7\"}"),
            .provider_result = try alloc.dupe(u8, "{\"session_id\":\"shell-X9ab_cd-12\",\"state\":\"running\"}"),
        },
    } };
    const summary_turn: HistoryTurn = .{ .compacted_summary = .{
        .summary = try alloc.dupe(u8, "prose mentioning shell-9 without an envelope"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } };
    const history = [_]HistoryTurn{ replay_turn, tool_turn, summary_turn };
    defer {
        for (history) |turn| freeHistoryTurn(alloc, turn);
    }

    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, &history, &ids);

    try std.testing.expectEqual(@as(usize, 3), ids.items.len);
    try std.testing.expectEqualStrings("shell-3", ids.items[0]);
    try std.testing.expectEqualStrings("shell-7", ids.items[1]);
    try std.testing.expectEqualStrings("shell-X9ab_cd-12", ids.items[2]);
}

test "collectReferencedShellIds scans persisted tool step previews" {
    const alloc = std.testing.allocator;
    var turn = try makeAssistantTurn(alloc, "check the watcher", "still running");
    defer freeHistoryTurn(alloc, turn);

    const envelope = "{\"session_id\":\"shell-4\",\"state\":\"running\"}";
    const results = try alloc.alloc(core_types.PersistedToolResult, 1);
    results[0] = .{
        .tool_call_id = try alloc.dupe(u8, "call-1"),
        .tool_name = try alloc.dupe(u8, "shell"),
        .status = .success,
        .output = try alloc.dupe(u8, envelope),
        .output_bytes = envelope.len,
        .stored_output_bytes = envelope.len,
        .preview = try alloc.dupe(u8, envelope),
    };
    const steps = try alloc.alloc(core_types.ToolExecutionStep, 1);
    steps[0] = .{ .tool_results = results };
    turn.assistant.execution = .{ .tool_steps = steps };

    const history = [_]HistoryTurn{turn};
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, &history, &ids);

    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqualStrings("shell-4", ids.items[0]);
}

test "collectReferencedShellIds scans inline tool outputs without previews" {
    const alloc = std.testing.allocator;
    var turn = try makeAssistantTurn(alloc, "start the server", "running");
    defer freeHistoryTurn(alloc, turn);

    const envelope = "{\"session_id\":\"shell-11\",\"state\":\"running\"}";
    const results = try alloc.alloc(core_types.PersistedToolResult, 1);
    results[0] = .{
        .tool_call_id = try alloc.dupe(u8, "call-1"),
        .tool_name = try alloc.dupe(u8, "shell"),
        .status = .success,
        .output = try alloc.dupe(u8, envelope),
        .output_bytes = envelope.len,
        .stored_output_bytes = envelope.len,
    };
    const steps = try alloc.alloc(core_types.ToolExecutionStep, 1);
    steps[0] = .{ .tool_results = results };
    turn.assistant.execution = .{ .tool_steps = steps };

    const history = [_]HistoryTurn{turn};
    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, &history, &ids);

    try std.testing.expectEqual(@as(usize, 1), ids.items.len);
    try std.testing.expectEqualStrings("shell-11", ids.items[0]);
}

test "collectReferencedShellIds yields nothing for shell-free history" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{try makeAssistantTurn(alloc, "hello", "hi")};
    defer {
        for (history) |turn| freeHistoryTurn(alloc, turn);
    }

    var ids: std.ArrayList([]const u8) = .empty;
    defer ids.deinit(alloc);
    try collectReferencedShellIds(alloc, &history, &ids);

    try std.testing.expectEqual(@as(usize, 0), ids.items.len);
}

test "SessionRuntime restore and reset clear stale shell handle state" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 2 };
    defer runtime.deinit(alloc);

    runtime.has_stale_shell_handles = true;

    const restore_history = [_]HistoryTurn{try makeAssistantTurn(alloc, "one", "reply one")};
    defer {
        for (restore_history) |turn| freeHistoryTurn(alloc, turn);
    }
    try runtime.restore(alloc, ConversationLanguage.literal("en"), &restore_history);
    try std.testing.expect(!runtime.has_stale_shell_handles);

    runtime.has_stale_shell_handles = true;
    runtime.reset(alloc);
    try std.testing.expect(!runtime.has_stale_shell_handles);

    // The first prompt after a resume takes the flag; later prompts do not.
    runtime.has_stale_shell_handles = true;
    try std.testing.expect(runtime.takeStaleShellHandles());
    try std.testing.expect(!runtime.takeStaleShellHandles());
    try std.testing.expect(!runtime.has_stale_shell_handles);

    // A prompt dropped before its turn ran gives the note to the next one.
    runtime.returnStaleShellHandles(7);
    try std.testing.expect(runtime.takeStaleShellHandles());
    try std.testing.expect(!runtime.has_stale_shell_handles);
}

test "SessionRuntime.restore may retain earlier restored turns after later append failure" {
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 3 });
    const alloc = failing.allocator();
    var runtime: SessionRuntime = .{ .max_history_turns = 0 };
    defer runtime.deinit(alloc);

    const restore_history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("first") },
            .assistant = @constCast("one"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("second") },
            .assistant = @constCast("two"),
        } },
    };

    try std.testing.expectError(error.OutOfMemory, runtime.restore(alloc, ConversationLanguage.literal("fr"), &restore_history));
    try std.testing.expectEqual(ConversationLanguage.literal("fr"), runtime.languageSnapshot());
    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    try std.testing.expectEqualStrings("first", runtime.agent.history.items[0].assistant.user.text);
}

test "SessionRuntime history keeps a cut turn as the model sees it, without the whole turn only the log saves (D87)" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 0 };
    defer runtime.deinit(alloc);
    var kept = [_]core_types.ToolExecutionStep{.{ .assistant = @constCast("kept step") }};
    var whole = [_]core_types.ToolExecutionStep{ .{ .assistant = @constCast("folded step") }, .{ .assistant = @constCast("kept step") } };
    try runtime.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("two steps") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &kept },
        .saved_execution = .{ .tool_steps = &whole },
    } });
    const entry = runtime.agent.history.items[0].assistant;
    try std.testing.expectEqual(@as(usize, 1), entry.execution.tool_steps.len);
    try std.testing.expect(entry.saved_execution == null);
}

test "SessionRuntime.reset clears history and restores default language" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "hola", "que tal");
    runtime.setConversationLanguageFromUserMessage("ランディングページを開いて");
    try std.testing.expectEqual(ConversationLanguage.literal("ja"), runtime.languageSnapshot());

    runtime.reset(alloc);

    try std.testing.expectEqual(@as(usize, 0), runtime.historyLen());
    try std.testing.expectEqual(ConversationLanguage.default(), runtime.languageSnapshot());
}

test "SessionRuntime deduplicates context notices until facts change or the session resets" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try std.testing.expect(try runtime.claimContextNotice(alloc, "observed=20 effective=10"));
    try std.testing.expect(!try runtime.claimContextNotice(alloc, "observed=20 effective=10"));
    try std.testing.expect(try runtime.claimContextNotice(alloc, "observed=21 effective=10"));
    try std.testing.expect(try runtime.claimContextNotice(alloc, "observed=21 effective=11"));
    runtime.clearContextNotices();
    try std.testing.expect(try runtime.claimContextNotice(alloc, "observed=20 effective=10"));
}

test "SessionRuntime.restore marks the served-model notices its saved model calls showed" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    var answered = [_]core_types.ModelCallRecord{.{ .at_ms = 1, .elapsed_ms = 1, .provider = "local", .model = "gpt-4o", .served_model = "llama3" }};
    var interrupted = [_]core_types.ModelCallRecord{.{ .at_ms = 2, .elapsed_ms = 1, .provider = "local", .model = "gpt-4o", .served_model = "qwen3" }};
    var cut_out = [_]core_types.ModelCallRecord{.{ .at_ms = 3, .elapsed_ms = 1, .provider = "local", .model = "gpt-4o", .served_model = "mistral" }};
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("first") },
            .assistant = @constCast("answer"),
            .execution = .{ .model_calls = &answered },
            .saved_execution = .{ .model_calls = &cut_out },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("second") },
            .execution = .{ .model_calls = &interrupted },
        } },
    };
    try runtime.restore(alloc, ConversationLanguage.default(), &history);

    for ([_][]const u8{ "llama3", "qwen3", "mistral" }) |served| {
        const shown = try served_model.notice(alloc, "gpt-4o", served);
        defer alloc.free(shown);
        try std.testing.expect(!try runtime.claimContextNotice(alloc, shown));
    }
    const other = try served_model.notice(alloc, "gpt-4o", "phi4");
    defer alloc.free(other);
    try std.testing.expect(try runtime.claimContextNotice(alloc, other));
}

test "SessionRuntime.clearHistory empties owned turns and keeps runtime reusable" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "first", "one");
    try runtime.appendAssistantHistoryTurn(alloc, "second", "two");

    runtime.clearHistory(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.historyLen());

    try runtime.appendAssistantHistoryTurn(alloc, "third", "three");
    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    var buffer: [3][]const u8 = undefined;
    const replies = runtime.copyReplies(&buffer);
    try std.testing.expectEqual(@as(usize, 1), replies.len);
    try std.testing.expectEqualStrings("three", replies[0]);
}

test "SessionRuntime appends every canonical history turn without compaction" {
    const alloc = std.testing.allocator;
    var runtime = SessionRuntime{ .max_history_turns = 2 };
    defer runtime.deinit(alloc);

    const first = try makeAssistantTurn(alloc, "one", "first");
    defer freeHistoryTurn(alloc, first);
    try runtime.appendHistoryEntry(alloc, first);

    const second = try makeAssistantTurn(alloc, "two", "second");
    defer freeHistoryTurn(alloc, second);
    try runtime.appendHistoryEntry(alloc, second);

    const third = try makeAssistantTurn(alloc, "three", "third");
    defer freeHistoryTurn(alloc, third);
    try runtime.appendHistoryEntry(alloc, third);
    try std.testing.expectEqual(@as(usize, 3), runtime.historyLen());
}

test "compacted Unicode history remains conversational context" {
    const alloc = std.testing.allocator;
    const context = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast(text_utils.repeat("a", 155) ++ "★"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("preserved user") },
            .assistant = @constCast("preserved reply"),
        } },
    };

    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer messages.deinit(arena);
    try appendHistoryChatMessages(arena, &messages, &context);
    try messages.append(arena, .{ .role = .user, .content = "current user" });

    try std.testing.expectEqual(core_types.ChatRole.user, messages.items[0].role);
    try std.testing.expect(messages.items[0].content != null);
    try std.testing.expect(std.unicode.utf8ValidateSlice(messages.items[0].content.?));
    try std.testing.expectEqualStrings("preserved user", messages.items[1].content.?);
}

test "SessionRuntime context snapshot preserves the active history exactly" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 4 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "one", "reply one");
    try runtime.appendAssistantHistoryTurn(alloc, "two", "reply two");
    try runtime.appendAssistantHistoryTurn(alloc, "three", "reply three");
    try runtime.appendAssistantHistoryTurn(alloc, "four", "reply four");
    try runtime.appendAssistantHistoryTurn(alloc, "five", "reply five");

    try std.testing.expectEqual(@as(usize, 5), runtime.historyLen());
    try std.testing.expectEqualStrings("one", runtime.agent.history.items[0].assistant.user.text);
    try std.testing.expectEqualStrings("five", runtime.agent.history.items[4].assistant.user.text);
    var buffer: [3][]const u8 = undefined;
    try std.testing.expectEqualStrings("reply five", runtime.copyReplies(&buffer)[0]);

    const context = try runtime.snapshotContextHistory(alloc);
    defer freeHistoryTurnSlice(alloc, context);
    try std.testing.expectEqual(@as(usize, 5), context.len);
    try std.testing.expectEqualStrings("one", context[0].assistant.user.text);
    try std.testing.expectEqualStrings("three", context[2].assistant.user.text);
    try std.testing.expectEqualStrings("five", context[4].assistant.user.text);
}

test "accepted semantic checkpoint releases summarized model memory" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "first exact prompt", "first exact reply");
    try runtime.appendAssistantHistoryTurn(alloc, "second exact prompt", "second exact reply");
    try runtime.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("<context_handoff>\n# Objective\nContinue exact work.\n</context_handoff>"),
        .removed_turn_count = 2,
        .compaction_count = 1,
    } });

    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    try std.testing.expect(runtime.agent.history.items[0] == .compacted_summary);

    const compacted = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, compacted);
    try std.testing.expectEqual(@as(usize, 1), compacted.len);
    var projected_messages: std.ArrayList(core_types.ChatMessage) = .empty;
    defer projected_messages.deinit(alloc);
    try appendActiveContextHistoryChatMessages(
        alloc,
        &projected_messages,
        compacted,
        0,
    );
    defer alloc.free(@constCast(projected_messages.items[0].content.?));
    try std.testing.expectEqual(core_types.ChatRole.user, projected_messages.items[0].role);

    try runtime.appendAssistantHistoryTurn(alloc, "post-checkpoint prompt", "post-checkpoint reply");
    const continued = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, continued);
    try std.testing.expectEqual(@as(usize, 2), continued.len);
    try std.testing.expect(continued[0] == .compacted_summary);
    try std.testing.expectEqualStrings("post-checkpoint prompt", continued[1].assistant.user.text);
}

test "restored history keeps an in-memory unversioned prefix boundary" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy one", "legacy reply one"),
        try makeAssistantTurn(alloc, "legacy two", "legacy reply two"),
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        &restored_history,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());

    try runtime.appendAssistantHistoryTurn(alloc, "fresh", "fresh reply");
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());
    runtime.reset(alloc);
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());
}

test "current checkpoint clears restored unversioned history provenance" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy prompt", "legacy reply"),
        .{ .compacted_summary = .{
            .summary = try alloc.dupe(
                u8,
                "<context_handoff>\ncurrent checkpoint\n</context_handoff>",
            ),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        restored_history[1..],
    );
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());

    try runtime.appendAssistantHistoryTurn(alloc, "fresh", "fresh reply");
    try std.testing.expectEqual(@as(usize, 0), runtime.unversionedHistoryEnd());
}

test "legacy checkpoint keeps restored provenance conservative" {
    const alloc = std.testing.allocator;
    const restored_history = [_]HistoryTurn{
        try makeAssistantTurn(alloc, "legacy prompt", "legacy reply"),
        .{ .compacted_summary = .{
            .summary = try alloc.dupe(u8, "legacy free-form summary"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        } },
    };
    defer for (restored_history) |turn| freeHistoryTurn(alloc, turn);

    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);
    try runtime.restore(
        alloc,
        ConversationLanguage.literal("en"),
        &restored_history,
    );
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());
}

test "SessionRuntime context snapshot allocation failure preserves canonical state" {
    const alloc = testing_allocator.no_resize;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "first prompt", "first reply");
    try runtime.appendAssistantHistoryTurn(alloc, "second prompt", "second reply");

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    try std.testing.expectError(
        error.OutOfMemory,
        runtime.snapshotContextHistory(failing.allocator()),
    );

    try std.testing.expectEqual(@as(usize, 2), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "first prompt",
        runtime.agent.history.items[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "second prompt",
        runtime.agent.history.items[1].assistant.user.text,
    );
}

fn expectCanonicalHistoryFixtureUnchanged(
    canonical: []const HistoryTurn,
    context_history_start: usize,
) !void {
    try std.testing.expectEqual(@as(usize, 1), context_history_start);
    try std.testing.expectEqual(@as(usize, 3), canonical.len);
    try std.testing.expectEqualStrings(
        "canonical prefix",
        canonical[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "prefix assistant",
        canonical[0].assistant.assistant,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[0].assistant.user.images.len);
    try std.testing.expectEqual(@as(usize, 1), canonical[0].assistant.user.images[0].id);
    try std.testing.expectEqualStrings(
        "/tmp/prefix.png",
        canonical[0].assistant.user.images[0].path,
    );
    try std.testing.expectEqualStrings(
        "image/png",
        canonical[0].assistant.user.images[0].media_type,
    );
    try std.testing.expectEqualStrings(
        "canonical background",
        canonical[1].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "background assistant",
        canonical[1].assistant.assistant,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps.len);
    try std.testing.expectEqualStrings(
        "checking preserved evidence",
        canonical[1].assistant.execution.tool_steps[0].assistant.?,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps[0].tool_calls.len);
    try std.testing.expectEqualStrings(
        "call_preserved",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].name,
    );
    try std.testing.expectEqualStrings(
        "{\"path\":\"fixture.txt\"}",
        canonical[1].assistant.execution.tool_steps[0].tool_calls[0].arguments_json,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].status,
    );
    try std.testing.expectEqualStrings(
        "preserved failure",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].output,
    );
    try std.testing.expectEqualStrings(
        "result-call_preserved.txt",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].output_handle.?,
    );
    try std.testing.expectEqualStrings(
        "preserved preview",
        canonical[1].assistant.execution.tool_steps[0].tool_results[0].preview.?,
    );
    try std.testing.expectEqual(@as(usize, 17), canonical[1].assistant.execution.tool_steps[0].tool_results[0].output_bytes);
    try std.testing.expectEqual(@as(usize, 17), canonical[1].assistant.execution.tool_steps[0].tool_results[0].stored_output_bytes);
    try std.testing.expectEqual(@as(usize, 1), canonical[1].assistant.execution.files.len);
    try std.testing.expectEqualStrings(
        "src/preserved.zig",
        canonical[1].assistant.execution.files[0].path,
    );
    try std.testing.expectEqualStrings(
        "src/preserved-renamed.zig",
        canonical[1].assistant.execution.files[0].new_path.?,
    );
    try std.testing.expectEqualStrings(
        "call_preserved",
        canonical[1].assistant.execution.files[0].tool_call_id,
    );
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[1].assistant.execution.files[0].tool_name,
    );
    try std.testing.expectEqual(
        FileEvidenceAction.rename,
        canonical[1].assistant.execution.files[0].action,
    );
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        canonical[1].assistant.execution.files[0].status,
    );
    try std.testing.expect(canonical[1].assistant.execution.files[0].model_view_covers_full_file);
    try std.testing.expect(canonical[1].assistant.execution.files[0].stale);
    try std.testing.expectEqualStrings(
        "canonical interrupted",
        canonical[2].interrupted.user.text,
    );
    try std.testing.expectEqualStrings(
        "partial assistant",
        canonical[2].interrupted.assistant.?,
    );
    try std.testing.expectEqualStrings(
        "call_interrupted",
        canonical[2].interrupted.tool_call.?.id,
    );
    try std.testing.expectEqualStrings(
        "browser_navigate",
        canonical[2].interrupted.tool_call.?.name,
    );
    try std.testing.expectEqualStrings(
        "{\"url\":\"http://localhost:3000\"}",
        canonical[2].interrupted.tool_call.?.arguments_json,
    );
    try std.testing.expectEqual(@as(usize, 1), canonical[2].interrupted.completed_tool_names.len);
    try std.testing.expectEqualStrings(
        "read_file",
        canonical[2].interrupted.completed_tool_names[0],
    );
}

fn checkPromptHistorySnapshotAllocationFailures(alloc: Allocator) !void {
    var prefix_images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/prefix.png"),
        .media_type = @constCast("image/png"),
    }};
    var calls = [_]ToolCall{.{
        .id = "call_preserved",
        .name = "read_file",
        .arguments_json = "{\"path\":\"fixture.txt\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_preserved"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast("preserved failure"),
        .output_bytes = 17,
        .stored_output_bytes = 17,
        .output_handle = @constCast("result-call_preserved.txt"),
        .preview = @constCast("preserved preview"),
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/preserved.zig"),
        .new_path = @constCast("src/preserved-renamed.zig"),
        .tool_call_id = @constCast("call_preserved"),
        .tool_name = @constCast("read_file"),
        .action = .rename,
        .status = .failure,
        .model_view_covers_full_file = true,
        .stale = true,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("checking preserved evidence"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var completed_tool_names = [_][]u8{@constCast("read_file")};
    var canonical = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{
                .text = @constCast("canonical prefix"),
                .images = prefix_images[0..],
            },
            .assistant = @constCast("prefix assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("canonical background") },
            .assistant = @constCast("background assistant"),
            .execution = .{
                .tool_steps = steps[0..],
                .files = files[0..],
            },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("canonical interrupted") },
            .assistant = @constCast("partial assistant"),
            .tool_call = .{
                .id = "call_interrupted",
                .name = "browser_navigate",
                .arguments_json = "{\"url\":\"http://localhost:3000\"}",
            },
            .completed_tool_names = completed_tool_names[0..],
        } },
    };
    const context_history_start: usize = 1;

    const prompt_history = snapshotOwnedContextHistory(
        alloc,
        &canonical,
        context_history_start,
        8,
    ) catch |err| {
        try expectCanonicalHistoryFixtureUnchanged(
            &canonical,
            context_history_start,
        );
        return err;
    };
    defer freeHistoryTurnSlice(alloc, prompt_history);
    try expectCanonicalHistoryFixtureUnchanged(
        &canonical,
        context_history_start,
    );
}

test "prompt history snapshot failure preserves canonical ownership" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPromptHistorySnapshotAllocationFailures,
        .{},
    );
}

fn checkPromptHistoryMessageProjectionAllocationFailures(
    alloc: Allocator,
    prompt_history: []const HistoryTurn,
) !void {
    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);

    appendHistoryMessages(
        alloc,
        &messages,
        prompt_history,
    ) catch |err| {
        try std.testing.expectEqualStrings(
            "old user",
            prompt_history[0].assistant.user.text,
        );
        try std.testing.expectEqualStrings(
            "latest user",
            prompt_history[1].assistant.user.text,
        );
        try std.testing.expectEqual(
            PersistedToolStatus.failure,
            prompt_history[1].assistant.execution.tool_steps[0].tool_results[0].status,
        );
        return err;
    };

    try std.testing.expectEqual(@as(usize, 6), messages.items.len);
    try std.testing.expectEqualStrings(
        "latest user",
        messages.items[messages.items.len - 4].content.?.asText(),
    );
    try std.testing.expectEqual(
        PersistedToolStatus.failure,
        messages.items[messages.items.len - 2].tool_result_status.?,
    );
    try std.testing.expectEqualStrings(
        "latest assistant",
        messages.items[messages.items.len - 1].content.?.asText(),
    );
}

test "prompt history cleanup is independent after snapshot creation" {
    const alloc = std.testing.allocator;
    var calls = [_]ToolCall{.{
        .id = "call_latest",
        .name = "read_file",
        .arguments_json = "{\"path\":\"src/latest.zig\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_latest"),
        .tool_name = @constCast("read_file"),
        .status = .failure,
        .output = @constCast("latest failure"),
        .output_bytes = 14,
        .stored_output_bytes = 14,
    }};
    var files = [_]FileEvidence{.{
        .path = @constCast("src/latest.zig"),
        .tool_call_id = @constCast("call_latest"),
        .tool_name = @constCast("read_file"),
        .action = .read,
        .status = .failure,
    }};
    var steps = [_]ToolExecutionStep{.{
        .assistant = @constCast("checking latest"),
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const canonical = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("old user") },
            .assistant = @constCast("old assistant"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("latest user") },
            .assistant = @constCast("latest assistant"),
            .execution = .{
                .tool_steps = steps[0..],
                .files = files[0..],
            },
        } },
    };

    const prompt_history = try snapshotOwnedContextHistory(
        alloc,
        &canonical,
        0,
        8,
    );
    defer freeHistoryTurnSlice(alloc, prompt_history);

    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPromptHistoryMessageProjectionAllocationFailures,
        .{prompt_history},
    );

    try std.testing.expectEqualStrings(
        "old user",
        canonical[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "latest user",
        canonical[1].assistant.user.text,
    );
}

test "owned prompt history selection matches SessionRuntime context snapshot" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 2 };
    defer runtime.deinit(alloc);
    try runtime.appendAssistantHistoryTurn(alloc, "one", "reply one");
    try runtime.appendAssistantHistoryTurn(alloc, "two", "reply two");
    try runtime.appendAssistantHistoryTurn(alloc, "three", "reply three");

    const direct = try snapshotOwnedContextHistory(
        alloc,
        runtime.agent.history.items,
        0,
        runtime.max_history_turns,
    );
    defer freeHistoryTurnSlice(alloc, direct);
    const through_runtime = try runtime.snapshotContextHistory(alloc);
    defer freeHistoryTurnSlice(alloc, through_runtime);

    try std.testing.expectEqual(through_runtime.len, direct.len);
    for (through_runtime, direct) |runtime_turn, direct_turn| {
        try std.testing.expectEqual(
            std.meta.activeTag(runtime_turn),
            std.meta.activeTag(direct_turn),
        );
    }
    try std.testing.expectEqual(@as(usize, 3), direct.len);
    try std.testing.expectEqualStrings("one", direct[0].assistant.user.text);
    try std.testing.expectEqualStrings("three", direct[2].assistant.user.text);
}

test "SessionRuntime context projection preserves nine typed canonical turns" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    var calls = [_]ToolCall{.{
        .id = "call_first",
        .name = "read_file",
        .arguments_json = "{\"path\":\"fixture.txt\"}",
    }};
    var results = [_]PersistedToolResult{.{
        .tool_call_id = @constCast("call_first"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("first result sentinel"),
        .output_bytes = 21,
        .stored_output_bytes = 21,
    }};
    var steps = [_]ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    try runtime.appendHistoryEntry(alloc, .{ .assistant = .{
        .user = .{ .text = @constCast("first prompt") },
        .assistant = @constCast("first reply"),
        .execution = .{ .tool_steps = steps[0..] },
    } });
    for (1..9) |index| {
        const user = try alloc.print("prompt {d}", .{index});
        defer alloc.free(user);
        const assistant = try alloc.print("reply {d}", .{index});
        defer alloc.free(assistant);
        try runtime.appendAssistantHistoryTurn(alloc, user, assistant);
    }

    try std.testing.expectEqual(@as(usize, 9), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "call_first",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
    try std.testing.expectEqualStrings(
        "first result sentinel",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_results[0].output,
    );

    const context = try runtime.snapshotContextHistory(alloc);
    defer freeHistoryTurnSlice(alloc, context);
    try std.testing.expectEqual(@as(usize, 9), context.len);
    try std.testing.expectEqualStrings("first prompt", context[0].assistant.user.text);
    try std.testing.expectEqualStrings("prompt 5", context[5].assistant.user.text);
    try std.testing.expectEqualStrings("prompt 8", context[8].assistant.user.text);

    try std.testing.expectEqual(@as(usize, 9), runtime.historyLen());
    try std.testing.expectEqualStrings(
        "call_first",
        runtime.agent.history.items[0].assistant.execution.tool_steps[0].tool_calls[0].id,
    );
}

test "SessionRuntime.snapshotHistory returns deep copy that outlives runtime history" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.appendAssistantHistoryTurn(alloc, "hello", "world");
    try runtime.appendAssistantHistoryTurn(alloc, "run", "historical command");

    const snapshot = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, snapshot);

    try std.testing.expect(snapshot[0].assistant.user.text.ptr != runtime.agent.history.items[0].assistant.user.text.ptr);
    try std.testing.expect(snapshot[1].assistant.assistant.ptr != runtime.agent.history.items[1].assistant.assistant.ptr);

    runtime.clearHistory(alloc);

    try std.testing.expectEqualStrings("hello", snapshot[0].assistant.user.text);
    try std.testing.expectEqualStrings("historical command", snapshot[1].assistant.assistant);
}

test "work provenance survives owned runtime snapshots without entering model context" {
    const alloc = std.testing.allocator;
    var source = try makeAssistantTurn(alloc, "delegated prompt", "delegated reply");
    defer freeHistoryTurn(alloc, source);
    try copyWorkIdToTurn(alloc, &source, "work-λ");

    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);
    try runtime.restore(alloc, ConversationLanguage.literal("en"), &.{source});
    try runtime.appendAssistantHistoryTurn(alloc, "direct human prompt", "direct reply");

    const snapshot = try runtime.snapshotHistory(alloc);
    defer freeHistoryTurnSlice(alloc, snapshot);
    try std.testing.expectEqualStrings("work-λ", snapshot[0].assistant.user.work_id.?);
    try std.testing.expect(snapshot[0].assistant.user.work_id.?.ptr != source.assistant.user.work_id.?.ptr);
    try std.testing.expect(snapshot[0].assistant.user.work_id.?.ptr != runtime.agent.history.items[0].assistant.user.work_id.?.ptr);
    try std.testing.expect(snapshot[1].assistant.user.work_id == null);

    var messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &messages);
    try appendHistoryMessages(alloc, &messages, snapshot);
    try std.testing.expectEqualStrings(
        "delegated prompt",
        messages.items[0].content.?.asText(),
    );
    try std.testing.expect(std.mem.find(
        u8,
        messages.items[0].content.?.asText(),
        "work-λ",
    ) == null);
}

fn checkWorkProvenanceOwnershipFailures(alloc: Allocator) !void {
    var images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/image.png"),
        .media_type = @constCast("image/png"),
    }};
    const copy = try dupeUserTurn(alloc, .{
        .text = @constCast("prompt"),
        .images = &images,
        .work_id = @constCast("work-owned"),
    });
    freeUserTurn(alloc, copy);
}

test "work provenance user ownership frees every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkWorkProvenanceOwnershipFailures,
        .{},
    );
}

test "SessionRuntime.snapshotHistory frees partial copies on allocation failure" {
    const base = testing_allocator.no_resize;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(base);

    try runtime.appendAssistantHistoryTurn(base, "first", "one");
    try runtime.appendAssistantHistoryTurn(base, "second", "two");

    var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = 3 });
    try std.testing.expectError(error.OutOfMemory, runtime.snapshotHistory(failing.allocator()));
}

test "active context and image catalog retain historical images" {
    const alloc = std.testing.allocator;
    var historical_images = [_]ImageAttachment{.{
        .id = 3,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("old image"), .images = &historical_images },
            .assistant = @constCast("old answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("recent text") },
            .assistant = @constCast("recent answer"),
        } },
    };

    const budgeted = try snapshotOwnedContextHistory(alloc, &history, 0, 1);
    defer freeHistoryTurnSlice(alloc, budgeted);
    try std.testing.expectEqual(@as(usize, 2), budgeted.len);
    try std.testing.expectEqual(@as(usize, 1), budgeted[0].assistant.user.images.len);

    const catalog = try collect_image_catalog(alloc, &history, &.{});
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    try std.testing.expectEqual(@as(usize, 1), catalog.len);
    try std.testing.expectEqual(@as(usize, 3), catalog[0].id);
    try std.testing.expectEqualStrings("/tmp/historical.png", catalog[0].path);
}

test "the image catalog keeps each image's handle and bytes, so Vision can read a resumed one (D89)" {
    const alloc = std.testing.allocator;
    const digest = "abababababababababababababababababababababababababababababababab";
    var resumed = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/example/old.png"),
        .media_type = @constCast("image/png"),
        .snapshot_sha256 = @constCast(digest),
        .blob_path = @constCast("/Users/example/.fx/sessions/v2/s/blobs/" ++ digest),
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old image"), .images = &resumed },
        .assistant = @constCast("old answer"),
    } }};
    var unsaved_bytes = "png".*;
    const current = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/Users/example/new.png"),
        .media_type = @constCast("image/png"),
        .inline_data = &unsaved_bytes,
        .source_ref = @constCast("host:new"),
    }};
    const catalog = try collect_image_catalog(alloc, &history, &current);
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    try std.testing.expectEqualStrings(resumed[0].blob_path.?, catalog[0].blob_path.?);
    try std.testing.expectEqualStrings("png", catalog[1].inline_data.?);
    try std.testing.expectEqualStrings("host:new", catalog[1].source_ref.?);
}

test "full image catalog merges canonical history and current images" {
    const alloc = std.testing.allocator;
    var historical_images = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
    } }};
    const current = [_]ImageAttachment{.{
        .id = 8,
        .path = @constCast("/tmp/current.jpg"),
        .media_type = @constCast("image/jpeg"),
    }};

    const catalog = try collect_image_catalog(alloc, &history, &current);
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    try std.testing.expectEqual(@as(usize, 2), catalog.len);
    try std.testing.expectEqual(@as(usize, 2), catalog[0].id);
    try std.testing.expectEqual(@as(usize, 8), catalog[1].id);
}

fn checkImageCatalogHistoryMergeAllocationFailures(alloc: Allocator) !void {
    const catalog = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/history.png"),
        .media_type = @constCast("image/png"),
    }};
    var added = [_]ImageAttachment{.{
        .id = 8,
        .path = @constCast("/tmp/completed.png"),
        .media_type = @constCast("image/png"),
    }};
    const turn: HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("completed"), .images = &added },
        .assistant = @constCast("done"),
    } };
    const merged = try merge_image_catalog_history_turn(alloc, &catalog, turn);
    defer core_types.freeImageAttachmentSlice(alloc, merged);
    try std.testing.expectEqual(@as(usize, 2), merged.len);
}

test "image catalog history merge cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkImageCatalogHistoryMergeAllocationFailures,
        .{},
    );
}

test "full image catalog rejects duplicate authority ids" {
    var historical_images = [_]ImageAttachment{.{
        .id = 5,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
        .assistant = @constCast("answer"),
    } }};
    const current = [_]ImageAttachment{.{
        .id = 5,
        .path = @constCast("/tmp/current.png"),
        .media_type = @constCast("image/png"),
    }};
    try std.testing.expectError(
        error.DuplicateImageId,
        collect_image_catalog(std.testing.allocator, &history, &current),
    );
}

test "full image catalog rejects zero ids outside durable resume repair" {
    const current = [_]ImageAttachment{.{
        .id = 0,
        .path = @constCast("/tmp/live-zero.png"),
        .media_type = @constCast("image/png"),
    }};
    try std.testing.expectError(
        error.InvalidImageId,
        collect_image_catalog(std.testing.allocator, &.{}, &current),
    );
}

test "full image catalog cleans up every allocation failure" {
    var historical_images = [_]ImageAttachment{.{
        .id = 1,
        .path = @constCast("/tmp/historical.png"),
        .media_type = @constCast("image/png"),
    }};
    const history = [_]HistoryTurn{.{ .assistant = .{
        .user = .{ .text = @constCast("old image"), .images = &historical_images },
        .assistant = @constCast("answer"),
    } }};
    const current = [_]ImageAttachment{.{
        .id = 2,
        .path = @constCast("/tmp/current.jpg"),
        .media_type = @constCast("image/jpeg"),
    }};

    var probe = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{});
    const probed = try collect_image_catalog(probe.allocator(), &history, &current);
    core_types.freeImageAttachmentSlice(probe.allocator(), probed);
    for (0..probe.alloc_index) |fail_index| {
        var failing = std.testing.FailingAllocator.init(
            testing_allocator.no_resize,
            .{ .fail_index = fail_index },
        );
        try std.testing.expectError(
            error.OutOfMemory,
            collect_image_catalog(failing.allocator(), &history, &current),
        );
    }
}

test "SessionRuntime.setConversationLanguageFromUserMessage preserves fallback without script signal" {
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };

    runtime.setConversationLanguageFromUserMessage("привет");
    try std.testing.expectEqual(ConversationLanguage.literal("und-Cyrl"), runtime.languageSnapshot());

    runtime.setConversationLanguageFromUserMessage("12345 !!!");
    try std.testing.expectEqual(ConversationLanguage.literal("und-Cyrl"), runtime.languageSnapshot());
}

test "SessionRuntime.languageSnapshot reads restored language through mutex path" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);

    try runtime.restore(alloc, ConversationLanguage.literal("und-Grek"), &.{});
    try std.testing.expectEqual(ConversationLanguage.literal("und-Grek"), runtime.languageSnapshot());
}

test "SessionRuntime.copyReplies borrows the latest three nonempty replies" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 0 };
    defer runtime.deinit(alloc);
    var buffer: [3][]const u8 = undefined;
    try std.testing.expectEqual(@as(usize, 0), runtime.copyReplies(&buffer).len);

    try runtime.appendAssistantHistoryTurn(alloc, "first", "one");
    try runtime.appendAssistantHistoryTurn(alloc, "second", "two");
    try runtime.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } });
    try runtime.appendAssistantHistoryTurn(alloc, "third", "three");
    try runtime.appendAssistantHistoryTurn(alloc, "empty", "");
    try runtime.appendAssistantHistoryTurn(alloc, "fourth", "four");
    try runtime.appendAssistantHistoryTurn(alloc, "empty", "");

    const replies = runtime.copyReplies(&buffer);
    try std.testing.expectEqual(@as(usize, 3), replies.len);
    for (replies, [_][]const u8{ "four", "three", "two" }, [_]usize{ 5, 3, 1 }) |reply, expected, index| {
        try std.testing.expectEqualStrings(expected, reply);
        try std.testing.expect(reply.ptr == runtime.agent.history.items[index].assistant.assistant.ptr);
    }
}

test "SessionRuntime.copyReplies and lastSummary return borrowed stored slices" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 0 };
    defer runtime.deinit(alloc);
    var buffer: [3][]const u8 = undefined;

    try std.testing.expectEqual(@as(usize, 0), runtime.copyReplies(&buffer).len);
    try std.testing.expect(runtime.lastSummary() == null);

    try runtime.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("first summary"),
        .removed_turn_count = 2,
        .compaction_count = 1,
    } });
    try runtime.appendAssistantHistoryTurn(alloc, "first", "one");
    try runtime.appendHistoryEntry(alloc, .{ .compacted_summary = .{
        .summary = @constCast("second summary"),
        .removed_turn_count = 4,
        .compaction_count = 2,
    } });
    try runtime.appendAssistantHistoryTurn(alloc, "second", "two");
    try runtime.appendAssistantHistoryTurn(alloc, "execution only", "");

    const reply = runtime.copyReplies(&buffer)[0];
    const summary = runtime.lastSummary().?;
    try std.testing.expectEqualStrings("two", reply);
    try std.testing.expectEqualStrings("second summary", summary);
    try std.testing.expect(reply.ptr == runtime.agent.history.items[3].assistant.assistant.ptr);
    try std.testing.expect(summary.ptr == runtime.agent.history.items[2].compacted_summary.summary.ptr);
}

test "SessionRuntime owns permission transitions and immutable snapshots" {
    const alloc = std.testing.allocator;
    var runtime: SessionRuntime = .{ .max_history_turns = 8 };
    defer runtime.deinit(alloc);
    const key = try session_permission_state.RuleKey.init(
        .command,
        "command\x00/workspace\x00git status",
    );

    try std.testing.expectEqual(
        session_permission_state.ApplyStatus.applied,
        try runtime.applyPermissionEvent(alloc, .{ .set = .{
            .key = key,
            .display_identity = "git status in /workspace",
            .decision = .deny,
            .expected_generation = null,
        } }),
    );
    var snapshot = try runtime.snapshotPermissionState(alloc);
    defer snapshot.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(snapshot, key),
    );

    var restored: SessionRuntime = .{ .max_history_turns = 8 };
    defer restored.deinit(alloc);
    try restored.restoreWithPermissionState(
        alloc,
        ConversationLanguage.literal("en"),
        &.{},
        snapshot,
    );
    var restored_snapshot = try restored.snapshotPermissionState(alloc);
    defer restored_snapshot.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(restored_snapshot, key),
    );
}

test "SessionRuntime.appendHistoryMessages matches top-level projection and preserves ownership flags" {
    const alloc = std.testing.allocator;
    const history = [_]HistoryTurn{
        .{ .compacted_summary = .{
            .summary = @constCast("Conversation summary:\n- Earlier turns compacted: 2"),
            .removed_turn_count = 2,
            .compaction_count = 1,
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("question") },
            .assistant = @constCast("answer"),
        } },
        .{ .assistant = .{
            .user = .{ .text = @constCast("run dev") },
            .assistant = @constCast("historical command"),
        } },
    };

    var static_messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &static_messages);
    var top_level_messages: std.ArrayList(message.Message) = .empty;
    defer deinitMessages(alloc, &top_level_messages);

    try SessionRuntime.appendHistoryMessages(alloc, &static_messages, &history);
    try appendHistoryMessages(alloc, &top_level_messages, &history);

    try std.testing.expectEqual(static_messages.items.len, top_level_messages.items.len);
    for (static_messages.items, top_level_messages.items) |static_msg, top_level_msg| {
        try std.testing.expectEqual(static_msg.role, top_level_msg.role);
        try std.testing.expectEqualStrings(static_msg.content.?.asText(), top_level_msg.content.?.asText());
        try std.testing.expectEqual(static_msg.owns_content, top_level_msg.owns_content);
    }

    try std.testing.expect(static_messages.items[0].owns_content);
    try std.testing.expect(!static_messages.items[1].owns_content);
    try std.testing.expect(!static_messages.items[2].owns_content);
    try std.testing.expect(!static_messages.items[3].owns_content);
}

test "SessionRuntime.appendHistoryMessages frees owned system text when append fails" {
    const compact = [_]HistoryTurn{.{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } }};
    var failing = std.testing.FailingAllocator.init(testing_allocator.no_resize, .{ .fail_index = 1 });
    var messages: std.ArrayList(message.Message) = .empty;

    try std.testing.expectError(error.OutOfMemory, SessionRuntime.appendHistoryMessages(failing.allocator(), &messages, &compact));
}

test "history context formatters return exact text" {
    const alloc = std.testing.allocator;

    const compacted = try formatCompactedContinuationMessage(alloc, "summary");
    defer alloc.free(compacted);
    try std.testing.expectEqualStrings(
        "This session is being continued from earlier compacted context. The summary below covers the earlier portion of the conversation.\n\n" ++
            "summary\n\n" ++
            "Recent conversation turns are preserved verbatim.\n" ++
            "Continue the conversation from where it left off without asking the user to repeat context. Resume directly.",
        compacted,
    );
}

fn deinitMessages(alloc: Allocator, messages: *std.ArrayList(message.Message)) void {
    for (messages.items) |*msg| msg.deinit(alloc);
    messages.deinit(alloc);
}

test "image catalog merges a retained recovery image and rejects changed identity" {
    const alloc = std.testing.allocator;
    var images = [_]ImageAttachment{.{
        .id = 7,
        .path = @constCast("/missing/original.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/session/images/saved.bin"),
        .snapshot_sha256 = @constCast(text_utils.repeat("a", 64)),
    }};
    const turn: HistoryTurn = .{ .interrupted = .{ .user = .{ .text = @constCast("recover"), .images = &images } } };
    const catalog = try collect_image_catalog(alloc, &.{turn}, &.{});
    defer core_types.freeImageAttachmentSlice(alloc, catalog);
    const merged = try merge_image_catalog_history_turn(alloc, catalog, turn);
    defer core_types.freeImageAttachmentSlice(alloc, merged);
    try std.testing.expectEqual(@as(usize, 1), merged.len);
    try std.testing.expectEqual(@as(usize, 7), merged[0].id);
    images[0].snapshot_sha256 = @constCast(text_utils.repeat("b", 64));
    try std.testing.expectError(error.StaleImageCatalog, merge_image_catalog_history_turn(alloc, catalog, turn));
}

test "a resumed request's note names a tool only when the stopped turn ran one" {
    const prompt = @constCast("Name the capital.");
    try std.testing.expectEqualStrings(resumed_request_note_no_tool, resumedRequestNote(&.{}));
    const plain = [_]HistoryTurn{.{ .interrupted = .{ .user = .{ .text = prompt } } }};
    try std.testing.expectEqualStrings(resumed_request_note_no_tool, resumedRequestNote(&plain));
    // A tool fx stopped in the middle of comes back as a step of its own.
    var repaired = [_]core_types.ToolExecutionStep{.{}};
    const running = [_]HistoryTurn{.{ .interrupted = .{ .user = .{ .text = prompt }, .execution = .{ .tool_steps = &repaired } } }};
    try std.testing.expectEqualStrings(resumed_request_prompt, resumedRequestNote(&running));
    var completed = [_][]u8{@constCast("read_file")};
    const ran = [_]HistoryTurn{.{ .interrupted = .{ .user = .{ .text = prompt }, .completed_tool_names = &completed } }};
    try std.testing.expectEqualStrings(resumed_request_prompt, resumedRequestNote(&ran));
    const answered = [_]HistoryTurn{.{ .assistant = .{ .user = .{ .text = prompt }, .assistant = @constCast("Paris") } }};
    try std.testing.expectEqualStrings(resumed_request_note_no_tool, resumedRequestNote(&answered));
}

test "resume turns that ran nothing are dropped, however many stacked up" {
    const prompt = @constCast("List the planets.");
    const resume_text = @constCast(resumed_request_prompt);
    var history: [51]HistoryTurn = undefined;
    history[0] = .{ .interrupted = .{ .user = .{ .text = prompt } } };
    for (history[1..]) |*turn| turn.* = .{ .interrupted = .{ .user = .{ .text = resume_text } } };
    const kept = withoutSupersededResumes(&history);
    try std.testing.expectEqual(@as(usize, 1), kept.len);
    try std.testing.expectEqualStrings("List the planets.", kept[0].interrupted.user.text);
    try std.testing.expectEqual(@as(usize, 0), withoutSupersededResumes(history[1..]).len);

    // A resume that ran a tool did something, so it stays, and so does
    // everything before it.
    var repaired = [_]core_types.ToolExecutionStep{.{}};
    var with_tool = history;
    with_tool[25] = .{ .interrupted = .{ .user = .{ .text = resume_text }, .execution = .{ .tool_steps = &repaired } } };
    try std.testing.expectEqual(@as(usize, 26), withoutSupersededResumes(&with_tool).len);
    // A stopped turn the user wrote is never dropped.
    try std.testing.expectEqual(@as(usize, 1), withoutSupersededResumes(history[0..1]).len);
}

fn projectedTexts(arena: Allocator, history: []const HistoryTurn) ![]const []const u8 {
    var messages: std.ArrayList(core_types.ChatMessage) = .empty;
    try appendActiveContextHistoryChatMessages(arena, &messages, history, 0);
    const texts = try arena.alloc([]const u8, messages.items.len);
    for (messages.items, texts) |chat, *text| text.* = chat.content orelse "";
    return texts;
}

test "every request after a resume projects the stopped turn as the resume request did" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resume_text = @constCast(resumed_request_prompt);
    const history = [_]HistoryTurn{
        .{ .interrupted = .{ .user = .{ .text = @constCast("Name the capital.") } } },
        .{ .assistant = .{ .user = .{ .text = resume_text }, .assistant = @constCast("Paris") } },
        .{ .assistant = .{ .user = .{ .text = @constCast("Name the river.") }, .assistant = @constCast("Seine") } },
    };
    const texts = try projectedTexts(arena, &history);
    try std.testing.expectEqual(@as(usize, 5), texts.len);
    try std.testing.expectEqualStrings("Name the capital.", texts[0]);
    // No abort note, and the note that fits a turn that ran nothing.
    try std.testing.expectEqualStrings(resumed_request_note_no_tool, texts[1]);
    try std.testing.expectEqualStrings("Paris", texts[2]);
    for (texts) |text| try std.testing.expect(std.mem.find(u8, text, "<turn_aborted>") == null);
}

test "a resume closed before it ran anything stays out of every later request" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const resume_text = @constCast(resumed_request_prompt);
    var completed = [_][]u8{@constCast("read_file")};
    const history = [_]HistoryTurn{
        .{ .interrupted = .{ .user = .{ .text = @constCast("List the planets.") }, .completed_tool_names = &completed } },
        .{ .interrupted = .{ .user = .{ .text = resume_text } } },
        .{ .assistant = .{ .user = .{ .text = resume_text }, .assistant = @constCast("Mercury") } },
    };
    const texts = try projectedTexts(arena, &history);
    var notes: usize = 0;
    for (texts) |text| {
        if (std.mem.startsWith(u8, text, "<session_resumed>")) notes += 1;
        try std.testing.expect(std.mem.find(u8, text, "<turn_aborted>") == null);
    }
    try std.testing.expectEqual(@as(usize, 1), notes);
    // The stopped turn ran a tool, so the note keeps its caveat.
    var found_caveat = false;
    for (texts) |text| found_caveat = found_caveat or std.mem.eql(u8, text, resumed_request_prompt);
    try std.testing.expect(found_caveat);
}

test "the newest turn can be taken out and given back" {
    const alloc = std.testing.allocator;
    var runtime = SessionRuntime.init(8);
    defer runtime.deinit(alloc);
    try runtime.appendAssistantHistoryTurn(alloc, "first", "one");
    try runtime.appendAssistantHistoryTurn(alloc, "second", "two");
    runtime.unversioned_history_len = 2;

    const taken = runtime.takeNewestTurn().?;
    try std.testing.expectEqual(@as(usize, 1), runtime.historyLen());
    try std.testing.expect(taken.unversioned);
    try std.testing.expectEqual(@as(usize, 1), runtime.unversionedHistoryEnd());
    try std.testing.expectEqualStrings("second", taken.turn.assistant.user.text);

    runtime.returnNewestTurn(taken);
    try std.testing.expectEqual(@as(usize, 2), runtime.historyLen());
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());

    const again = runtime.takeNewestTurn().?;
    freeHistoryTurn(alloc, again.turn);
    const first = runtime.takeNewestTurn().?;
    freeHistoryTurn(alloc, first.turn);
    try std.testing.expect(runtime.takeNewestTurn() == null);
}

test "a taken turn goes back after a compaction replaced the history with no room left" {
    const alloc = std.testing.allocator;
    var runtime = SessionRuntime.init(8);
    defer runtime.deinit(alloc);
    try runtime.appendAssistantHistoryTurn(alloc, "first", "one");
    try runtime.appendAssistantHistoryTurn(alloc, "stopped", "two");
    runtime.unversioned_history_len = 2;
    const taken = runtime.takeNewestTurn().?;

    // A compaction during the continued turn: its history holds exactly the summary.
    const compacted = try alloc.alloc(HistoryTurn, 1);
    compacted[0] = .{ .compacted_summary = .{ .summary = try alloc.dupe(u8, "summary"), .removed_turn_count = 1, .compaction_count = 1 } };
    runtime.commitCompactedHistory(alloc, compacted);
    try std.testing.expectEqual(runtime.agent.history.items.len, runtime.agent.history.capacity);

    try runtime.restoreTakenTurn(alloc, taken);
    try std.testing.expectEqual(@as(usize, 2), runtime.historyLen());
    try std.testing.expect(runtime.agent.history.items[0] == .compacted_summary);
    try std.testing.expectEqualStrings("stopped", runtime.agent.history.items[1].assistant.user.text);
    try std.testing.expectEqual(@as(usize, 2), runtime.unversionedHistoryEnd());
}

/// A compaction of a conversation that `history` holds, as a turn runs it:
/// the session's own projection, a model that writes `notes`, and records
/// saved nowhere. Returns the compacted text the model reads next.
fn compactedTextForTest(alloc: Allocator, history: []const HistoryTurn, notes: []const u8) ![]u8 {
    const Fake = struct {
        notes: []const u8,
        fn capabilities(_: *anyopaque, _: []const u8) @import("../config/model_capabilities.zig").Capabilities {
            return .{};
        }
        fn send(context: *anyopaque, a: Allocator, _: compactor.Call) compactor.CallError!compactor.Reply {
            const self: *@This() = @ptrCast(@alignCast(context));
            return .{ .text = try a.dupe(u8, self.notes) };
        }
        fn write(_: *anyopaque, _: Allocator, _: []const u8, _: []const u8) compactor.Store.Error!void {}
        fn list(_: *anyopaque, _: Allocator) compactor.Store.Error![]const []const u8 {
            return &.{};
        }
        fn read(_: *anyopaque, _: Allocator, _: []const u8, _: usize) compactor.Store.Error![]const u8 {
            return error.FileNotFound;
        }
    };
    var fake: Fake = .{ .notes = notes };
    var cancel = std.atomic.Value(bool).init(false);
    var result = (try compactor.compact(alloc, alloc, .{
        .history = history,
        .append_messages = appendHistoryChatMessages,
        .toolbox_name = null,
        .toolbox_opened = null,
        .size = .{ .compact_at_tokens = 100_000, .usable_tokens = 120_000 },
        .caller = .{
            .context = &fake,
            .vtable = &.{ .capabilities = Fake.capabilities, .send = Fake.send },
            .model = "google/gemini-3-flash",
            .provider = .gateway,
            .credential_source = .ai_gateway_api_key,
        },
        .records = .{ .context = &fake, .vtable = &.{ .write = Fake.write, .list = Fake.list, .read = Fake.read } },
        .cancel_flag = &cancel,
        .trace_ctx = .{},
    })) orelse return error.TestUnexpectedResult;
    defer result.deinit();
    return (try compactor.modelText(alloc, result.checkpoint.summary, null)) orelse error.TestUnexpectedResult;
}

test "a subagent report that opened a turn is summarized after a compaction, not kept as the user's words" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const output = "REPORT_BODY " ++ text_utils.repeat("the build passes on every target and no test failed. ", 220);
    const report = agent_frame.report_header ++ "{\"agent\":\"reviewer\",\"child_id\":\"c1\",\"work_id\":\"w1\",\"outcome\":\"completed\",\"output\":\"" ++ output ++ "\"}\n";
    const human = "Review the build with a subagent. Never push to main.";
    var history: [6]HistoryTurn = undefined;
    history[0] = .{ .assistant = .{ .user = .{ .text = @constCast(human) }, .assistant = @constCast("Started the reviewer.") } };
    for (history[1..5]) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast(report), .author = .child }, .assistant = @constCast("Noted the report.") } };
    history[5] = .{ .assistant = .{ .user = .{ .text = @constCast("And now?") }, .assistant = @constCast("Done.") } };
    const notes = "Turn 1\nIn between: none\n\nTurn 2\nIn between: The reviewer reported the build passes on every target.\n\n" ++
        "Turn 3\nIn between: The reviewer reported the build passes on every target.\n\nTurn 4\nIn between: The reviewer reported the build passes on every target.\n\n" ++
        "Turn 5\nIn between: The reviewer reported the build passes on every target.\n\nRules:\nR1 (M1): \"Never push to main.\"\n";
    const text = try compactedTextForTest(arena, &history, notes);
    // The person's own words stay exact.
    try std.testing.expect(std.mem.find(u8, text, "User 1:\n" ++ human ++ "\n") != null);
    // No report is the user's, and none is kept whole: each is saved in its
    // turn's record.
    try std.testing.expect(std.mem.find(u8, text, ":\n" ++ agent_frame.report_header) != null);
    for (1..6) |number| {
        const label = try arena.print("User {d}:\n" ++ agent_frame.report_header, .{number});
        try std.testing.expect(std.mem.find(u8, text, label) == null);
    }
    try std.testing.expect(std.mem.count(u8, text, output) == 0);
    try std.testing.expect(text.len < 4 * 2_048 + 4_096);
}

test "a compacted turn's image leaves a note naming its saved file" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // As the terminal sends one, with its placeholder, and saved as a blob.
    var pasted = [_]core_types.ImageAttachment{.{ .id = 1, .path = @constCast("/Users/example/logo.png"), .media_type = @constCast("image/png"), .blob_path = @constCast("/Users/example/.fx/sessions/v2/s/blobs/ab") }};
    // As `fx ask --image` sends one in a session that keeps no file of it.
    var attached = [_]core_types.ImageAttachment{.{ .id = 2, .path = @constCast("/Users/example/chart.png"), .media_type = @constCast("image/png"), .inline_data = @constCast("iVBORw0K") }};
    var history: [6]HistoryTurn = undefined;
    history[0] = .{ .assistant = .{ .user = .{ .text = @constCast("What does [Image #1] say?"), .images = &pasted }, .assistant = @constCast("It says FX.") } };
    history[1] = .{ .assistant = .{ .user = .{ .text = @constCast("Describe the chart."), .images = &attached }, .assistant = @constCast("It rises.") } };
    for (history[2..]) |*turn| turn.* = .{ .assistant = .{ .user = .{ .text = @constCast("question") }, .assistant = @constCast("answer") } };
    const text = try compactedTextForTest(arena, &history, "");
    try std.testing.expect(std.mem.find(u8, text, "User 1:\n[There was an image here (Image #1), saved at \"/Users/example/.fx/sessions/v2/s/blobs/ab\"; read_file it to see it again.]\nWhat does [Image #1] say?\n") != null);
    try std.testing.expect(std.mem.find(u8, text, "User 2:\n[There was an image here (Image #2), not saved.]\nDescribe the chart.\n") != null);
}

test "cache warming stop: SessionRuntime preserves epoch across lazy creation and compaction disarm" {
    if (comptime host_target.is_wasm) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var rt = SessionRuntime.init(4);
    defer rt.deinit(alloc);

    // Invalidations before first cacheWarmer() are retained via createWithEpoch.
    try std.testing.expectEqual(@as(u64, 0), rt.warmingEpoch());
    rt.invalidateCacheWarming("logout", true);
    rt.invalidateCacheWarming("model", false);
    try std.testing.expectEqual(@as(u64, 2), rt.warmingEpoch());
    try std.testing.expect(rt.cache_warmer == null);

    const warmer = rt.cacheWarmer().?;
    try std.testing.expectEqual(@as(u64, 2), warmer.state.epoch);

    const IdleProvider = struct {
        fn stream(_: ?*anyopaque, _: Allocator, _: @import("../agent/stream_provider.zig").ModelRequest) anyerror!@import("../agent/stream_provider.zig").Result {
            return error.TestUnexpectedResult;
        }
    };
    const body =
        \\{"prompt":[],"maxOutputTokens":64}
    ;
    // Stale epoch 0 is ignored; current epoch 2 arms.
    warmer.arm(.{
        .provider = .{ .context = null, .stream_fn = IdleProvider.stream },
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s",
        .agent_trace = .{ .kind = .main },
        .body = try cache_warmer.OwnedBody.dupe(std.testing.allocator, body),
        .api_key = "k",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
        .epoch = 0,
    });
    try std.testing.expect(!warmer.state.armed);
    warmer.arm(.{
        .provider = .{ .context = null, .stream_fn = IdleProvider.stream },
        .model = "anthropic/claude-opus-5.5",
        .session_id = "s",
        .agent_trace = .{ .kind = .main },
        .body = try cache_warmer.OwnedBody.dupe(std.testing.allocator, body),
        .api_key = "k",
        .credential_source = .ai_gateway_api_key,
        .account_id = null,
        .gateway_team = null,
        .started_ms = io_mod.milliTimestamp(),
        .epoch = 2,
    });
    try std.testing.expect(warmer.state.armed);

    // History rewrite disarm preserves epoch 2 so a subsequent step can re-arm.
    rt.disarmCacheWarming("history_compacted");
    try std.testing.expect(!warmer.state.armed);
    try std.testing.expectEqual(@as(u64, 2), rt.warmingEpoch());
    try std.testing.expectEqual(@as(u64, 2), warmer.state.epoch);

    // leaveCacheWarmer clears pointer and unlocks before leaving the warmer.
    rt.leaveCacheWarmer();
    try std.testing.expect(rt.cache_warmer == null);
    cache_warmer.awaitLeft();
}

test "cache warming stop: SessionRuntime concurrent cacheWarmer and invalidate keep epoch consistent" {
    if (comptime host_target.is_wasm or @import("builtin").single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    for (0..32) |_| {
        var rt = SessionRuntime.init(4);
        defer rt.deinit(alloc);
        const Worker = struct {
            fn open(session: *SessionRuntime) void {
                _ = session.cacheWarmer();
            }
            fn inv(session: *SessionRuntime) void {
                for (0..8) |_| session.invalidateCacheWarming("logout", true);
            }
        };
        var f1 = try std.Io.concurrent(io, Worker.open, .{&rt});
        var f2 = try std.Io.concurrent(io, Worker.inv, .{&rt});
        f1.await(io);
        f2.await(io);
        const warmer = rt.cacheWarmer().?;
        try std.testing.expectEqual(@as(u64, 8), rt.warmingEpoch());
        try std.testing.expectEqual(@as(u64, 8), warmer.state.epoch);
        rt.closeCacheWarmer();
        try std.testing.expect(rt.cache_warmer == null);
    }
}
