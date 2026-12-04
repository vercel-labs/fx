const std = @import("std");
const testing_allocator = @import("../shared/testing_allocator.zig");
const file_picker_path = @import("file_picker_path.zig");
const file_completion_state = @import("file_completion_state.zig");
const editor_state = @import("editor_state.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");

const Allocator = std.mem.Allocator;

pub const ModelPickerStage = enum {
    model,
    effort,
    fast,
};

/// Columns of the `/provider` picker, left to right. Each stage owns one
/// whitespace-free token in the composer, so the next column anchors under the
/// argument it belongs to.
pub const ProviderPickerStage = enum {
    provider,
    method,
    team,
    /// Which detected key to use, or `new` to paste one.
    key_source,
    /// Not a list: the column is the masked API key field.
    api_key,
};

pub const InlinePickerKind = enum {
    slash,
    model,
    copy,
    provider,
    file,
    skill,
};

const InlinePickerSuppression = union(enum) {
    dismissed_until_trigger_change: InlinePickerKind,
    history_recall_until_edit: InlinePickerKind,

    fn kind(self: InlinePickerSuppression) InlinePickerKind {
        return switch (self) {
            .dismissed_until_trigger_change, .history_recall_until_edit => |suppressed_kind| suppressed_kind,
        };
    }
};

pub const model_picker_speed_options = [_][]const u8{ "normal", "fast", "ultrafast" };

/// `/copy` and its picker read at most this many of the newest replies.
pub const max_copy_replies = 3;

/// The composer text that opens the effort column for the current model.
pub const effort_prefix = "/effort ";

/// `/login` is an alias of `/provider`: both open the same columnar picker.
/// Typed text keeps whichever spelling the user wrote; executing the bare
/// command reseeds the composer with the canonical `/provider ` prefix.
pub const provider_prefix = "/provider ";
pub const login_prefix = "/login ";
pub const provider_picker_prefixes = [_][]const u8{ provider_prefix, login_prefix };

/// The command a model picker query belongs to. `/effort ` opens the effort
/// column of `/model` on its own, for the current model.
pub const ModelPickerCommand = enum { model, effort };

pub const ModelPickerQuery = struct {
    stage: ModelPickerStage,
    query: []const u8,
    token_start: usize,
    command: ModelPickerCommand = .model,
};

pub const ProviderPickerQuery = struct {
    stage: ProviderPickerStage,
    /// The `/provider ` or `/login ` the user typed, kept verbatim so rewriting
    /// the composer does not swap one alias for the other.
    prefix: []const u8,
    query: []const u8,
    token_start: usize,
};

pub const FilePickerQuery = file_picker_path.Query;

pub const InlineSkillQuery = struct {
    /// Bytes between `$` and the cursor, without the leading `$`.
    query: []const u8,
    /// Byte offset of the `$` in the composer text.
    dollar_offset: usize,
    /// Byte offset where `query` begins.
    token_start: usize,
};

pub const InlineSlashQuery = struct {
    /// Slash command prefix through the cursor, including the leading `/`.
    prefix: []const u8,
};

/// Paces the frame for a keystroke that started a folder listing. Most folders
/// list well within one event-loop tick, so that frame waits for the rows and
/// the keystroke paints together with them instead of over an empty
/// "indexing files..." list. Times are monotonic milliseconds. Modeled in
/// `tests/tla/indexer/ListingWait.tla`.
const FileListingWait = struct {
    const hold_ms: i64 = 8;

    started_ms: ?i64 = null,
    // The previous listing outlasted the wait, so the next keystroke paints at
    // once instead of paying the wait again on a slow folder.
    last_outlasted_hold: bool = false,

    /// Returns true while the next frame should wait for an in-flight listing.
    /// Keystrokes during one listing share its wait.
    pub fn hold(self: *FileListingWait, listing_in_flight: bool, now_ms: i64) bool {
        if (!listing_in_flight) {
            if (self.started_ms) |started| self.last_outlasted_hold = !withinHold(started, now_ms);
            self.started_ms = null;
            return false;
        }
        if (self.started_ms == null) self.started_ms = now_ms;
        return self.active(now_ms);
    }

    pub fn active(self: FileListingWait, now_ms: i64) bool {
        return !self.last_outlasted_hold and self.measuring(now_ms);
    }

    /// True during the first tick of every listing, waited for or not, so a
    /// listing that finishes in time is seen at once and waiting turns back on.
    pub fn measuring(self: FileListingWait, now_ms: i64) bool {
        const started = self.started_ms orelse return false;
        return withinHold(started, now_ms);
    }

    fn withinHold(started_ms: i64, now_ms: i64) bool {
        // A clock that steps backwards ends the wait instead of extending it.
        return now_ms >= started_ms and now_ms - started_ms < hold_ms;
    }
};

/// Owns layout-independent composer picker state. Call `deinit` with the
/// allocator used by `beginModelPickerFlow`.
pub const State = struct {
    slash_completion_index: usize = 0,
    slash_completion_window_start: usize = 0,
    inline_picker_suppression: ?InlinePickerSuppression = null,
    copy_completion_index: usize = 0,
    copy_completion_window_start: usize = 0,
    copy_completion_moved: bool = false,
    copy_completion_storage: std.ArrayList(u8) = .empty,
    copy_completion_all_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_cached: bool = false,
    copy_snapshot_lengths: [max_copy_replies]usize = @splat(0),
    copy_snapshot_hashes: [max_copy_replies]u64 = @splat(0),
    copy_snapshot_count: ?usize = null,
    copy_snapshot_agent: usize = 0,
    copy_snapshot_stale: bool = false,
    model_completion_index: usize = 0,
    model_completion_window_start: usize = 0,
    model_completion_anchor_current: bool = false,
    model_picker_stage: ModelPickerStage = .model,
    model_picker_pending_model: std.ArrayList(u8) = .empty,
    model_picker_effort_index: usize = 0,
    /// The effort step's preselected index, the level the model runs at for
    /// the saved effort, while that level is still the one shown and the
    /// person typed none; null once a level is typed or completed. A pick of
    /// it keeps the saved effort.
    model_picker_effort_preselect: ?usize = null,
    model_picker_effort_window_start: usize = 0,
    model_picker_fast_index: usize = 0,
    model_picker_fast_window_start: usize = 0,
    provider_picker_stage: ProviderPickerStage = .provider,
    provider_picker_pending_provider: std.ArrayList(u8) = .empty,
    provider_picker_pending_method: std.ArrayList(u8) = .empty,
    provider_column_index: usize = 0,
    provider_column_window_start: usize = 0,
    method_column_index: usize = 0,
    method_column_window_start: usize = 0,
    team_column_index: usize = 0,
    team_column_window_start: usize = 0,
    key_source_column_index: usize = 0,
    key_source_column_window_start: usize = 0,
    file_completion: file_completion_state.State = .{},
    // The ordinal is meaningful only within file_completion's presented rows.
    file_completion_index: usize = 0,
    file_completion_window_start: usize = 0,
    file_picker_episode_seen: bool = false,
    file_listing_wait: FileListingWait = .{},

    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.file_completion.initInto();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.file_completion.deinit(alloc);
        self.copy_completion_storage.deinit(alloc);
        self.copy_completion_all_labels.deinit(alloc);
        self.copy_completion_labels.deinit(alloc);
        self.model_picker_pending_model.deinit(alloc);
        self.provider_picker_pending_provider.deinit(alloc);
        self.provider_picker_pending_method.deinit(alloc);
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            // The child's owner already restored its defaults.
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    pub fn resetInlinePickerEpisode(self: *State) void {
        self.file_completion.invalidate();
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.copy_completion_index = 0;
        self.copy_completion_window_start = 0;
        self.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.copy_snapshot_count = null;
        self.copy_snapshot_stale = false;
        self.inline_picker_suppression = null;
    }

    pub fn resetInlinePickerForHistoryRecall(self: *State, editor: *const editor_state.State) void {
        self.resetInlinePickerEpisode();
        self.inline_picker_suppression = suppressionForHistoryRecall(
            self.inlinePickerTriggerKind(editor),
        );
    }

    pub fn dismissInlinePicker(self: *State, kind: InlinePickerKind) void {
        if (kind == .file) self.file_completion.invalidate();
        self.inline_picker_suppression = .{ .dismissed_until_trigger_change = kind };
    }

    pub fn isInlinePickerDismissed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return switch (suppression) {
            .dismissed_until_trigger_change => |dismissed| dismissed == kind,
            .history_recall_until_edit => false,
        };
    }

    pub fn isInlinePickerSuppressed(self: *const State, kind: InlinePickerKind) bool {
        const suppression = self.inline_picker_suppression orelse return false;
        return suppression.kind() == kind;
    }

    pub fn reconcileInlinePickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        self.slash_completion_index = 0;
        self.slash_completion_window_start = 0;
        self.reconcileProviderPickerAfterEdit(editor);
        self.inline_picker_suppression = suppressionAfterEdit(
            self.inline_picker_suppression,
            self.inlinePickerTriggerKind(editor),
        );
    }

    /// An edit that breaks the committed provider or method token orphans the
    /// later columns: the text no longer names the choice they refine. Degrade
    /// to the provider column so the picker follows the text instead of dying.
    fn reconcileProviderPickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        if (self.provider_picker_stage == .provider) return;
        if (self.rawProviderPickerQuery(editor) != null) return;
        const trimmed = editor.input.items[leadingWhitespaceLen(editor.input.items)..];
        if (providerPickerPrefixLen(trimmed) == null) return;
        self.clearProviderPickerFlow();
    }

    pub fn resetFilePickerIndex(self: *State) void {
        self.file_completion_index = 0;
        self.file_completion_window_start = 0;
    }

    pub fn activeFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.isInlinePickerSuppressed(.file)) return null;
        return self.rawFilePickerQuery(editor);
    }

    pub fn activeCopyPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerSuppressed(.copy)) return null;
        return self.rawCopyPickerQuery(editor);
    }

    pub fn rawCopyPickerQuery(_: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        const items = editor.input.items;
        const start = leadingWhitespaceLen(items);
        const trimmed = items[start..];
        // The router runs only the lowercase command, so only it opens the picker.
        if (!std.mem.startsWith(u8, trimmed, "/copy")) return null;
        if (trimmed.len > 5 and trimmed[5] != ' ') return null;
        const token_start = start + @min(trimmed.len, 6);
        return .{ .stage = .model, .query = items[token_start..], .token_start = token_start };
    }

    /// Bind the picker to its replies until the composer is edited or cleared.
    /// It keeps each reply's length and hash, not its bytes, so its memory does
    /// not grow with the replies (RULES.md R3.7). The hash only tells a changed
    /// reply apart and guards no secret: a collision copies another target of
    /// the same replies.
    pub fn reconcileCopySnapshot(self: *State, agent: usize, replies: []const []const u8) bool {
        std.debug.assert(replies.len <= self.copy_snapshot_lengths.len);
        if (self.copy_snapshot_count == null) {
            for (replies, 0..) |reply, i| {
                self.copy_snapshot_lengths[i] = reply.len;
                self.copy_snapshot_hashes[i] = std.hash.Wyhash.hash(0, reply);
            }
            self.copy_snapshot_count = replies.len;
            self.copy_snapshot_agent = agent;
            self.copy_snapshot_stale = false;
            return true;
        }
        if (self.copy_snapshot_stale) return false;
        const same = self.copy_snapshot_agent == agent and self.copy_snapshot_count.? == replies.len and for (replies, 0..) |reply, i| {
            if (reply.len != self.copy_snapshot_lengths[i] or std.hash.Wyhash.hash(0, reply) != self.copy_snapshot_hashes[i]) break false;
        } else true;
        if (!same) self.copy_snapshot_stale = true;
        return same;
    }

    pub fn revealStaleCopyPicker(self: *State) void {
        if (self.isInlinePickerSuppressed(.copy)) self.inline_picker_suppression = null;
    }

    pub fn activeModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerSuppressed(.model)) return null;
        return self.rawModelPickerQuery(editor);
    }

    pub fn activeProviderPickerQuery(self: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        if (self.isInlinePickerDismissed(.provider)) return null;
        return self.rawProviderPickerQuery(editor);
    }

    pub fn activeInlineSkillQuery(self: *const State, editor: *const editor_state.State) ?InlineSkillQuery {
        if (self.isInlinePickerSuppressed(.skill)) return null;
        return findInlineSkillQuery(editor.input.items, editor.cursor);
    }

    pub fn activeInlineSlashQuery(self: *const State, editor: *const editor_state.State) ?InlineSlashQuery {
        if (self.isInlinePickerSuppressed(.slash)) return null;
        return findInlineSlashQuery(editor.input.items, editor.cursor);
    }

    fn rawFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.rawModelPickerQuery(editor) != null) return null;
        if (self.rawCopyPickerQuery(editor) != null) return null;
        if (self.rawProviderPickerQuery(editor) != null) return null;
        const command_text = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (tokenMatchesAt(command_text, 0, "/mcp")) return null;
        if (tokenMatchesAt(command_text, 0, "/hook")) return null;
        if (tokenMatchesAt(command_text, 0, "/hooks")) return null;
        return findFilePickerQuery(editor.input.items, editor.cursor);
    }

    pub fn inlinePickerTriggerKind(self: *const State, editor: *const editor_state.State) ?InlinePickerKind {
        if (self.rawModelPickerQuery(editor) != null) return .model;
        if (self.rawCopyPickerQuery(editor) != null) return .copy;
        if (self.rawProviderPickerQuery(editor) != null) return .provider;
        if (self.rawFilePickerQuery(editor) != null) return .file;
        if (findInlineSkillQuery(editor.input.items, editor.cursor) != null) return .skill;
        if (findInlineSlashQuery(editor.input.items, editor.cursor) != null) return .slash;
        const trimmed = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '/') return .slash;
        return null;
    }

    fn rawModelPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        // The router runs only the lowercase commands, so only they open these pickers.
        if (std.mem.startsWith(u8, trimmed, effort_prefix)) return .{
            .stage = .effort,
            .command = .effort,
            .query = trimmed[effort_prefix.len..],
            .token_start = trim_start + effort_prefix.len,
        };
        const prefix = "/model ";
        if (!std.mem.startsWith(u8, trimmed, prefix)) return null;

        switch (self.model_picker_stage) {
            .model => return .{
                .stage = .model,
                .query = trimmed[prefix.len..],
                .token_start = trim_start + prefix.len,
            },
            .effort => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .effort) orelse return null;
                return .{
                    .stage = .effort,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
            .fast => {
                const token_start = modelPickerTokenStart(trimmed, self.model_picker_pending_model.items, .fast) orelse return null;
                return .{
                    .stage = .fast,
                    .query = trimmed[token_start..],
                    .token_start = trim_start + token_start,
                };
            },
        }
    }

    fn rawProviderPickerQuery(self: *const State, editor: *const editor_state.State) ?ProviderPickerQuery {
        const items = editor.input.items;
        const trim_start = leadingWhitespaceLen(items);
        const trimmed = items[trim_start..];
        const prefix_len = providerPickerPrefixLen(trimmed) orelse return null;

        const stage = self.provider_picker_stage;
        if (stage == .provider) return .{
            .stage = .provider,
            .prefix = trimmed[0..prefix_len],
            .query = trimmed[prefix_len..],
            .token_start = trim_start + prefix_len,
        };

        const method: ?[]const u8 = switch (stage) {
            .team, .key_source, .api_key => self.provider_picker_pending_method.items,
            .provider, .method => null,
        };
        const token_start = providerPickerTokenStart(
            trimmed,
            prefix_len,
            self.provider_picker_pending_provider.items,
            method,
        ) orelse return null;
        return .{
            .stage = stage,
            .prefix = trimmed[0..prefix_len],
            .query = trimmed[token_start..],
            .token_start = trim_start + token_start,
        };
    }

    /// The composer text changed, so whichever column is open no longer has a
    /// trustworthy highlighted row.
    pub fn resetActiveCompletionIndex(self: *State) void {
        self.copy_completion_index = 0;
        self.copy_completion_window_start = 0;
        self.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.copy_snapshot_count = null;
        self.copy_snapshot_stale = false;
        self.resetActiveModelPickerIndex();
        self.resetActiveProviderPickerIndex();
    }

    fn resetActiveProviderPickerIndex(self: *State) void {
        switch (self.provider_picker_stage) {
            .provider => {
                self.provider_column_index = 0;
                self.provider_column_window_start = 0;
            },
            .method => {
                self.method_column_index = 0;
                self.method_column_window_start = 0;
            },
            .team => {
                self.team_column_index = 0;
                self.team_column_window_start = 0;
            },
            .key_source => {
                self.key_source_column_index = 0;
                self.key_source_column_window_start = 0;
            },
            .api_key => {},
        }
    }

    /// Records the tokens already committed to the composer so the later
    /// columns can anchor under their own argument. Leaves prior state intact
    /// when the copy fails.
    pub fn beginProviderPickerFlow(
        self: *State,
        alloc: Allocator,
        provider: []const u8,
        method: []const u8,
        stage: ProviderPickerStage,
    ) Allocator.Error!void {
        const stable_provider = try alloc.dupe(u8, provider);
        defer alloc.free(stable_provider);
        const stable_method = try alloc.dupe(u8, method);
        defer alloc.free(stable_method);

        try self.provider_picker_pending_provider.ensureTotalCapacity(alloc, stable_provider.len);
        try self.provider_picker_pending_method.ensureTotalCapacity(alloc, stable_method.len);
        self.provider_picker_pending_provider.clearRetainingCapacity();
        self.provider_picker_pending_provider.appendSliceAssumeCapacity(stable_provider);
        self.provider_picker_pending_method.clearRetainingCapacity();
        self.provider_picker_pending_method.appendSliceAssumeCapacity(stable_method);
        self.provider_picker_stage = stage;
        // A column is entered with nothing typed, so a highlight left over from
        // an earlier visit would point at an unrelated row.
        self.resetActiveProviderPickerIndex();
    }

    pub fn clearProviderPickerFlow(self: *State) void {
        self.provider_picker_stage = .provider;
        self.provider_picker_pending_provider.clearRetainingCapacity();
        self.provider_picker_pending_method.clearRetainingCapacity();
        self.provider_column_index = 0;
        self.provider_column_window_start = 0;
        self.method_column_index = 0;
        self.method_column_window_start = 0;
        self.team_column_index = 0;
        self.team_column_window_start = 0;
        self.key_source_column_index = 0;
        self.key_source_column_window_start = 0;
    }

    pub fn isModelShapedInput(self: *const State, editor: *const editor_state.State) bool {
        return isBareModelCommandAtCursor(editor) or self.rawModelPickerQuery(editor) != null;
    }

    fn resetActiveModelPickerIndex(self: *State) void {
        switch (self.model_picker_stage) {
            .model => {
                self.model_completion_index = 0;
                self.model_completion_window_start = 0;
                self.model_completion_anchor_current = false;
                // The `/effort ` column reads the effort highlight with no
                // `/model` flow open; `/model` sets it again on its effort stage.
                self.model_picker_effort_index = 0;
                self.model_picker_effort_window_start = 0;
            },
            .effort => {
                self.model_picker_effort_index = 0;
                self.model_picker_effort_window_start = 0;
            },
            .fast => {
                self.model_picker_fast_index = 0;
                self.model_picker_fast_window_start = 0;
            },
        }
    }

    pub fn beginModelPickerFlow(
        self: *State,
        alloc: Allocator,
        model: []const u8,
        effort_index: usize,
        fast_mode: bool,
        ultrafast_mode: bool,
        stage: ModelPickerStage,
    ) Allocator.Error!void {
        const stable_model = try alloc.dupe(u8, model);
        defer alloc.free(stable_model);

        try self.model_picker_pending_model.ensureTotalCapacity(alloc, stable_model.len);
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_pending_model.appendSliceAssumeCapacity(stable_model);
        self.model_picker_stage = stage;
        self.model_picker_effort_index = effort_index;
        self.model_picker_effort_preselect = null;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = if (ultrafast_mode) 2 else if (fast_mode) 1 else 0;
        self.model_picker_fast_window_start = 0;
    }

    pub fn clearModelPickerFlow(self: *State) void {
        self.model_picker_stage = .model;
        self.model_picker_pending_model.clearRetainingCapacity();
        self.model_picker_effort_index = 0;
        self.model_picker_effort_preselect = null;
        self.model_picker_effort_window_start = 0;
        self.model_picker_fast_index = 0;
        self.model_picker_fast_window_start = 0;
        self.model_completion_index = 0;
        self.model_completion_window_start = 0;
        self.model_completion_anchor_current = false;
    }

    pub fn hasPendingModelPickerSelection(self: *const State) bool {
        return self.model_picker_pending_model.items.len > 0;
    }

    pub fn selectedModelPickerEffortIndex(self: *const State) usize {
        return self.model_picker_effort_index;
    }

    pub fn selectedModelPickerSpeed(self: *const State) []const u8 {
        return model_picker_speed_options[self.model_picker_fast_index % model_picker_speed_options.len];
    }

    pub fn selectedModelPickerFast(self: *const State) bool {
        return std.mem.eql(u8, self.selectedModelPickerSpeed(), "fast");
    }
};

fn suppressionForHistoryRecall(trigger: ?InlinePickerKind) ?InlinePickerSuppression {
    const kind = trigger orelse return null;
    if (kind != .slash and kind != .copy) return null;
    return .{ .history_recall_until_edit = kind };
}

fn suppressionAfterEdit(
    current: ?InlinePickerSuppression,
    trigger: ?InlinePickerKind,
) ?InlinePickerSuppression {
    const suppression = current orelse return null;
    return switch (suppression) {
        .dismissed_until_trigger_change => |dismissed| if (trigger == dismissed)
            suppression
        else
            null,
        .history_recall_until_edit => null,
    };
}

pub fn isBareModelCommandAtCursor(editor: *const editor_state.State) bool {
    if (editor.cursor != editor.input.items.len) return false;
    const trimmed = std.mem.trimStart(u8, editor.input.items, " \t");
    return std.mem.eql(u8, trimmed, "/model");
}

pub fn isBareEffortCommandAtCursor(editor: *const editor_state.State) bool {
    if (editor.cursor != editor.input.items.len) return false;
    const trimmed = std.mem.trimStart(u8, editor.input.items, " \t");
    return std.mem.eql(u8, trimmed, effort_prefix[0 .. effort_prefix.len - 1]);
}

/// Copies the options `query` keeps into `out`, in order, as every fx menu
/// filters (`fuzzy_match.Filter`).
pub fn filterCompletionLabels(query: []const u8, options: []const []const u8, out: [][]const u8) usize {
    const kept: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = options, .query = query }, options.len);
    var count: usize = 0;
    for (options, 0..) |option, position| {
        if (count >= out.len) break;
        if (kept.keeps(position)) {
            out[count] = option;
            count += 1;
        }
    }
    return count;
}

/// Compacts `labels` and its parallel `annotations` in place to the entries
/// matching `query`, keeping the two arrays aligned.
pub fn filterAnnotatedLabels(
    query: []const u8,
    labels: [][]const u8,
    annotations: [][]const u8,
    count: usize,
) usize {
    // `init` reads every label before any moves, and the loop only writes
    // at or below the label it reads next.
    const keep: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = labels[0..count], .query = query }, count);
    var kept: usize = 0;
    for (0..count) |i| {
        if (!keep.keeps(i)) continue;
        labels[kept] = labels[i];
        annotations[kept] = annotations[i];
        kept += 1;
    }
    return kept;
}

/// `filterAnnotatedLabels` for a list whose rows say what each label is: a kept
/// label takes its annotation and its row along, so the two never drift apart.
pub fn filterAnnotatedLabelRows(
    comptime Row: type,
    query: []const u8,
    labels: [][]const u8,
    annotations: [][]const u8,
    rows: []Row,
    count: usize,
) usize {
    // Same walk as `filterAnnotatedLabels`: `init` reads every label before
    // any moves, and the loop only writes at or below the label it reads next.
    const keep: fuzzy_match.Filter(fuzzy_match.LabelMatches) = .init(.{ .labels = labels[0..count], .query = query }, count);
    var kept: usize = 0;
    for (0..count) |i| {
        if (!keep.keeps(i)) continue;
        labels[kept] = labels[i];
        annotations[kept] = annotations[i];
        rows[kept] = rows[i];
        kept += 1;
    }
    return kept;
}

pub fn isFilePickerTerminator(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\n' or byte == '\r';
}

fn leadingWhitespaceLen(bytes: []const u8) usize {
    var index: usize = 0;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}

fn findFilePickerQuery(items: []const u8, cursor: usize) ?FilePickerQuery {
    return file_picker_path.query_at(items, cursor);
}

fn findInlineSkillQuery(items: []const u8, cursor: usize) ?InlineSkillQuery {
    if (cursor != items.len) return null;

    var index = cursor;
    while (index > 0) {
        const byte = items[index - 1];
        if (isFilePickerTerminator(byte)) return null;
        index -= 1;
        if (byte != '$') continue;
        if (file_picker_path.contains_position(items, index)) return null;
        return .{
            .query = items[index + 1 .. cursor],
            .dollar_offset = index,
            .token_start = index + 1,
        };
    }
    return null;
}

fn findInlineSlashQuery(items: []const u8, cursor: usize) ?InlineSlashQuery {
    if (cursor != items.len) return null;

    var token_start = cursor;
    while (token_start > 0 and !isFilePickerTerminator(items[token_start - 1])) {
        token_start -= 1;
    }
    if (token_start == 0 or token_start + 1 >= cursor or items[token_start] != '/') return null;
    if (std.mem.trim(u8, items[0..token_start], " \t\r\n").len == 0) return null;

    return .{ .prefix = items[token_start..cursor] };
}

fn modelPickerTokenStart(trimmed: []const u8, model: []const u8, stage: ModelPickerStage) ?usize {
    const prefix = "/model ";
    if (!std.mem.startsWith(u8, trimmed, prefix)) return null;
    if (model.len == 0) return null;

    const after_prefix = trimmed[prefix.len..];
    if (after_prefix.len < model.len or !std.mem.eql(u8, after_prefix[0..model.len], model)) return null;

    const after_model = prefix.len + model.len;
    if (stage == .effort) return skipPickerSpaces(trimmed, after_model);

    const effort_start = skipPickerSpaces(trimmed, after_model);
    if (effort_start >= trimmed.len) return null;

    var effort_end = effort_start;
    while (effort_end < trimmed.len and trimmed[effort_end] != ' ' and trimmed[effort_end] != '\t') : (effort_end += 1) {}
    return skipPickerSpaces(trimmed, effort_end);
}

fn providerPickerPrefixLen(trimmed: []const u8) ?usize {
    for (provider_picker_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) return prefix.len;
    }
    return null;
}

/// Walks past the tokens the picker already committed. Matching them verbatim
/// rather than scanning for whitespace keeps the anchor correct even when an
/// option label is not a single word.
fn providerPickerTokenStart(
    trimmed: []const u8,
    prefix_len: usize,
    provider: []const u8,
    method: ?[]const u8,
) ?usize {
    if (provider.len == 0) return null;
    const after_prefix = trimmed[prefix_len..];
    if (!tokenMatchesAt(after_prefix, 0, provider)) return null;

    const cursor = skipPickerSpaces(trimmed, prefix_len + provider.len);
    const wanted_method = method orelse return cursor;
    if (wanted_method.len == 0) return null;
    if (!tokenMatchesAt(trimmed, cursor, wanted_method)) return null;
    return skipPickerSpaces(trimmed, cursor + wanted_method.len);
}

/// True when `token` sits at `start` as a whole word. Without the boundary
/// check a committed `vercel` would also claim `vercelfoo`, re-anchoring the
/// picker mid-token in text that no longer names the choice.
fn tokenMatchesAt(bytes: []const u8, start: usize, token: []const u8) bool {
    if (bytes.len - start < token.len) return false;
    if (!std.mem.eql(u8, bytes[start..][0..token.len], token)) return false;
    const end = start + token.len;
    return end == bytes.len or bytes[end] == ' ' or bytes[end] == '\t';
}

fn skipPickerSpaces(bytes: []const u8, start: usize) usize {
    var index = start;
    while (index < bytes.len and (bytes[index] == ' ' or bytes[index] == '\t')) : (index += 1) {}
    return index;
}

test "picker deinit releases owned text and restores declared defaults" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.model_picker_pending_model.appendSlice(alloc, "model");
    try state.provider_picker_pending_provider.appendSlice(alloc, "provider");
    try state.provider_picker_pending_method.appendSlice(alloc, "method");
    state.model_picker_stage = .fast;
    state.provider_picker_stage = .api_key;
    state.slash_completion_index = 7;
    state.inline_picker_suppression = .{ .history_recall_until_edit = .slash };
    state.file_completion.active = true;
    state.file_completion.episode = 51;
    state.deinit(alloc);
    const state_info = @typeInfo(State).@"struct";
    inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
        if (comptime std.mem.eql(u8, field_name, "file_completion")) {
            const child_info = @typeInfo(file_completion_state.State).@"struct";
            inline for (child_info.field_names, child_info.field_types, child_info.field_attrs) |child_name, child_type, child_attrs| {
                if (comptime std.mem.eql(u8, child_name, "raw_query") or std.mem.eql(u8, child_name, "lookup_query")) continue;
                try std.testing.expectEqualDeep(child_attrs.defaultValue(child_type).?, @field(state.file_completion, child_name));
            }
        } else {
            try std.testing.expectEqualDeep(field_attrs.defaultValue(field_type).?, @field(state, field_name));
        }
    }
    state.deinit(alloc);
}

test "picker state resolves model file skill and slash queries" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/model gpt");
    const model_query = state.activeModelPickerQuery(&editor).?;
    try std.testing.expectEqual(ModelPickerStage.model, model_query.stage);
    try std.testing.expectEqualStrings("gpt", model_query.query);

    try editor.setText(alloc, "open (@src/main.zig");
    const file_query = state.activeFilePickerQuery(&editor).?;
    try std.testing.expectEqualStrings("src/main.zig", file_query.query);

    try editor.setText(alloc, "use $blueprint");
    try std.testing.expectEqualStrings("blueprint", state.activeInlineSkillQuery(&editor).?.query);

    try editor.setText(alloc, "then /help");
    try std.testing.expectEqualStrings("/help", state.activeInlineSlashQuery(&editor).?.prefix);
}

test "skill query binds the nearest dollar anywhere at the cursor" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    const cases = [_]struct {
        input: []const u8,
        query: []const u8,
        dollar_offset: usize,
    }{
        .{ .input = "$", .query = "", .dollar_offset = 0 },
        .{ .input = "$blue", .query = "blue", .dollar_offset = 0 },
        .{ .input = "use $", .query = "", .dollar_offset = "use ".len },
        .{ .input = "price$100", .query = "100", .dollar_offset = "price".len },
        .{ .input = "one$two$three", .query = "three", .dollar_offset = "one$two".len },
    };

    for (cases) |case| {
        try editor.setText(alloc, case.input);
        const maybe_query = state.activeInlineSkillQuery(&editor);
        try std.testing.expect(maybe_query != null);
        const query = maybe_query.?;
        try std.testing.expectEqualStrings(case.query, query.query);
        try std.testing.expectEqual(case.dollar_offset, query.dollar_offset);
        try std.testing.expectEqual(case.dollar_offset + 1, query.token_start);
    }

    try editor.setText(alloc, "price$100 tail");
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);
    _ = editor.setCursor("price$10".len);
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);
}

test "copy picker opens only for the lowercase command that runs" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);
    for ([_][]const u8{ "/COPY", "/COPY ", "/Copy all", "/cOpY code" }) |text| {
        try editor.setText(alloc, text);
        try std.testing.expect(state.rawCopyPickerQuery(&editor) == null);
        try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
    }
    try editor.setText(alloc, "/copy all");
    try std.testing.expectEqualStrings("all", state.activeCopyPickerQuery(&editor).?.query);
}

test "model, effort, and provider pickers open only for the lowercase commands that run" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);
    for ([_][]const u8{ "/MODEL ", "/Model gpt", "/EFFORT ", "/Effort high", "/PROVIDER ", "/Login " }) |text| {
        try editor.setText(alloc, text);
        try std.testing.expect(state.activeModelPickerQuery(&editor) == null);
        try std.testing.expect(state.activeProviderPickerQuery(&editor) == null);
        try std.testing.expect(!state.isModelShapedInput(&editor));
    }
    for ([_][]const u8{ "/MODEL", "/Model", "/EFFORT", "/Effort" }) |text| {
        try editor.setText(alloc, text);
        try std.testing.expect(!isBareModelCommandAtCursor(&editor));
        try std.testing.expect(!isBareEffortCommandAtCursor(&editor));
    }
    try editor.setText(alloc, "/model");
    try std.testing.expect(isBareModelCommandAtCursor(&editor));
    try editor.setText(alloc, "/effort");
    try std.testing.expect(isBareEffortCommandAtCursor(&editor));
    try editor.setText(alloc, "/login ");
    try std.testing.expect(state.activeProviderPickerQuery(&editor) != null);

    try state.beginModelPickerFlow(alloc, "openai/gpt-5", 2, false, false, .effort);
    try editor.setText(alloc, "/MODEL openai/gpt-5 ");
    try std.testing.expect(state.activeModelPickerQuery(&editor) == null);
    try editor.setText(alloc, "/model openai/gpt-5 ");
    try std.testing.expectEqual(ModelPickerStage.effort, state.activeModelPickerQuery(&editor).?.stage);
}

test "copy history recall suppresses its picker until edit" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);
    for ([_][]const u8{ "/copy", "/copy target" }) |text| {
        try editor.setText(alloc, text);
        state.resetInlinePickerForHistoryRecall(&editor);
        try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
        try std.testing.expect(!state.isInlinePickerDismissed(.copy));
        state.reconcileInlinePickerAfterEdit(&editor);
        try std.testing.expect(state.activeCopyPickerQuery(&editor) != null);
    }
}

test "copy picker recognizes bare and filtered input and dismisses until trigger changes" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/copy");
    try std.testing.expectEqualStrings("", state.activeCopyPickerQuery(&editor).?.query);
    try std.testing.expectEqual(InlinePickerKind.copy, state.inlinePickerTriggerKind(&editor).?);
    try editor.setText(alloc, "/copy code");
    try std.testing.expectEqualStrings("code", state.activeCopyPickerQuery(&editor).?.query);
    state.dismissInlinePicker(.copy);
    try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
    try editor.setText(alloc, "/cop");
    state.reconcileInlinePickerAfterEdit(&editor);
    try editor.setText(alloc, "/copy @file");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(state.activeCopyPickerQuery(&editor) != null);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    try editor.setText(alloc, "/copying");
    try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
}

test "model picker query takes precedence over file syntax" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/model @provider");
    try std.testing.expect(state.activeModelPickerQuery(&editor) != null);
    try std.testing.expectEqual(@as(?FilePickerQuery, null), state.activeFilePickerQuery(&editor));
}

test "MCP arguments stay literal while ordinary file queries remain eligible" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    const literal_inputs = [_][]const u8{
        "/mcp add memory npx -y @modelcontextprotocol/server-memory@2026.8.31",
        " \t/mcp\tadd memory npx @scope/package",
        "\n/mcp add memory npx @scope/package",
    };
    for (literal_inputs) |input| {
        try editor.setText(alloc, input);
        try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
        try std.testing.expect(state.inlinePickerTriggerKind(&editor) != .file);
        _ = editor.setCursor(input.len - 1);
        try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    }

    const file_inputs = [_][]const u8{
        "read @src/main.zig",
        "/mcpx @src/main.zig",
        "explain /mcp @src/main.zig",
        "/review @src/main.zig",
    };
    for (file_inputs) |input| {
        try editor.setText(alloc, input);
        try std.testing.expectEqualStrings("src/main.zig", state.activeFilePickerQuery(&editor).?.query);
        try std.testing.expectEqual(InlinePickerKind.file, state.inlinePickerTriggerKind(&editor).?);
    }
}

test "MCP argument edits and history do not retain file picker ownership" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "read @scope/package");
    state.dismissInlinePicker(.file);
    try editor.setText(alloc, "/mcp add memory npx @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerSuppressed(.file));
    state.resetInlinePickerForHistoryRecall(&editor);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    try std.testing.expect(state.inlinePickerTriggerKind(&editor) != .file);

    try editor.setText(alloc, "read @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqualStrings("scope/package", state.activeFilePickerQuery(&editor).?.query);
}

test "picker dismissal lasts for one trigger episode" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "use $blueprint");
    state.dismissInlinePicker(.skill);
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);

    try editor.setText(alloc, "use $blueprintx");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(state.isInlinePickerDismissed(.skill));

    try editor.setText(alloc, "use blueprint ");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerDismissed(.skill));
}

test "file picker state transitions activation dismissal and recovery" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "plain text");
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    try editor.setText(alloc, "@");
    try std.testing.expectEqualStrings("", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@./scoped/@types");
    try std.testing.expectEqualStrings("./scoped/@types", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@\"./space dir/item");
    const quoted = state.activeFilePickerQuery(&editor).?;
    try std.testing.expect(quoted.quoted);
    try std.testing.expectEqualStrings("./space dir/item", quoted.query);

    state.dismissInlinePicker(.file);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    try editor.setText(alloc, "@\"./space dir/item.txt");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(state.isInlinePickerDismissed(.file));

    try editor.setText(alloc, "plain text");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerDismissed(.file));

    try editor.setText(alloc, "@~/Downloads");
    try std.testing.expectEqualStrings("~/Downloads", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@~/Downloads/file.txt ");
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
}

test "model picker flow accepts aliased pending model input" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginModelPickerFlow(alloc, "openai/gpt-5", 2, false, false, .effort);
    const aliased_model = state.model_picker_pending_model.items;
    try state.beginModelPickerFlow(alloc, aliased_model, 3, true, false, .fast);

    try std.testing.expectEqual(ModelPickerStage.fast, state.model_picker_stage);
    try std.testing.expectEqualStrings("openai/gpt-5", state.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 3), state.selectedModelPickerEffortIndex());
    try std.testing.expectEqualStrings("fast", state.selectedModelPickerSpeed());
    try state.beginModelPickerFlow(alloc, aliased_model, 3, false, true, .fast);
    try std.testing.expectEqualStrings("ultrafast", state.selectedModelPickerSpeed());
}

test "model picker flow preserves state when allocation fails" {
    const alloc = testing_allocator.no_resize;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginModelPickerFlow(alloc, "old", 2, false, false, .effort);

    var failing = std.testing.FailingAllocator.init(alloc, .{
        .fail_index = 1,
        .resize_fail_index = 0,
    });
    var large_model: [4096]u8 = undefined;
    @memset(&large_model, 'x');
    try std.testing.expectError(
        error.OutOfMemory,
        state.beginModelPickerFlow(
            failing.allocator(),
            &large_model,
            5,
            true,
            false,
            .fast,
        ),
    );

    try std.testing.expectEqual(ModelPickerStage.effort, state.model_picker_stage);
    try std.testing.expectEqualStrings("old", state.model_picker_pending_model.items);
    try std.testing.expectEqual(@as(usize, 2), state.model_picker_effort_index);
    try std.testing.expect(!state.selectedModelPickerFast());
}

test "completion label filtering is trimmed and case insensitive" {
    const options = [_][]const u8{ "High", "xhigh", "max" };
    var matches: [options.len][]const u8 = undefined;
    const count = filterCompletionLabels(" H ", &options, &matches);

    try std.testing.expectEqual(@as(usize, 2), count);
    try std.testing.expectEqualStrings("High", matches[0]);
    try std.testing.expectEqualStrings("xhigh", matches[1]);
}

test "provider picker opens on both command aliases and keeps the typed one" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    for (provider_picker_prefixes) |prefix| {
        try editor.setText(alloc, prefix);
        const query = state.activeProviderPickerQuery(&editor).?;
        try std.testing.expectEqual(ProviderPickerStage.provider, query.stage);
        try std.testing.expectEqualStrings(prefix, query.prefix);
        try std.testing.expectEqualStrings("", query.query);
        try std.testing.expectEqual(prefix.len, query.token_start);
        try std.testing.expectEqual(InlinePickerKind.provider, state.inlinePickerTriggerKind(&editor).?);
    }

    try editor.setText(alloc, "/provider gro");
    try std.testing.expectEqualStrings("gro", state.activeProviderPickerQuery(&editor).?.query);
}

test "provider picker columns anchor under the argument they belong to" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginProviderPickerFlow(alloc, "vercel", "", .method);
    try editor.setText(alloc, "/provider vercel ");
    const method = state.activeProviderPickerQuery(&editor).?;
    try std.testing.expectEqual(ProviderPickerStage.method, method.stage);
    try std.testing.expectEqual("/provider vercel ".len, method.token_start);
    try std.testing.expectEqualStrings("", method.query);

    try state.beginProviderPickerFlow(alloc, "vercel", "account", .team);
    try editor.setText(alloc, "/provider vercel account acme");
    const team = state.activeProviderPickerQuery(&editor).?;
    try std.testing.expectEqual(ProviderPickerStage.team, team.stage);
    try std.testing.expectEqual("/provider vercel account ".len, team.token_start);
    try std.testing.expectEqualStrings("acme", team.query);

    // Editing away the committed token retires the column instead of anchoring
    // the list under text that no longer names the choice.
    try editor.setText(alloc, "/provider codex account acme");
    try std.testing.expect(state.activeProviderPickerQuery(&editor) == null);
}

test "provider picker takes the composer back from the file and slash pickers" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/provider @vercel");
    try std.testing.expect(state.activeProviderPickerQuery(&editor) != null);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    state.dismissInlinePicker(.provider);
    try std.testing.expect(state.activeProviderPickerQuery(&editor) == null);
}

test "clearing the provider picker flow returns the picker to the provider column" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginProviderPickerFlow(alloc, "vercel", "account", .team);
    state.team_column_index = 3;
    try std.testing.expect(state.provider_picker_pending_provider.items.len > 0);

    state.clearProviderPickerFlow();
    try std.testing.expectEqual(ProviderPickerStage.provider, state.provider_picker_stage);
    try std.testing.expectEqual(@as(usize, 0), state.team_column_index);
    try std.testing.expect(state.provider_picker_pending_provider.items.len == 0);
}

test "annotation filtering keeps labels and annotations aligned" {
    var labels = [_][]const u8{ "vercel", "codex", "grok" };
    var annotations = [_][]const u8{ "current", "", "" };

    try std.testing.expectEqual(@as(usize, 3), filterAnnotatedLabels("", &labels, &annotations, 3));

    const count = filterAnnotatedLabels("ok", &labels, &annotations, 3);
    try std.testing.expectEqual(@as(usize, 1), count);
    try std.testing.expectEqualStrings("grok", labels[0]);
    try std.testing.expectEqualStrings("", annotations[0]);
}

test "editing a committed token degrades the provider picker to the provider column" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginProviderPickerFlow(alloc, "vercel", "", .method);
    try editor.setText(alloc, "/provider verc");
    state.reconcileInlinePickerAfterEdit(&editor);

    const query = state.activeProviderPickerQuery(&editor).?;
    try std.testing.expectEqual(ProviderPickerStage.provider, query.stage);
    try std.testing.expectEqualStrings("verc", query.query);

    // Unrelated text leaves the flow alone; clearing the composer resets it
    // through clearCurrent instead.
    try state.beginProviderPickerFlow(alloc, "vercel", "", .method);
    try editor.setText(alloc, "hello world");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqual(ProviderPickerStage.method, state.provider_picker_stage);
}

test "committed tokens only match at word boundaries" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try state.beginProviderPickerFlow(alloc, "vercel", "", .method);
    try editor.setText(alloc, "/provider vercelfoo bar");
    try std.testing.expect(state.rawProviderPickerQuery(&editor) == null);

    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqual(ProviderPickerStage.provider, state.provider_picker_stage);
}

test "folder listing wait spans one tick and is skipped after a slow listing" {
    var wait: FileListingWait = .{};
    try std.testing.expect(!wait.hold(false, 100));
    // Keystrokes during one listing share the first keystroke's wait.
    try std.testing.expect(wait.hold(true, 100));
    try std.testing.expect(wait.hold(true, 100 + FileListingWait.hold_ms - 1));
    try std.testing.expect(wait.active(100 + FileListingWait.hold_ms - 1));
    // A listing that outlasts the wait paints at once from then on.
    try std.testing.expect(!wait.hold(true, 100 + FileListingWait.hold_ms));
    try std.testing.expect(!wait.hold(true, 140));
    try std.testing.expect(!wait.active(140));
    try std.testing.expect(!wait.hold(false, 141));
    // The folder was slow, so the next keystroke does not wait for it, but
    // the listing is still watched for its first tick.
    try std.testing.expect(!wait.hold(true, 200));
    try std.testing.expect(!wait.active(200));
    try std.testing.expect(wait.measuring(200 + FileListingWait.hold_ms - 1));
    try std.testing.expect(!wait.measuring(200 + FileListingWait.hold_ms));
    // A listing that finishes within the wait turns waiting back on.
    try std.testing.expect(!wait.hold(false, 202));
    try std.testing.expect(wait.hold(true, 300));
    try std.testing.expect(!wait.hold(false, 301));
    try std.testing.expect(wait.hold(true, 400));
    // A clock that steps backwards ends the wait.
    try std.testing.expect(!wait.hold(true, 350));
}
