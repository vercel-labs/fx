const std = @import("std");
const file_picker_path = @import("file_picker_path.zig");
const file_completion_state = @import("file_completion_state.zig");
const recent_files = @import("recent_files.zig");
const editor_state = @import("editor_state.zig");
const fuzzy_match = @import("../shared/fuzzy_match.zig");
const types = @import("../shared/types.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_provider = @import("../config/model_provider.zig");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");
const picker_columns = @import("picker_columns.zig");
const mention_picker = @import("mention_picker.zig");

const Allocator = std.mem.Allocator;
const mentions_enabled = experiment_build.native and !host_target.is_wasm;

pub const ModelPickerStage = picker_columns.ModelPickerStage;
pub const ProviderPickerStage = picker_columns.ProviderPickerStage;

pub const InlinePickerKind = enum {
    slash,
    model,
    copy,
    provider,
    file,
    skill,
};

/// The level an untouched Enter wrote into the `/model` text, and that text.
const UntouchedEffort = struct {
    level: types.ReasoningEffort,
    text_len: usize,
    text_hash: u64,

    pub fn of(level: types.ReasoningEffort, text: []const u8) UntouchedEffort {
        return .{ .level = level, .text_len = text.len, .text_hash = std.hash.Wyhash.hash(0, text) };
    }

    /// The text still starts with the text the level was written in, so
    /// only the speed query after it changed.
    pub fn holds(self: UntouchedEffort, text: []const u8) bool {
        if (text.len < self.text_len) return false;
        return std.hash.Wyhash.hash(0, text[0..self.text_len]) == self.text_hash;
    }
};

pub const model_picker_speed_options = [_][]const u8{ "normal", "fast", "ultrafast" };

/// `/copy` and its picker read at most this many of the newest replies.
pub const max_copy_replies = 3;

/// The composer text that opens the effort column for the current model.
pub const effort_prefix = "/effort ";
/// The composer text that opens the `/model` columns.
const model_prefix = "/model ";

/// `/login` is an alias of `/provider`: both open the same columnar picker.
/// Typed text keeps whichever spelling the user wrote; executing the bare
/// command reseeds the composer with the canonical `/provider ` prefix.
pub const provider_prefix = "/provider ";
pub const login_prefix = "/login ";
const provider_picker_prefixes = [_][]const u8{ provider_prefix, login_prefix };

/// The command a model picker query belongs to. `/effort ` opens the effort
/// column of `/model` on its own, for the current model.
pub const ModelPickerCommand = enum { model, effort };

pub const ModelPickerQuery = struct {
    stage: ModelPickerStage,
    query: []const u8,
    token_start: usize,
    command: ModelPickerCommand = .model,
    /// The catalog id the text picked, in the effort and speed columns of
    /// `/model`. Borrows the catalog's storage.
    model: []const u8 = "",
    /// The level the text picked, in the speed column.
    effort: types.ReasoningEffort = .auto,
    /// The picked model's capabilities, from the one read that chose the
    /// column, so the column and the pick never see two catalogs.
    capabilities: model_capabilities.Capabilities = .{},
};

/// A `/model ` or `/effort ` command in the composer, before its columns are
/// read: the words after `args_start` say which column is active.
const ModelCommand = struct {
    command: ModelPickerCommand,
    args_start: usize,
};

/// A `/provider ` or `/login ` command in the composer, before its columns
/// are read: the words after `args_start` say which column is active.
pub const ProviderCommand = struct {
    /// The alias the person typed, kept verbatim so rewriting the composer
    /// does not swap one alias for the other.
    prefix: []const u8,
    args_start: usize,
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

/// The row a draft's `$` list highlights: the skill at `path`, in the list
/// of the `$` word that starts at `start`, with the list's first row shown.
const SkillHighlight = struct {
    start: usize,
    path: []const u8,
    window_start: usize,
};

/// What the lists of one draft hold: the row the person moved each list's
/// highlight to, and the replies and files its `/copy` and `@` lists are
/// bound to. It belongs to the draft, so it moves with the draft wherever
/// the draft goes (`composer_stash`), as the Esc hide record does
/// (`editor_state.State.hidden_list`): no other draft's list shows or takes
/// it. Call `deinit` with the allocator used by `State.highlightModel` and
/// the file picker.
pub const DraftLists = struct {
    slash_completion_index: usize = 0,
    slash_completion_window_start: usize = 0,
    /// The arrows moved the slash list's highlight since the text changed,
    /// so a list that starts on a row of its own, as `/theme` starts on the
    /// theme in use, keeps the row the person chose.
    slash_completion_moved: bool = false,
    copy_completion_index: usize = 0,
    copy_completion_window_start: usize = 0,
    copy_completion_moved: bool = false,
    copy_snapshot_lengths: [max_copy_replies]usize = @splat(0),
    copy_snapshot_hashes: [max_copy_replies]u64 = @splat(0),
    copy_snapshot_count: ?usize = null,
    copy_snapshot_agent: usize = 0,
    copy_snapshot_stale: bool = false,
    /// The model the person moved the `/model` column's highlight to, or
    /// empty for the model in use (`picker_columns.highlightRow`). Owned.
    model_highlight: std.ArrayList(u8) = .empty,
    model_completion_window_start: usize = 0,
    /// The level the person moved the effort column's highlight to, or null
    /// for the level in use.
    effort_highlight: ?types.ReasoningEffort = null,
    model_picker_effort_window_start: usize = 0,
    /// The speed, one of `model_picker_speed_options`, the person moved the
    /// speed column's highlight to, or null for the speed in use.
    speed_highlight: ?[]const u8 = null,
    model_picker_fast_window_start: usize = 0,
    /// The level an Enter in the effort column wrote while nothing was moved
    /// or typed there: the level in use. A pick that still holds it keeps
    /// the saved effort, which this model may not offer. An edit of the text
    /// it was written in forgets it.
    untouched_effort: ?UntouchedEffort = null,
    provider_column_index: usize = 0,
    provider_column_window_start: usize = 0,
    method_column_index: usize = 0,
    method_column_window_start: usize = 0,
    team_column_index: usize = 0,
    team_column_window_start: usize = 0,
    key_source_column_index: usize = 0,
    key_source_column_window_start: usize = 0,
    /// The skill the draft's `$` list highlights, by its path, which names one
    /// row even when two sources hold skills of the same name; empty while
    /// no `$` list shows. A list that opens again on the same `$` word finds
    /// it among the rows the catalog lists then. Owned.
    skill_highlight_path: std.ArrayList(u8) = .empty,
    /// Where the `$` word starts whose list highlights `skill_highlight_path`.
    skill_highlight_start: usize = 0,
    skill_window_start: usize = 0,
    file_completion: file_completion_state.State = .{},
    // The ordinal is meaningful only within file_completion's presented rows.
    file_completion_index: usize = 0,
    file_completion_window_start: usize = 0,
    /// The files the open `@` picker lists first, taken when it opened. Held
    /// behind a pointer so this state's default value stays small. Owned.
    recent_files: ?*recent_files.RecentFiles = null,
    /// Whether the `@` list's highlight is on a mention row, and which one.
    mention_highlight: if (mentions_enabled) mention_picker.Highlight else void = if (mentions_enabled) .top else {},
    /// Byte offset of the `@` of the open list, so a new `@` resets the highlight.
    mention_at: if (mentions_enabled) ?usize else void = if (mentions_enabled) null else {},
    /// First visible mention row when the open `@` list has zero matching files.
    mention_window_start: if (mentions_enabled) usize else void = if (mentions_enabled) 0 else {},

    pub fn initInto(self: *DraftLists) void {
        const lists_info = @typeInfo(DraftLists).@"struct";
        inline for (lists_info.field_names, lists_info.field_types, lists_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.file_completion.initInto();
    }

    pub fn deinit(self: *DraftLists, alloc: Allocator) void {
        self.file_completion.deinit(alloc);
        if (self.recent_files) |storage| alloc.destroy(storage);
        self.model_highlight.deinit(alloc);
        self.skill_highlight_path.deinit(alloc);
        const lists_info = @typeInfo(DraftLists).@"struct";
        inline for (lists_info.field_names, lists_info.field_types, lists_info.field_attrs) |field_name, field_type, field_attrs| {
            // The child's owner already restored its defaults.
            if (comptime std.mem.eql(u8, field_name, "file_completion")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }
};

/// Owns layout-independent composer picker state. Call `deinit` with the
/// allocator used by `highlightModel`.
pub const State = struct {
    /// The lists of the draft the composer shows.
    draft: DraftLists = .{},
    /// Labels built from the replies `draft` is bound to, for the `/copy`
    /// list, until the binding changes.
    copy_completion_storage: std.ArrayList(u8) = .empty,
    copy_completion_all_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_labels: std.ArrayList([]const u8) = .empty,
    copy_completion_cached: bool = false,
    /// The person opened the masked key field from the `/provider` picker,
    /// so the field is its column. The auth runtime owns the field's bytes
    /// and their save; this holds until both end or the column's line leaves
    /// the composer (`provider_picker_runtime.closeKeyColumn`).
    key_field_open: bool = false,
    /// The provider whose method column asked for the team list that is
    /// loading. The text can name another provider by the time the list
    /// arrives, and the list applies only to this one.
    team_list_provider: ?model_provider.ProviderId = null,
    file_picker_episode_seen: bool = false,
    file_listing_wait: FileListingWait = .{},
    /// Backs the mention rows collected for the open `@` list. Owned.
    agent_rows: if (mentions_enabled) std.ArrayList(mention_picker.AgentRow) else void = if (mentions_enabled) .empty else {},
    /// Backs the ordered indices into `agent_rows`. Owned.
    agent_order: if (mentions_enabled) std.ArrayList(usize) else void = if (mentions_enabled) .empty else {},
    /// Backs the mention rows the footer draws, in draw order. Owned.
    agent_rows_shown: if (mentions_enabled) std.ArrayList(mention_picker.AgentRow) else void = if (mentions_enabled) .empty else {},

    pub fn initInto(self: *State) void {
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            if (comptime std.mem.eql(u8, field_name, "draft")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
        self.draft.initInto();
    }

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.draft.deinit(alloc);
        self.copy_completion_storage.deinit(alloc);
        self.copy_completion_all_labels.deinit(alloc);
        self.copy_completion_labels.deinit(alloc);
        if (comptime mentions_enabled) {
            self.agent_rows.deinit(alloc);
            self.agent_order.deinit(alloc);
            self.agent_rows_shown.deinit(alloc);
        }
        const state_info = @typeInfo(State).@"struct";
        inline for (state_info.field_names, state_info.field_types, state_info.field_attrs) |field_name, field_type, field_attrs| {
            // The child's owner already restored its defaults.
            if (comptime std.mem.eql(u8, field_name, "draft")) continue;
            @field(self.*, field_name) = field_attrs.defaultValue(field_type).?;
        }
    }

    /// Moves the lists of the draft that leaves the composer out, and leaves
    /// the lists of an empty draft. The `@` list's folder request ends with
    /// the draft, so it lists again when the draft comes back (`putDraft`).
    /// Never fails, so a draft never parts from its lists.
    pub fn takeDraft(self: *State) DraftLists {
        var lists = self.draft;
        lists.file_completion.park();
        self.draft.initInto();
        self.copy_completion_cached = false;
        return lists;
    }

    /// Gives the composer the lists of the draft that comes back, and frees
    /// the ones it held. Leaves `lists` empty.
    pub fn putDraft(self: *State, alloc: Allocator, lists: *DraftLists) void {
        self.draft.deinit(alloc);
        self.draft = lists.*;
        lists.initInto();
        self.copy_completion_cached = false;
    }

    pub fn resetInlinePickerEpisode(self: *State) void {
        self.draft.file_completion.invalidate();
        if (comptime mentions_enabled) {
            self.draft.mention_highlight = .top;
            self.draft.mention_window_start = 0;
            self.draft.mention_at = null;
        }
        self.draft.slash_completion_index = 0;
        self.draft.slash_completion_window_start = 0;
        self.draft.slash_completion_moved = false;
        self.draft.copy_completion_index = 0;
        self.draft.copy_completion_window_start = 0;
        self.draft.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.draft.copy_snapshot_count = null;
        self.draft.copy_snapshot_stale = false;
    }

    /// Recalled text shows no picker list until the person edits it.
    pub fn resetInlinePickerForHistoryRecall(self: *State, editor: *editor_state.State) void {
        self.resetInlinePickerEpisode();
        editor.hideListUntilEdit(.history_recall);
    }

    /// Esc hides the list the text shows, `kind`, until the next edit of the
    /// text, whatever the edit is. The editor keeps the record, so it holds
    /// only for this text, whichever agent's composer shows it.
    pub fn dismissInlinePicker(self: *State, editor: *editor_state.State, kind: InlinePickerKind) void {
        if (kind == .file) {
            self.draft.file_completion.invalidate();
            if (comptime mentions_enabled) {
                self.draft.mention_highlight = .top;
                self.draft.mention_window_start = 0;
                self.draft.mention_at = null;
            }
        }
        editor.hideListUntilEdit(.escape);
    }

    /// No picker list shows: Esc or a history recall hid it, and the text has
    /// not changed since.
    pub fn isInlinePickerHidden(_: *const State, editor: *const editor_state.State) bool {
        return editor.hiddenListReason() != null;
    }

    /// The person pressed Esc on the list for this text, so Enter sends the
    /// text as typed.
    pub fn isInlinePickerDismissed(_: *const State, editor: *const editor_state.State) bool {
        return editor.hiddenListReason() == .escape;
    }

    pub fn reconcileInlinePickerAfterEdit(self: *State, editor: *const editor_state.State) void {
        self.draft.slash_completion_index = 0;
        self.draft.slash_completion_window_start = 0;
        self.draft.slash_completion_moved = false;
        // The highlights belong to the `/model` or `/effort ` command they
        // were made in, so a text that is no longer one forgets them.
        if (rawModelCommand(editor) == null) self.clearModelPickerFlow();
        if (self.draft.untouched_effort) |untouched| {
            if (!untouched.holds(editor.input.items)) self.draft.untouched_effort = null;
        }
    }

    /// Keeps `value` as the picker's recent files. Without memory for them the
    /// picker lists no recent files, which only changes its order.
    pub fn setRecentFiles(self: *State, alloc: Allocator, value: *const recent_files.RecentFiles) void {
        const storage = self.draft.recent_files orelse alloc.create(recent_files.RecentFiles) catch return;
        storage.* = value.*;
        self.draft.recent_files = storage;
    }

    /// The picker's recent files as slices that borrow this state.
    pub fn recentFilePaths(self: *const State, out: *[recent_files.max_recent_files][]const u8) []const []const u8 {
        const storage = self.draft.recent_files orelse return &.{};
        return storage.paths(out);
    }

    /// Keeps the `@` list's mention highlight and scroll window while the same
    /// `@` stays open, and resets them for a new one or a closed list.
    pub fn reconcileMentionList(self: *State, at_offset: ?usize) void {
        if (comptime !mentions_enabled) return;
        if (self.draft.mention_at != null and self.draft.mention_at == at_offset) return;
        self.draft.mention_highlight = .top;
        self.draft.mention_window_start = 0;
        self.draft.mention_at = at_offset;
    }

    pub fn resetFilePickerIndex(self: *State) void {
        self.draft.file_completion_index = 0;
        self.draft.file_completion_window_start = 0;
        if (comptime mentions_enabled) self.draft.mention_window_start = 0;
    }

    pub fn activeFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (self.isInlinePickerHidden(editor)) return null;
        return self.rawFilePickerQuery(editor);
    }

    pub fn activeCopyPickerQuery(self: *const State, editor: *const editor_state.State) ?ModelPickerQuery {
        if (self.isInlinePickerHidden(editor)) return null;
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
        std.debug.assert(replies.len <= self.draft.copy_snapshot_lengths.len);
        if (self.draft.copy_snapshot_count == null) {
            for (replies, 0..) |reply, i| {
                self.draft.copy_snapshot_lengths[i] = reply.len;
                self.draft.copy_snapshot_hashes[i] = std.hash.Wyhash.hash(0, reply);
            }
            self.draft.copy_snapshot_count = replies.len;
            self.draft.copy_snapshot_agent = agent;
            self.draft.copy_snapshot_stale = false;
            return true;
        }
        if (self.draft.copy_snapshot_stale) return false;
        const same = self.draft.copy_snapshot_agent == agent and self.draft.copy_snapshot_count.? == replies.len and for (replies, 0..) |reply, i| {
            if (reply.len != self.draft.copy_snapshot_lengths[i] or std.hash.Wyhash.hash(0, reply) != self.draft.copy_snapshot_hashes[i]) break false;
        } else true;
        if (!same) self.draft.copy_snapshot_stale = true;
        return same;
    }

    pub fn revealStaleCopyPicker(_: *State, editor: *editor_state.State) void {
        editor.showHiddenList();
    }

    pub fn activeModelCommand(self: *const State, editor: *const editor_state.State) ?ModelCommand {
        if (self.isInlinePickerHidden(editor)) return null;
        return rawModelCommand(editor);
    }

    pub fn activeProviderCommand(self: *const State, editor: *const editor_state.State) ?ProviderCommand {
        if (self.isInlinePickerHidden(editor)) return null;
        return rawProviderCommand(editor);
    }

    pub fn activeInlineSkillQuery(self: *const State, editor: *const editor_state.State) ?InlineSkillQuery {
        if (self.isInlinePickerHidden(editor)) return null;
        return findInlineSkillQuery(editor.input.items, editor.cursor);
    }

    pub fn activeInlineSlashQuery(self: *const State, editor: *const editor_state.State) ?InlineSlashQuery {
        if (self.isInlinePickerHidden(editor)) return null;
        return findInlineSlashQuery(editor.input.items, editor.cursor);
    }

    fn rawFilePickerQuery(self: *const State, editor: *const editor_state.State) ?FilePickerQuery {
        if (rawModelCommand(editor) != null) return null;
        if (self.rawCopyPickerQuery(editor) != null) return null;
        if (rawProviderCommand(editor) != null) return null;
        const command_text = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (tokenMatchesAt(command_text, 0, "/mcp")) return null;
        if (tokenMatchesAt(command_text, 0, "/hook")) return null;
        if (tokenMatchesAt(command_text, 0, "/hooks")) return null;
        return findFilePickerQuery(editor.input.items, editor.cursor);
    }

    pub fn inlinePickerTriggerKind(self: *const State, editor: *const editor_state.State) ?InlinePickerKind {
        if (rawModelCommand(editor) != null) return .model;
        if (self.rawCopyPickerQuery(editor) != null) return .copy;
        if (rawProviderCommand(editor) != null) return .provider;
        if (self.rawFilePickerQuery(editor) != null) return .file;
        if (findInlineSkillQuery(editor.input.items, editor.cursor) != null) return .skill;
        if (findInlineSlashQuery(editor.input.items, editor.cursor) != null) return .slash;
        const trimmed = std.mem.trimStart(u8, editor.input.items, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '/') return .slash;
        return null;
    }

    /// The composer text changed, so whichever column is open no longer has a
    /// trustworthy highlighted row.
    pub fn resetActiveCompletionIndex(self: *State) void {
        self.draft.copy_completion_index = 0;
        self.draft.copy_completion_window_start = 0;
        self.draft.copy_completion_moved = false;
        self.copy_completion_cached = false;
        self.draft.copy_snapshot_count = null;
        self.draft.copy_snapshot_stale = false;
        self.resetActiveModelPickerIndex();
        self.resetProviderHighlights();
    }

    /// Every `/provider` column highlights its first row again. The text
    /// says which column shows, so an edit may show any of them next.
    pub fn resetProviderHighlights(self: *State) void {
        self.draft.provider_column_index = 0;
        self.draft.provider_column_window_start = 0;
        self.draft.method_column_index = 0;
        self.draft.method_column_window_start = 0;
        self.draft.team_column_index = 0;
        self.draft.team_column_window_start = 0;
        self.draft.key_source_column_index = 0;
        self.draft.key_source_column_window_start = 0;
    }

    pub fn isModelShapedInput(_: *const State, editor: *const editor_state.State) bool {
        return isBareModelCommandAtCursor(editor) or rawModelCommand(editor) != null;
    }

    /// An edit changed the query, so each `/model` and `/effort ` column
    /// scrolls to its highlighted value again. The values stay: the
    /// highlight follows a value, not a row.
    fn resetActiveModelPickerIndex(self: *State) void {
        self.draft.model_completion_window_start = 0;
        self.draft.model_picker_effort_window_start = 0;
        self.draft.model_picker_fast_window_start = 0;
    }

    /// The model the person moved the `/model` column's highlight to, or null.
    pub fn modelHighlight(self: *const State) ?[]const u8 {
        if (self.draft.model_highlight.items.len == 0) return null;
        return self.draft.model_highlight.items;
    }

    /// Highlights `model` in the `/model` column, whatever the filter.
    pub fn highlightModel(self: *State, alloc: Allocator, model: []const u8) Allocator.Error!void {
        self.draft.model_highlight.clearRetainingCapacity();
        try self.draft.model_highlight.appendSlice(alloc, model);
    }

    /// The row the draft's `$` list highlights, or null while none shows.
    /// `path` borrows this state until the next change of the highlight.
    pub fn skillHighlight(self: *const State) ?SkillHighlight {
        if (self.draft.skill_highlight_path.items.len == 0) return null;
        return .{
            .start = self.draft.skill_highlight_start,
            .path = self.draft.skill_highlight_path.items,
            .window_start = self.draft.skill_window_start,
        };
    }

    /// Keeps `highlight` as the row the draft's `$` list highlights.
    pub fn keepSkillHighlight(self: *State, alloc: Allocator, highlight: SkillHighlight) Allocator.Error!void {
        self.draft.skill_highlight_path.clearRetainingCapacity();
        try self.draft.skill_highlight_path.appendSlice(alloc, highlight.path);
        self.draft.skill_highlight_start = highlight.start;
        self.draft.skill_window_start = highlight.window_start;
    }

    pub fn forgetSkillHighlight(self: *State) void {
        self.draft.skill_highlight_path.clearRetainingCapacity();
        self.draft.skill_highlight_start = 0;
        self.draft.skill_window_start = 0;
    }

    /// The draft's text was replaced or cleared, so no list keeps a
    /// highlight the person moved on the text before.
    pub fn forgetMovedHighlights(self: *State) void {
        self.clearModelPickerFlow();
        self.resetProviderHighlights();
        self.forgetSkillHighlight();
    }

    /// Every `/model` and `/effort ` column highlights the value in use again.
    pub fn clearModelPickerFlow(self: *State) void {
        self.draft.model_highlight.clearRetainingCapacity();
        self.draft.model_completion_window_start = 0;
        self.draft.effort_highlight = null;
        self.draft.model_picker_effort_window_start = 0;
        self.draft.speed_highlight = null;
        self.draft.model_picker_fast_window_start = 0;
        self.draft.untouched_effort = null;
    }
};

/// The `/model ` or `/effort ` command the composer holds. The router runs
/// only the lowercase commands, so only they open these pickers.
fn rawModelCommand(editor: *const editor_state.State) ?ModelCommand {
    const items = editor.input.items;
    const trim_start = leadingWhitespaceLen(items);
    const trimmed = items[trim_start..];
    if (std.mem.startsWith(u8, trimmed, effort_prefix)) {
        return .{ .command = .effort, .args_start = trim_start + effort_prefix.len };
    }
    if (std.mem.startsWith(u8, trimmed, model_prefix)) {
        return .{ .command = .model, .args_start = trim_start + model_prefix.len };
    }
    return null;
}

/// The `/provider ` or `/login ` command the composer holds. The router runs
/// only the lowercase commands, so only they open the picker.
pub fn rawProviderCommand(editor: *const editor_state.State) ?ProviderCommand {
    const items = editor.input.items;
    const trim_start = leadingWhitespaceLen(items);
    const trimmed = items[trim_start..];
    for (provider_picker_prefixes) |prefix| {
        if (std.mem.startsWith(u8, trimmed, prefix)) {
            return .{ .prefix = trimmed[0..prefix.len], .args_start = trim_start + prefix.len };
        }
    }
    return null;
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

/// The `$` word at the cursor, found back from the cursor without crossing
/// whitespace, as `file_picker_path.query_at` finds an `@` path anywhere in
/// the text.
fn findInlineSkillQuery(items: []const u8, cursor: usize) ?InlineSkillQuery {
    if (cursor > items.len) return null;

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

/// True when `token` sits at `start` as a whole word. Without the boundary
/// check a committed `vercel` would also claim `vercelfoo`, re-anchoring the
/// picker mid-token in text that no longer names the choice.
fn tokenMatchesAt(bytes: []const u8, start: usize, token: []const u8) bool {
    if (bytes.len - start < token.len) return false;
    if (!std.mem.eql(u8, bytes[start..][0..token.len], token)) return false;
    const end = start + token.len;
    return end == bytes.len or bytes[end] == ' ' or bytes[end] == '\t';
}

test "picker deinit releases owned text and restores declared defaults" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.highlightModel(alloc, "a/model");
    state.draft.effort_highlight = .auto;
    state.draft.speed_highlight = "fast";
    state.key_field_open = true;
    state.draft.slash_completion_index = 7;
    state.draft.file_completion.active = true;
    state.draft.file_completion.episode = 51;
    state.deinit(alloc);
    try expectDeclaredDefaults(State, &state);
    state.deinit(alloc);
}

/// Every field of `value` holds its declared default, the nested states'
/// fields included, but the file binding's query buffers, which have none.
fn expectDeclaredDefaults(comptime T: type, value: *const T) !void {
    const info = @typeInfo(T).@"struct";
    inline for (info.field_names, info.field_types, info.field_attrs) |field_name, field_type, field_attrs| {
        if (comptime T == file_completion_state.State and
            (std.mem.eql(u8, field_name, "raw_query") or std.mem.eql(u8, field_name, "lookup_query"))) continue;
        if (comptime field_type == DraftLists or field_type == file_completion_state.State) {
            try expectDeclaredDefaults(field_type, &@field(value.*, field_name));
        } else {
            try std.testing.expectEqualDeep(field_attrs.defaultValue(field_type).?, @field(value.*, field_name));
        }
    }
}

test "a slash list forgets the person's move when its text changes or a new list opens" {
    var state: State = .{};
    var editor: editor_state.State = .{};
    state.draft.slash_completion_index = 3;
    state.draft.slash_completion_moved = true;
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqual(@as(usize, 0), state.draft.slash_completion_index);
    try std.testing.expect(!state.draft.slash_completion_moved);

    state.draft.slash_completion_moved = true;
    state.resetInlinePickerEpisode();
    try std.testing.expect(!state.draft.slash_completion_moved);
}

test "a draft's lists leave the composer with it and come back with it" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.highlightModel(alloc, "a/model");
    state.draft.slash_completion_index = 3;
    state.draft.provider_column_index = 2;
    state.draft.file_completion.active = true;
    state.draft.file_completion.trusted = true;
    state.draft.file_completion.directory_request = 9;
    state.draft.file_completion.lookup_dirty = false;
    state.copy_completion_cached = true;

    var lists = state.takeDraft();
    defer lists.deinit(alloc);
    // The composer's next draft starts on every list's first row, and the
    // `/copy` labels of the replies the draft was bound to are not reused.
    try expectDeclaredDefaults(DraftLists, &state.draft);
    try std.testing.expect(!state.copy_completion_cached);
    try std.testing.expectEqual(@as(usize, 3), lists.slash_completion_index);
    try std.testing.expectEqualStrings("a/model", lists.model_highlight.items);
    // The `@` binding ends its folder request and lists again on return.
    try std.testing.expect(lists.file_completion.active);
    try std.testing.expectEqual(@as(?u64, null), lists.file_completion.directory_request);
    try std.testing.expect(lists.file_completion.lookup_dirty);
    try std.testing.expect(!lists.file_completion.trusted);

    // The other draft's own highlight is freed when the first comes back.
    try state.highlightModel(alloc, "b/other");
    state.copy_completion_cached = true;
    state.putDraft(alloc, &lists);
    try std.testing.expectEqual(@as(usize, 3), state.draft.slash_completion_index);
    try std.testing.expectEqual(@as(usize, 2), state.draft.provider_column_index);
    try std.testing.expectEqualStrings("a/model", state.modelHighlight().?);
    try std.testing.expect(!state.copy_completion_cached);
    try expectDeclaredDefaults(DraftLists, &lists);
}

test "picker state resolves model file skill and slash queries" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/model gpt");
    const model_command = state.activeModelCommand(&editor).?;
    try std.testing.expectEqual(ModelPickerCommand.model, model_command.command);
    try std.testing.expectEqualStrings("gpt", editor.input.items[model_command.args_start..]);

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
    // A cursor inside the word reads it up to the cursor, as `@` does.
    _ = editor.setCursor("price$10".len);
    const inside = state.activeInlineSkillQuery(&editor).?;
    try std.testing.expectEqualStrings("10", inside.query);
    try std.testing.expectEqual("price".len, inside.dollar_offset);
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
        try std.testing.expect(state.activeModelCommand(&editor) == null);
        try std.testing.expect(state.activeProviderCommand(&editor) == null);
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
    try std.testing.expect(state.activeProviderCommand(&editor) != null);

    try editor.setText(alloc, "/MODEL openai/gpt-5 ");
    try std.testing.expect(state.activeModelCommand(&editor) == null);
    try editor.setText(alloc, "/model openai/gpt-5 ");
    try std.testing.expect(state.activeModelCommand(&editor) != null);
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
        try std.testing.expect(!state.isInlinePickerDismissed(&editor));
        try editor.insertSlice(alloc, " ");
        try std.testing.expect(state.activeCopyPickerQuery(&editor) != null);
    }
}

test "copy picker recognizes bare and filtered input and Esc hides it until the next edit" {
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
    state.dismissInlinePicker(&editor, .copy);
    try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
    try editor.insertSlice(alloc, "s");
    try std.testing.expectEqualStrings("codes", state.activeCopyPickerQuery(&editor).?.query);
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
    try std.testing.expect(state.activeModelCommand(&editor) != null);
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
    state.dismissInlinePicker(&editor, .file);
    try editor.setText(alloc, "/mcp add memory npx @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expect(!state.isInlinePickerHidden(&editor));
    state.resetInlinePickerForHistoryRecall(&editor);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
    try std.testing.expect(state.inlinePickerTriggerKind(&editor) != .file);

    try editor.setText(alloc, "read @scope/package");
    state.reconcileInlinePickerAfterEdit(&editor);
    try std.testing.expectEqualStrings("scope/package", state.activeFilePickerQuery(&editor).?.query);
}

test "Esc hides a picker list until the next edit, whatever the edit" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "use $blueprint");
    state.dismissInlinePicker(&editor, .skill);
    try std.testing.expect(state.isInlinePickerDismissed(&editor));
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);
    // Moving the cursor is not an edit.
    _ = editor.setCursor(2);
    _ = editor.setCursor(editor.input.items.len);
    try std.testing.expect(state.activeInlineSkillQuery(&editor) == null);

    // Each kind of edit shows the list again, also one that keeps the
    // picker kind.
    try editor.insertSlice(alloc, "x");
    try std.testing.expectEqualStrings("blueprintx", state.activeInlineSkillQuery(&editor).?.query);
    state.dismissInlinePicker(&editor, .skill);
    try std.testing.expect(editor.deleteTextRange(editor.input.items.len - 1, editor.input.items.len));
    try std.testing.expectEqualStrings("blueprint", state.activeInlineSkillQuery(&editor).?.query);

    for ([_][]const u8{ "/mo", "/model gp", "/copy co", "read @src", "/provider ver" }) |text| {
        try editor.setText(alloc, text);
        state.dismissInlinePicker(&editor, state.inlinePickerTriggerKind(&editor).?);
        try std.testing.expect(state.inlinePickerTriggerKind(&editor) != null);
        try std.testing.expect(state.activeInlineSlashQuery(&editor) == null);
        try std.testing.expect(state.activeModelCommand(&editor) == null);
        try std.testing.expect(state.activeCopyPickerQuery(&editor) == null);
        try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
        try std.testing.expect(state.activeProviderCommand(&editor) == null);
        try editor.insertSlice(alloc, "e");
        try std.testing.expect(!state.isInlinePickerHidden(&editor));
    }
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

    state.dismissInlinePicker(&editor, .file);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    try editor.setText(alloc, "@\"./space dir/item.txt");
    try std.testing.expectEqualStrings("./space dir/item.txt", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "plain text");
    try std.testing.expect(!state.isInlinePickerDismissed(&editor));

    try editor.setText(alloc, "@~/Downloads");
    try std.testing.expectEqualStrings("~/Downloads", state.activeFilePickerQuery(&editor).?.query);

    try editor.setText(alloc, "@~/Downloads/file.txt ");
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);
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
        const command = state.activeProviderCommand(&editor).?;
        try std.testing.expectEqualStrings(prefix, command.prefix);
        try std.testing.expectEqual(prefix.len, command.args_start);
        try std.testing.expectEqual(InlinePickerKind.provider, state.inlinePickerTriggerKind(&editor).?);
    }

    try editor.setText(alloc, "  /provider gro");
    const command = state.activeProviderCommand(&editor).?;
    try std.testing.expectEqualStrings("/provider ", command.prefix);
    try std.testing.expectEqualStrings("gro", editor.input.items[command.args_start..]);
}

test "provider picker takes the composer back from the file and slash pickers" {
    const alloc = std.testing.allocator;
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);
    var state: State = .{};
    defer state.deinit(alloc);

    try editor.setText(alloc, "/provider @vercel");
    try std.testing.expect(state.activeProviderCommand(&editor) != null);
    try std.testing.expect(state.activeFilePickerQuery(&editor) == null);

    state.dismissInlinePicker(&editor, .provider);
    try std.testing.expect(state.activeProviderCommand(&editor) == null);
}

test "an edit returns every provider column to its first row" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    state.draft.provider_column_index = 1;
    state.draft.method_column_index = 1;
    state.draft.team_column_index = 3;
    state.draft.team_column_window_start = 2;
    state.draft.key_source_column_index = 2;
    state.resetActiveCompletionIndex();
    try std.testing.expectEqual(@as(usize, 0), state.draft.provider_column_index);
    try std.testing.expectEqual(@as(usize, 0), state.draft.method_column_index);
    try std.testing.expectEqual(@as(usize, 0), state.draft.team_column_index);
    try std.testing.expectEqual(@as(usize, 0), state.draft.team_column_window_start);
    try std.testing.expectEqual(@as(usize, 0), state.draft.key_source_column_index);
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
