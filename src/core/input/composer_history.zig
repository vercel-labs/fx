const std = @import("std");
const editor_state = @import("editor_state.zig");
const input_limit_rejection = @import("input_limit_rejection.zig");
const paste_blocks = @import("pasted_blocks.zig");
const picker_state = @import("picker_state.zig");
const registered_entities = @import("registered_entities.zig");
const vertical_navigation = @import("vertical_navigation.zig");
const image_attachments = @import("../images/image_attachments.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const types = @import("../shared/types.zig");

const Allocator = std.mem.Allocator;

pub const ImageBlocks = std.ArrayList(types.ImageAttachment);

pub const NavigationResult = union(enum) {
    unchanged,
    limit_exceeded: usize,
    moved: usize,
};

pub const EntryView = struct {
    text: []const u8,
    pasted_blocks: []const paste_blocks.PastedBlock,
    images: []const types.ImageAttachment,
    image_tokens: []const entity_spans.ImageTokenSpan,
    skill_tokens: []const registered_entities.SkillTokenSpan,
};

pub const ActiveComposer = struct {
    edit: *editor_state.State,
    entities: *registered_entities.State,
    picker: *picker_state.State,
    vertical_navigation: *vertical_navigation.State,
    input_limit_rejection: *input_limit_rejection.State,
    images: ?*ImageBlocks,
};

const NavigationTarget = union(enum) {
    unchanged,
    entry: usize,
    draft,
};

fn navigationTarget(index: ?usize, entry_count: usize, delta: i32) NavigationTarget {
    if (entry_count == 0) return .unchanged;
    if (index) |current| {
        if (current >= entry_count) return .unchanged;
    }
    if (delta < 0) {
        if (index) |current| {
            if (current == 0) return .unchanged;
            return .{ .entry = current - 1 };
        }
        return .{ .entry = entry_count - 1 };
    }

    const current = index orelse return .unchanged;
    if (current + 1 < entry_count) return .{ .entry = current + 1 };
    return .draft;
}

const Snapshot = struct {
    text: std.ArrayList(u8) = .empty,
    pasted_blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty,
    images: std.ArrayList(types.ImageAttachment) = .empty,
    image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,
    skill_tokens: std.ArrayList(registered_entities.SkillTokenSpan) = .empty,
    owns_image_snapshots: bool = false,

    fn view(self: *const Snapshot) EntryView {
        return .{
            .text = self.text.items,
            .pasted_blocks = self.pasted_blocks.items,
            .images = self.images.items,
            .image_tokens = self.image_tokens.items,
            .skill_tokens = self.skill_tokens.items,
        };
    }

    fn initCopy(
        alloc: Allocator,
        text: []const u8,
        pasted: []const paste_blocks.PastedBlock,
        images: []const types.ImageAttachment,
        image_tokens: []const entity_spans.ImageTokenSpan,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !Snapshot {
        var snapshot: Snapshot = .{};
        errdefer snapshot.deinit(alloc);

        try snapshot.text.appendSlice(alloc, text);
        try snapshot.pasted_blocks.ensureTotalCapacity(alloc, pasted.len);
        for (pasted) |block| {
            snapshot.pasted_blocks.appendAssumeCapacity(.{
                .id = block.id,
                .text = try alloc.dupe(u8, block.text),
                .line_count = block.line_count,
                .span = block.span,
            });
        }

        const image_copy = try types.dupeImageAttachmentSlice(alloc, images);
        snapshot.images = std.ArrayList(types.ImageAttachment).fromOwnedSlice(image_copy);
        try snapshot.image_tokens.appendSlice(alloc, image_tokens);

        try snapshot.skill_tokens.ensureTotalCapacity(alloc, skill_tokens.len);
        for (skill_tokens) |token| {
            const name = try alloc.dupe(u8, token.name);
            errdefer alloc.free(name);
            const path = try alloc.dupe(u8, token.path);
            snapshot.skill_tokens.appendAssumeCapacity(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
                .name = name,
                .path = path,
                .display_source = token.display_source,
                .owns_trailing_separator = token.owns_trailing_separator,
            });
        }
        return snapshot;
    }

    fn deinit(self: *Snapshot, alloc: Allocator) void {
        self.text.deinit(alloc);
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        for (self.images.items) |image| {
            if (self.owns_image_snapshots) {
                image_attachments.discardImageAttachment(alloc, image);
            } else {
                types.freeImageAttachment(alloc, image);
            }
        }
        self.images.deinit(alloc);
        self.image_tokens.deinit(alloc);
        for (self.skill_tokens.items) |token| {
            alloc.free(token.name);
            alloc.free(token.path);
        }
        self.skill_tokens.deinit(alloc);
        self.* = .{};
    }

    fn eql(a: *const Snapshot, b: *const Snapshot) bool {
        if (!std.mem.eql(u8, a.text.items, b.text.items) or
            a.pasted_blocks.items.len != b.pasted_blocks.items.len or
            a.images.items.len != b.images.items.len or
            a.image_tokens.items.len != b.image_tokens.items.len or
            a.skill_tokens.items.len != b.skill_tokens.items.len)
        {
            return false;
        }
        for (a.pasted_blocks.items, b.pasted_blocks.items) |left, right| {
            if (left.id != right.id or
                left.line_count != right.line_count or
                !std.meta.eql(left.span, right.span) or
                !std.mem.eql(u8, left.text, right.text))
            {
                return false;
            }
        }
        for (a.images.items, b.images.items) |left, right| {
            if (left.id != right.id or
                !std.mem.eql(u8, left.path, right.path) or
                !std.mem.eql(u8, left.media_type, right.media_type) or
                !optionalBytesEql(left.snapshot_path, right.snapshot_path) or
                !optionalBytesEql(left.snapshot_sha256, right.snapshot_sha256))
            {
                return false;
            }
        }
        for (a.image_tokens.items, b.image_tokens.items) |left, right| {
            if (left.id != right.id or !std.meta.eql(left.span, right.span)) {
                return false;
            }
        }
        for (a.skill_tokens.items, b.skill_tokens.items) |left, right| {
            if (left.raw_start != right.raw_start or
                left.raw_end != right.raw_end or
                !std.mem.eql(u8, left.name, right.name) or
                !std.mem.eql(u8, left.path, right.path) or
                left.display_source != right.display_source or
                left.owns_trailing_separator != right.owns_trailing_separator)
            {
                return false;
            }
        }
        return true;
    }

    fn prepareRecall(
        self: *const Snapshot,
        alloc: Allocator,
        first_image_id: usize,
    ) !Snapshot {
        if (self.images.items.len == 0) {
            return initCopy(
                alloc,
                self.text.items,
                self.pasted_blocks.items,
                &.{},
                self.image_tokens.items,
                self.skill_tokens.items,
            );
        }
        if (self.images.items.len != self.image_tokens.items.len) {
            return error.InvalidPromptHistorySnapshot;
        }
        _ = try std.math.add(usize, first_image_id, self.images.items.len);

        var prepared = Snapshot{ .owns_image_snapshots = true };
        errdefer prepared.deinit(alloc);

        var source_offset: usize = 0;
        for (self.image_tokens.items, 0..) |token, image_index| {
            if (!token.span.isValid(self.text.items.len) or
                token.span.raw_start < source_offset)
            {
                return error.InvalidPromptHistorySnapshot;
            }
            const match = image_attachments.matchImagePlaceholder(
                self.text.items,
                token.span.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            if (match.id != token.id or
                token.span.raw_start + match.length != token.span.raw_end)
            {
                return error.InvalidPromptHistorySnapshot;
            }
            const attachment = image_attachments.findById(
                self.images.items,
                token.id,
            ) orelse return error.InvalidPromptHistorySnapshot;

            try prepared.text.appendSlice(
                alloc,
                self.text.items[source_offset..token.span.raw_start],
            );
            const target_start = prepared.text.items.len;
            const target_id = try std.math.add(usize, first_image_id, image_index);
            var placeholder_buf: [64]u8 = undefined;
            const placeholder = try image_attachments.formatImagePlaceholder(
                &placeholder_buf,
                target_id,
            );
            try prepared.text.appendSlice(alloc, placeholder);
            try prepared.image_tokens.append(alloc, .{
                .id = target_id,
                .span = .{
                    .raw_start = target_start,
                    .raw_end = target_start + placeholder.len,
                },
            });
            const cloned = try image_attachments.cloneVerifiedImageAttachment(
                alloc,
                attachment,
                target_id,
            );
            var cloned_owned = true;
            errdefer if (cloned_owned) {
                image_attachments.discardImageAttachment(alloc, cloned);
            };
            try prepared.images.append(alloc, cloned);
            cloned_owned = false;
            source_offset = token.span.raw_end;
        }
        try prepared.text.appendSlice(alloc, self.text.items[source_offset..]);

        try prepared.pasted_blocks.ensureTotalCapacity(
            alloc,
            self.pasted_blocks.items.len,
        );
        for (self.pasted_blocks.items) |block| {
            const raw_start = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                block.span.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const raw_end = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                block.span.raw_end,
            ) orelse return error.InvalidPromptHistorySnapshot;
            prepared.pasted_blocks.appendAssumeCapacity(.{
                .id = block.id,
                .text = try alloc.dupe(u8, block.text),
                .line_count = block.line_count,
                .span = .{ .raw_start = raw_start, .raw_end = raw_end },
            });
        }

        try prepared.skill_tokens.ensureTotalCapacity(
            alloc,
            self.skill_tokens.items.len,
        );
        for (self.skill_tokens.items) |token| {
            const raw_start = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                token.raw_start,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const raw_end = image_attachments.projectOffsetThroughPlaceholderRewrite(
                self.image_tokens.items,
                prepared.image_tokens.items,
                self.text.items.len,
                token.raw_end,
            ) orelse return error.InvalidPromptHistorySnapshot;
            const name = try alloc.dupe(u8, token.name);
            errdefer alloc.free(name);
            const path = try alloc.dupe(u8, token.path);
            prepared.skill_tokens.appendAssumeCapacity(.{
                .raw_start = raw_start,
                .raw_end = raw_end,
                .name = name,
                .path = path,
                .display_source = token.display_source,
                .owns_trailing_separator = token.owns_trailing_separator,
            });
        }
        return prepared;
    }

    fn optionalBytesEql(a: ?[]const u8, b: ?[]const u8) bool {
        if (a == null or b == null) return a == null and b == null;
        return std.mem.eql(u8, a.?, b.?);
    }
};

pub const State = struct {
    entries: std.ArrayList(Snapshot) = .empty,
    draft: ?Snapshot = null,
    index: ?usize = null,
    /// The box's text revision right after the entry at `index` was put in
    /// it, so a later edit of that entry shows (`recallEdited`).
    recall_revision: u64 = 0,

    pub fn deinit(self: *State, alloc: Allocator) void {
        self.clear(alloc);
        self.entries.deinit(alloc);
    }

    pub fn count(self: *const State) usize {
        return self.entries.items.len;
    }

    pub fn activeIndex(self: *const State) ?usize {
        return self.index;
    }

    /// Whether the person changed the recalled entry the box shows, from
    /// the box's text revision now: that entry is then a prompt being written.
    pub fn recallEdited(self: *const State, text_revision: u64) bool {
        return self.index != null and text_revision != self.recall_revision;
    }

    pub fn draftText(self: *const State) ?[]const u8 {
        return (self.draftView() orelse return null).text;
    }

    pub fn entryText(self: *const State, entry_index: usize) ?[]const u8 {
        return (self.viewEntry(entry_index) orelse return null).text;
    }

    pub fn viewEntry(self: *const State, entry_index: usize) ?EntryView {
        if (entry_index >= self.entries.items.len) return null;
        return self.entries.items[entry_index].view();
    }

    pub fn draftView(self: *const State) ?EntryView {
        const draft = self.draft orelse return null;
        return draft.view();
    }

    pub fn record(
        self: *State,
        alloc: Allocator,
        max_entries: usize,
        text: []const u8,
        pasted: []const paste_blocks.PastedBlock,
        images: []const types.ImageAttachment,
        image_tokens: []const entity_spans.ImageTokenSpan,
        skill_tokens: []const registered_entities.SkillTokenSpan,
    ) !void {
        var entry = try Snapshot.initCopy(
            alloc,
            text,
            pasted,
            images,
            image_tokens,
            skill_tokens,
        );
        errdefer entry.deinit(alloc);
        if (self.entries.items.len > 0 and
            self.entries.items[self.entries.items.len - 1].eql(&entry))
        {
            entry.deinit(alloc);
            return;
        }

        try self.entries.append(alloc, entry);
        entry = .{};
        while (self.entries.items.len > max_entries) {
            var oldest = self.entries.orderedRemove(0);
            oldest.deinit(alloc);
        }
    }

    /// Transfers ownership of the image snapshot files to the newest entry
    /// that describes the same accepted image set. That entry need not be the
    /// latest: prompts sent after it, such as ones held behind it, are newer.
    /// Metadata remains independently owned by the history entry.
    pub fn claimImageSnapshots(
        self: *State,
        expected: []const types.ImageAttachment,
    ) bool {
        if (expected.len == 0) return false;
        var index = self.entries.items.len;
        while (index > 0) {
            index -= 1;
            const entry = &self.entries.items[index];
            if (!sameImages(entry.images.items, expected)) continue;
            entry.owns_image_snapshots = true;
            return true;
        }
        return false;
    }

    fn sameImages(recorded_images: []const types.ImageAttachment, expected: []const types.ImageAttachment) bool {
        if (recorded_images.len != expected.len) return false;
        for (recorded_images, expected) |recorded, pending| {
            if (recorded.id != pending.id or
                !std.mem.eql(u8, recorded.path, pending.path) or
                !std.mem.eql(u8, recorded.media_type, pending.media_type) or
                !Snapshot.optionalBytesEql(recorded.snapshot_path, pending.snapshot_path) or
                !Snapshot.optionalBytesEql(recorded.snapshot_sha256, pending.snapshot_sha256))
            {
                return false;
            }
        }
        return true;
    }

    pub fn installTextEntries(
        self: *State,
        alloc: Allocator,
        entries: []const []const u8,
    ) !void {
        var installed: std.ArrayList(Snapshot) = .empty;
        errdefer {
            for (installed.items) |*entry| entry.deinit(alloc);
            installed.deinit(alloc);
        }
        try installed.ensureTotalCapacity(alloc, entries.len);
        for (entries) |entry| {
            installed.appendAssumeCapacity(try Snapshot.initCopy(
                alloc,
                entry,
                &.{},
                &.{},
                &.{},
                &.{},
            ));
        }

        self.clear(alloc);
        self.entries.deinit(alloc);
        self.entries = installed;
        self.resetNavigation(alloc);
    }

    /// Moves or inserts `texts` (oldest-first, keeping each prompt's newest
    /// position) to the newest end of `self.entries`, dropping exact-text
    /// duplicates from older entries and trimming oldest entries past
    /// `max_entries`. Preserves existing `Snapshot` metadata and image-snapshot
    /// ownership, resets navigation on success, and leaves `self` untouched on
    /// allocation failure.
    pub fn promoteTexts(self: *State, alloc: Allocator, texts: []const []const u8, max_entries: usize) !void {
        if (texts.len == 0) return;
        if (max_entries == 0) return self.clear(alloc);
        const old = self.entries.items;
        const total_cap = @min(max_entries, old.len +| texts.len);
        var stack_origins: [100]usize = undefined;
        const origins = if (total_cap <= stack_origins.len) stack_origins[0..total_cap] else try alloc.alloc(usize, total_cap);
        defer if (total_cap > stack_origins.len) alloc.free(origins);
        var next: std.ArrayList(Snapshot) = .empty;
        try next.ensureTotalCapacity(alloc, total_cap);
        errdefer {
            for (next.items, 0..) |*entry, idx| if (origins[idx] == old.len) entry.deinit(alloc);
            next.deinit(alloc);
        }

        var ti = texts.len;
        while (ti > 0 and next.items.len < max_entries) : (ti -= 1) {
            const text = texts[ti - 1];
            if (findEntryText(next.items, text) != null) continue;
            const origin = findEntryText(old, text) orelse old.len;
            origins[next.items.len] = origin;
            next.appendAssumeCapacity(if (origin < old.len) old[origin] else try Snapshot.initCopy(alloc, text, &.{}, &.{}, &.{}, &.{}));
        }
        const promoted_len = next.items.len;
        var oi = old.len;
        while (oi > 0 and next.items.len < max_entries) : (oi -= 1) {
            const text = old[oi - 1].text.items;
            if (findEntryText(next.items[0..promoted_len], text) != null or (next.items.len > promoted_len and std.mem.eql(u8, next.items[next.items.len - 1].text.items, text))) continue;
            origins[next.items.len] = oi - 1;
            next.appendAssumeCapacity(old[oi - 1]);
        }

        for (origins[0..next.items.len]) |origin| {
            if (origin < old.len) old[origin] = .{};
        }
        self.clear(alloc);
        std.mem.reverse(Snapshot, next.items);
        self.entries.deinit(alloc);
        self.entries = next;
    }

    fn findEntryText(items: []const Snapshot, text: []const u8) ?usize {
        var i = items.len;
        while (i > 0) : (i -= 1) if (std.mem.eql(u8, items[i - 1].text.items, text)) return i - 1;
        return null;
    }

    pub noinline fn resetNavigation(self: *State, alloc: Allocator) void {
        self.index = null;
        self.recall_revision = 0;
        if (self.draft) |*draft| {
            draft.deinit(alloc);
            self.draft = null;
        }
    }

    /// Owned history-navigation position moved out of the history, leaving no
    /// navigation in progress. Entries stay with the history.
    pub const NavigationSnapshot = struct {
        draft: ?Snapshot = null,
        index: ?usize = null,
        recall_revision: u64 = 0,

        /// `State.recallEdited` for the browsing this snapshot holds.
        pub fn recallEdited(self: *const NavigationSnapshot, text_revision: u64) bool {
            return self.index != null and text_revision != self.recall_revision;
        }

        pub fn deinit(self: *NavigationSnapshot, alloc: Allocator) void {
            if (self.draft) |*draft| draft.deinit(alloc);
            self.* = .{};
        }

        pub fn draftView(self: *const NavigationSnapshot) ?EntryView {
            const draft = self.draft orelse return null;
            return draft.view();
        }
    };

    pub fn takeNavigation(self: *State) NavigationSnapshot {
        const nav: NavigationSnapshot = .{ .draft = self.draft, .index = self.index, .recall_revision = self.recall_revision };
        self.draft = null;
        self.index = null;
        self.recall_revision = 0;
        return nav;
    }

    /// Restores a previously taken navigation position, dropping any navigation
    /// state accumulated since.
    pub fn restoreNavigation(self: *State, alloc: Allocator, nav: *NavigationSnapshot) void {
        self.resetNavigation(alloc);
        self.draft = nav.draft;
        self.index = nav.index;
        self.recall_revision = nav.recall_revision;
        nav.* = .{};
    }

    pub noinline fn clear(self: *State, alloc: Allocator) void {
        for (self.entries.items) |*entry| entry.deinit(alloc);
        self.entries.clearRetainingCapacity();
        self.resetNavigation(alloc);
    }

    pub fn navigate(
        self: *State,
        alloc: Allocator,
        delta: i32,
        active: ActiveComposer,
        first_image_id: usize,
        max_len: usize,
    ) !NavigationResult {
        return self.moveTo(alloc, navigationTarget(self.index, self.entries.items.len, delta), active, first_image_id, max_len);
    }

    /// Ends history browsing by bringing back the draft it set aside, as
    /// Down past the newest entry does. `.unchanged` when not browsing.
    pub fn returnToDraft(self: *State, alloc: Allocator, active: ActiveComposer, max_len: usize) !NavigationResult {
        if (self.index == null) return .unchanged;
        return self.moveTo(alloc, .draft, active, 1, max_len);
    }

    fn moveTo(
        self: *State,
        alloc: Allocator,
        target: NavigationTarget,
        active: ActiveComposer,
        first_image_id: usize,
        max_len: usize,
    ) !NavigationResult {
        if (target == .unchanged) return .unchanged;

        const entering_history = self.index == null;
        const restoring_draft = target == .draft;
        var prepared = switch (target) {
            .unchanged => unreachable,
            .entry => |entry_index| try self.entries.items[entry_index].prepareRecall(
                alloc,
                first_image_id,
            ),
            .draft => blk: {
                const draft = self.draft orelse return error.InvalidComposerHistoryState;
                break :blk try Snapshot.initCopy(
                    alloc,
                    draft.text.items,
                    draft.pasted_blocks.items,
                    draft.images.items,
                    draft.image_tokens.items,
                    draft.skill_tokens.items,
                );
            },
        };
        defer prepared.deinit(alloc);

        const expanded_len = paste_blocks.expandedLen(
            prepared.text.items,
            prepared.pasted_blocks.items,
        ) orelse std.math.maxInt(usize);
        if (expanded_len > max_len) {
            return .{ .limit_exceeded = expanded_len };
        }
        if (prepared.images.items.len > 0 and active.images == null) {
            return error.MissingImageAttachmentOwner;
        }
        if (entering_history and active.entities.image_tokens.items.len > 0 and active.images == null) {
            return error.MissingImageAttachmentOwner;
        }
        const recalled_image_count = if (restoring_draft)
            0
        else
            prepared.images.items.len;
        const next_paste_id = try active.entities.nextPasteIdAfter(
            prepared.pasted_blocks.items,
        );

        var captured_draft: ?Snapshot = null;
        errdefer if (captured_draft) |*draft| draft.deinit(alloc);
        if (entering_history) {
            const draft_images = if (active.images) |images| images.items else &.{};
            captured_draft = try Snapshot.initCopy(
                alloc,
                active.edit.input.items,
                active.entities.pasted_blocks.items,
                draft_images,
                active.entities.image_tokens.items,
                active.entities.skill_tokens.items,
            );
        }

        replaceActiveComposer(alloc, active, &prepared);
        if (restoring_draft) {
            active.picker.resetInlinePickerEpisode();
        } else {
            active.picker.resetInlinePickerForHistoryRecall(active.edit);
        }
        if (active.images) |images| {
            if (entering_history) {
                for (images.items) |image| types.freeImageAttachment(alloc, image);
                captured_draft.?.owns_image_snapshots = true;
            } else {
                for (images.items) |image| {
                    image_attachments.discardImageAttachment(alloc, image);
                }
            }
            images.deinit(alloc);
            images.* = prepared.images;
            prepared.images = .empty;
            prepared.owns_image_snapshots = false;
        }
        active.entities.next_paste_id = next_paste_id;

        if (entering_history) {
            self.draft = captured_draft.?;
            captured_draft = null;
        }
        if (restoring_draft) {
            self.index = null;
            self.recall_revision = 0;
            self.draft.?.owns_image_snapshots = false;
            self.draft.?.deinit(alloc);
            self.draft = null;
            return .{ .moved = 0 };
        }
        self.index = switch (target) {
            .entry => |entry_index| entry_index,
            .unchanged, .draft => unreachable,
        };
        self.recall_revision = active.edit.text_revision;
        return .{ .moved = recalled_image_count };
    }
};

fn replaceActiveComposer(
    alloc: Allocator,
    active: ActiveComposer,
    prepared: *Snapshot,
) void {
    active.vertical_navigation.reset();
    if (active.edit.discardSelection()) |dropped_bytes| {
        debug_trace.logf(
            "input",
            "selection dropped bytes={d} reason=prompt_history_recall",
            .{dropped_bytes},
        );
    }
    active.picker.forgetMovedHighlights();

    var previous_text: std.ArrayList(u8) = .empty;
    active.edit.swapInput(&previous_text);
    active.edit.swapInput(&prepared.text);
    active.entities.replace(
        alloc,
        &prepared.pasted_blocks,
        &prepared.image_tokens,
        &prepared.skill_tokens,
    );
    previous_text.deinit(alloc);

    active.picker.resetFilePickerIndex();
    active.input_limit_rejection.* = input_limit_rejection.clear();
}

test "navigation target follows bounded older and newer history laws" {
    try std.testing.expectEqual(NavigationTarget.unchanged, navigationTarget(null, 0, -1));
    try std.testing.expectEqual(NavigationTarget{ .entry = 2 }, navigationTarget(null, 3, -1));
    try std.testing.expectEqual(NavigationTarget.unchanged, navigationTarget(0, 3, -1));
    try std.testing.expectEqual(NavigationTarget{ .entry = 1 }, navigationTarget(0, 3, 1));
    try std.testing.expectEqual(NavigationTarget.draft, navigationTarget(2, 3, 1));
    try std.testing.expectEqual(NavigationTarget.unchanged, navigationTarget(null, 3, 1));
    try std.testing.expectEqual(NavigationTarget.unchanged, navigationTarget(3, 3, -1));
}

test "record deduplicates adjacent entries and prunes the oldest" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.record(alloc, 2, "one", &.{}, &.{}, &.{}, &.{});
    try state.record(alloc, 2, "one", &.{}, &.{}, &.{}, &.{});
    try state.record(alloc, 2, "two", &.{}, &.{}, &.{}, &.{});
    try state.record(alloc, 2, "three", &.{}, &.{}, &.{}, &.{});

    try std.testing.expectEqual(@as(usize, 2), state.count());
    try std.testing.expectEqualStrings("two", state.entryText(0).?);
    try std.testing.expectEqualStrings("three", state.entryText(1).?);
}

test "an entry that is not the latest claims the image snapshots it names" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "first.snapshot", .{});
    file.close(std.testing.io);
    const snapshot_path = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "first.snapshot");
    defer alloc.free(snapshot_path);
    const image: types.ImageAttachment = .{
        .id = 1,
        .path = @constCast("/tmp/first.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = snapshot_path,
    };
    {
        var state: State = .{};
        defer state.deinit(alloc);
        try state.record(alloc, 8, "[Image #1]", &.{}, &.{image}, &.{.{ .id = 1, .span = .{ .raw_start = 0, .raw_end = 10 } }}, &.{});
        try state.record(alloc, 8, "a later prompt", &.{}, &.{}, &.{}, &.{});

        var other = image;
        other.snapshot_path = @constCast("/nonexistent/other.snapshot");
        try std.testing.expect(!state.claimImageSnapshots(&.{other}));
        try std.testing.expect(!state.claimImageSnapshots(&.{}));

        try std.testing.expect(state.claimImageSnapshots(&.{image}));
        try std.testing.expect(state.entries.items[0].owns_image_snapshots);
        try std.testing.expect(!state.entries.items[1].owns_image_snapshots);
    }
    // The entry that claimed the file deletes it when it goes.
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "first.snapshot", .{}));
}

test "navigation recalls entries and restores the unsent draft" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{ "older", "newer" });

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "unsent draft");
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var vertical_intent: vertical_navigation.State = .{ .preferred_column = 4 };
    var limit_rejection: input_limit_rejection.State = .{ .owner = .composer };
    const active = ActiveComposer{
        .edit = &edit,
        .entities = &entities,
        .picker = &picker,
        .vertical_navigation = &vertical_intent,
        .input_limit_rejection = &limit_rejection,
        .images = null,
    };

    try std.testing.expectEqual(
        NavigationResult{ .moved = 0 },
        try state.navigate(alloc, -1, active, 1, 4096),
    );
    try std.testing.expectEqualStrings("newer", edit.input.items);
    try std.testing.expectEqualStrings("unsent draft", state.draftText().?);
    try std.testing.expectEqual(@as(?usize, 1), state.activeIndex());
    try std.testing.expectEqual(@as(?usize, null), vertical_intent.preferredColumn());
    try std.testing.expectEqual(input_limit_rejection.State{}, limit_rejection);

    try std.testing.expectEqual(
        NavigationResult{ .moved = 0 },
        try state.navigate(alloc, 1, active, 1, 4096),
    );
    try std.testing.expectEqualStrings("unsent draft", edit.input.items);
    try std.testing.expect(state.draftText() == null);
    try std.testing.expectEqual(@as(?usize, null), state.activeIndex());
}

test "a recalled entry reads as edited only after the person changes it, also through a snapshot" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{ "older", "newer" });
    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "unsent draft");
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var vertical_intent: vertical_navigation.State = .{};
    var limit_rejection: input_limit_rejection.State = .{ .owner = .composer };
    const active = ActiveComposer{ .edit = &edit, .entities = &entities, .picker = &picker, .vertical_navigation = &vertical_intent, .input_limit_rejection = &limit_rejection, .images = null };

    try std.testing.expect(!state.recallEdited(edit.text_revision));
    _ = try state.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expect(!state.recallEdited(edit.text_revision));
    _ = try state.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expectEqualStrings("older", edit.input.items);
    try std.testing.expect(!state.recallEdited(edit.text_revision));
    try edit.insertSlice(alloc, " edited");
    try std.testing.expect(state.recallEdited(edit.text_revision));

    var nav = state.takeNavigation();
    try std.testing.expect(!state.recallEdited(edit.text_revision));
    try std.testing.expect(nav.recallEdited(edit.text_revision));
    state.restoreNavigation(alloc, &nav);
    try std.testing.expect(state.recallEdited(edit.text_revision));

    // Down past the newest entry brings the draft back: no entry shows.
    _ = try state.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expect(!state.recallEdited(edit.text_revision));
    _ = try state.navigate(alloc, 1, active, 1, 4096);
    try std.testing.expectEqualStrings("unsent draft", edit.input.items);
    try std.testing.expect(!state.recallEdited(edit.text_revision));
}

test "navigation snapshot moves the pending draft and position" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{ "older", "newer" });

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "unsent draft");
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var vertical_intent: vertical_navigation.State = .{};
    var limit_rejection: input_limit_rejection.State = .{};
    const active = ActiveComposer{
        .edit = &edit,
        .entities = &entities,
        .picker = &picker,
        .vertical_navigation = &vertical_intent,
        .input_limit_rejection = &limit_rejection,
        .images = null,
    };

    _ = try state.navigate(alloc, -1, active, 1, 4096);
    try std.testing.expectEqual(@as(?usize, 1), state.activeIndex());

    var nav = state.takeNavigation();
    defer nav.deinit(alloc);
    try std.testing.expect(state.draftText() == null);
    try std.testing.expectEqual(@as(?usize, null), state.activeIndex());

    state.restoreNavigation(alloc, &nav);
    try std.testing.expectEqualStrings("unsent draft", state.draftText().?);
    try std.testing.expectEqual(@as(?usize, 1), state.activeIndex());
    try std.testing.expect(nav.draft == null);
    try std.testing.expect(nav.index == null);
}

test "history recall suppresses slash queries until edit and restores draft eligibility" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{"/hel"});

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "/he");
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var vertical_intent: vertical_navigation.State = .{};
    var limit_rejection: input_limit_rejection.State = .{};
    const active = ActiveComposer{
        .edit = &edit,
        .entities = &entities,
        .picker = &picker,
        .vertical_navigation = &vertical_intent,
        .input_limit_rejection = &limit_rejection,
        .images = null,
    };

    try std.testing.expectEqual(
        NavigationResult{ .moved = 0 },
        try state.navigate(alloc, -1, active, 1, 4096),
    );
    try std.testing.expectEqualStrings("/hel", edit.input.items);
    try std.testing.expect(picker.isInlinePickerHidden(&edit));
    try std.testing.expect(!picker.isInlinePickerDismissed(&edit));

    try edit.setText(alloc, "/he");
    picker.reconcileInlinePickerAfterEdit(&edit);
    try std.testing.expect(!picker.isInlinePickerHidden(&edit));

    try std.testing.expectEqual(
        NavigationResult{ .moved = 0 },
        try state.navigate(alloc, 1, active, 1, 4096),
    );
    try std.testing.expectEqualStrings("/he", edit.input.items);
    try std.testing.expect(!picker.isInlinePickerHidden(&edit));
}

test "oversized recall leaves active composer and history position unchanged" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    try state.installTextEntries(alloc, &.{"oversized"});

    var edit: editor_state.State = .{};
    defer edit.deinit(alloc);
    try edit.setText(alloc, "draft");
    var entities: registered_entities.State = .{};
    defer entities.deinit(alloc);
    var picker: picker_state.State = .{};
    defer picker.deinit(alloc);
    var vertical_intent: vertical_navigation.State = .{ .preferred_column = 2 };
    var limit_rejection: input_limit_rejection.State = .{};

    try std.testing.expectEqual(
        NavigationResult{ .limit_exceeded = "oversized".len },
        try state.navigate(alloc, -1, .{
            .edit = &edit,
            .entities = &entities,
            .picker = &picker,
            .vertical_navigation = &vertical_intent,
            .input_limit_rejection = &limit_rejection,
            .images = null,
        }, 1, 4),
    );
    try std.testing.expectEqualStrings("draft", edit.input.items);
    try std.testing.expectEqual(@as(?usize, null), state.activeIndex());
    try std.testing.expect(state.draftText() == null);
    try std.testing.expectEqual(@as(?usize, 2), vertical_intent.preferredColumn());
}

fn expectPromoteOrder(state: *const State, expected: []const []const u8) !void {
    try std.testing.expectEqual(expected.len, state.count());
    for (expected, 0..) |want, idx| {
        try std.testing.expectEqualStrings(want, state.entryText(idx).?);
    }
}

test "composer_history promoteTexts orders, deduplicates, truncates, and handles round-trips" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    // Empty texts leaves an empty or populated state (and active navigation) untouched.
    try state.promoteTexts(alloc, &.{}, 100);
    try expectPromoteOrder(&state, &.{});
    try state.installTextEntries(alloc, &.{ "old1", "old2" });
    state.index = 1;
    state.draft = try Snapshot.initCopy(alloc, "draft", &.{}, &.{}, &.{}, &.{});
    try state.promoteTexts(alloc, &.{}, 100);
    try expectPromoteOrder(&state, &.{ "old1", "old2" });
    try std.testing.expectEqual(@as(?usize, 1), state.activeIndex());
    try std.testing.expectEqualStrings("draft", state.draftText().?);
    // Empty texts also leaves entries untouched when max_entries is zero.
    try state.promoteTexts(alloc, &.{}, 0);
    try expectPromoteOrder(&state, &.{ "old1", "old2" });

    // Non-empty texts with max_entries == 0 clears entries and resets navigation.
    try state.promoteTexts(alloc, &.{"A1"}, 0);
    try expectPromoteOrder(&state, &.{});
    try std.testing.expectEqual(@as(?usize, null), state.activeIndex());
    try std.testing.expect(state.draftText() == null);

    // Empty entries inserts deduplicated texts oldest-first (newest occurrence wins).
    try state.promoteTexts(alloc, &.{ "status", "fix", "status" }, 100);
    try expectPromoteOrder(&state, &.{ "fix", "status" });

    // Promoting removes exact-text duplicates from the older folder prefix and
    // keeps unpromoted older entries in their relative order.
    try state.installTextEntries(alloc, &.{ "old1", "status", "old2", "fix", "old3" });
    try state.promoteTexts(alloc, &.{ "status", "fix", "status" }, 100);
    try expectPromoteOrder(&state, &.{ "old1", "old2", "old3", "fix", "status" });

    // Identical promote does not duplicate entries.
    try state.installTextEntries(alloc, &.{ "A1", "A2" });
    try state.promoteTexts(alloc, &.{ "A1", "A2" }, 100);
    try expectPromoteOrder(&state, &.{ "A1", "A2" });

    // Truncation keeps all promoted newest prompts first, then newest older entries.
    try state.installTextEntries(alloc, &.{ "old1", "old2", "old3" });
    try state.promoteTexts(alloc, &.{ "A1", "A2" }, 3);
    try expectPromoteOrder(&state, &.{ "old3", "A1", "A2" });

    // When promoted texts exceed max_entries, keep their newest unique entries.
    try state.installTextEntries(alloc, &.{"old1"});
    try state.promoteTexts(alloc, &.{ "A1", "A2", "A3", "A2" }, 2);
    try expectPromoteOrder(&state, &.{ "A3", "A2" });

    // Large max_entries does not overflow or over-allocate.
    try state.promoteTexts(alloc, &.{"A1"}, std.math.maxInt(usize));
    try expectPromoteOrder(&state, &.{ "A3", "A2", "A1" });

    // A -> B -> A resume round-trip brings A back to the newest end without duplicates.
    try state.installTextEntries(alloc, &.{ "A1", "A2", "B1", "B2" });
    try state.promoteTexts(alloc, &.{ "A1", "A2" }, 100);
    try expectPromoteOrder(&state, &.{ "B1", "B2", "A1", "A2" });
    try state.promoteTexts(alloc, &.{ "B1", "B2" }, 100);
    try expectPromoteOrder(&state, &.{ "A1", "A2", "B1", "B2" });
    try state.promoteTexts(alloc, &.{ "A1", "A2" }, 100);
    try expectPromoteOrder(&state, &.{ "B1", "B2", "A1", "A2" });

    // Removing promoted entries collapses newly-adjacent duplicates in the older prefix.
    try state.installTextEntries(alloc, &.{ "/quit", "A1", "/quit", "B1", "/quit" });
    try state.promoteTexts(alloc, &.{"A1"}, 100);
    try expectPromoteOrder(&state, &.{ "/quit", "B1", "/quit", "A1" });

    // Self-aliasing slices pointing into existing entries stay valid.
    try state.installTextEntries(alloc, &.{ "B1", "B2", "A1", "A2" });
    const aliased = [_][]const u8{state.entryText(0).?};
    try state.promoteTexts(alloc, &aliased, 100);
    try expectPromoteOrder(&state, &.{ "B2", "A1", "A2", "B1" });

    // More than 100 entries exercises the heap-backed origins buffer cleanly.
    var many_texts: [110][]const u8 = undefined;
    for (&many_texts, 0..) |*slot, idx| slot.* = if (idx == 0) "first" else "mid";
    many_texts[109] = "last";
    try state.promoteTexts(alloc, &many_texts, 200);
    try expectPromoteOrder(&state, &.{ "B2", "A1", "A2", "B1", "first", "mid", "last" });
}

test "composer_history promoteTexts preserves newest snapshot metadata, owns image files, and resets navigation" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var old_file = try tmp.dir.createFile(std.testing.io, "old.snapshot", .{});
    old_file.close(std.testing.io);
    var new_file = try tmp.dir.createFile(std.testing.io, "new.snapshot", .{});
    new_file.close(std.testing.io);
    const old_path = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "old.snapshot");
    defer alloc.free(old_path);
    const new_path = try @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "new.snapshot");
    defer alloc.free(new_path);

    const old_img: types.ImageAttachment = .{
        .id = 1,
        .path = @constCast("old.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = old_path,
    };
    const new_img: types.ImageAttachment = .{
        .id = 2,
        .path = @constCast("new.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = new_path,
    };
    const paste: paste_blocks.PastedBlock = .{
        .id = 7,
        .text = @constCast("line1\nline2"),
        .line_count = 2,
        .span = .{ .raw_start = 0, .raw_end = 10 },
    };

    {
        var state: State = .{};
        defer state.deinit(alloc);
        try state.record(alloc, 10, "[Image #1]", &.{}, &.{old_img}, &.{.{ .id = 1, .span = .{ .raw_start = 0, .raw_end = 10 } }}, &.{});
        try std.testing.expect(state.claimImageSnapshots(&.{old_img}));
        try state.record(alloc, 10, "middle", &.{}, &.{}, &.{}, &.{});
        try state.record(alloc, 10, "[Image #1]", &.{paste}, &.{new_img}, &.{.{ .id = 2, .span = .{ .raw_start = 0, .raw_end = 10 } }}, &.{});
        try std.testing.expect(state.claimImageSnapshots(&.{new_img}));
        try state.record(alloc, 10, "tail", &.{}, &.{}, &.{}, &.{});
        state.index = 2;
        state.recall_revision = 9;
        state.draft = try Snapshot.initCopy(alloc, "unsent", &.{}, &.{}, &.{}, &.{});

        try state.promoteTexts(alloc, &.{"[Image #1]"}, 10);

        try expectPromoteOrder(&state, &.{ "middle", "tail", "[Image #1]" });
        try std.testing.expectEqual(@as(?usize, null), state.activeIndex());
        try std.testing.expectEqual(@as(u64, 0), state.recall_revision);
        try std.testing.expect(state.draftText() == null);
        const promoted = state.viewEntry(2).?;
        try std.testing.expectEqual(@as(usize, 1), promoted.pasted_blocks.len);
        try std.testing.expectEqual(@as(usize, 7), promoted.pasted_blocks[0].id);
        try std.testing.expectEqualStrings("line1\nline2", promoted.pasted_blocks[0].text);
        try std.testing.expectEqual(@as(usize, 1), promoted.images.len);
        try std.testing.expectEqual(@as(usize, 2), promoted.images[0].id);
        try std.testing.expect(state.entries.items[2].owns_image_snapshots);
        // Superseded older duplicate snapshot is discarded; promoted snapshot file survives.
        try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "old.snapshot", .{}));
        var kept = try tmp.dir.openFile(std.testing.io, "new.snapshot", .{});
        kept.close(std.testing.io);
    }
    try std.testing.expectError(error.FileNotFound, tmp.dir.openFile(std.testing.io, "new.snapshot", .{}));
}

test "composer_history promoteTexts is OOM-safe with zero leaks and preserves state on failure" {
    const base = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var file = try tmp.dir.createFile(std.testing.io, "keep.snapshot", .{});
    file.close(std.testing.io);
    const snap_path = try @import("../shared/io.zig").dirRealpathAlloc(base, tmp.dir, "keep.snapshot");
    defer base.free(snap_path);
    const img: types.ImageAttachment = .{
        .id = 1,
        .path = @constCast("keep.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = snap_path,
    };

    const Setup = struct {
        fn init(alloc: Allocator, attachment: types.ImageAttachment) !State {
            var state: State = .{};
            errdefer state.deinit(alloc);
            try state.record(alloc, 10, "[Image #1]", &.{}, &.{attachment}, &.{.{ .id = 1, .span = .{ .raw_start = 0, .raw_end = 10 } }}, &.{});
            try state.record(alloc, 10, "older", &.{}, &.{}, &.{}, &.{});
            try state.record(alloc, 10, "newest", &.{}, &.{}, &.{}, &.{});
            state.index = 1;
            state.recall_revision = 4;
            state.draft = try Snapshot.initCopy(alloc, "draft", &.{}, &.{}, &.{}, &.{});
            return state;
        }
    };
    const texts = [_][]const u8{ "[Image #1]", "fresh-one", "fresh-two", "fresh-one" };

    var probe = std.testing.FailingAllocator.init(base, .{});
    {
        var state = try Setup.init(base, img);
        defer state.deinit(base);
        try state.promoteTexts(probe.allocator(), &texts, 10);
        try expectPromoteOrder(&state, &.{ "older", "newest", "[Image #1]", "fresh-two", "fresh-one" });
    }
    try std.testing.expect(probe.alloc_index > 0);

    for (0..probe.alloc_index) |fail_index| {
        var state = try Setup.init(base, img);
        state.entries.items[0].owns_image_snapshots = true;
        // Relinquish disk ownership before deinit so the next sweep iteration reuses keep.snapshot.
        defer {
            state.entries.items[0].owns_image_snapshots = false;
            state.deinit(base);
        }
        var failing = std.testing.FailingAllocator.init(base, .{ .fail_index = fail_index });
        try std.testing.expectError(error.OutOfMemory, state.promoteTexts(failing.allocator(), &texts, 10));
        try expectPromoteOrder(&state, &.{ "[Image #1]", "older", "newest" });
        try std.testing.expectEqual(@as(?usize, 1), state.activeIndex());
        try std.testing.expectEqual(@as(u64, 4), state.recall_revision);
        try std.testing.expectEqualStrings("draft", state.draftText().?);
        var kept = try tmp.dir.openFile(std.testing.io, "keep.snapshot", .{});
        kept.close(std.testing.io);
    }
}

test "composer_history promoteTexts fuzz matches reference model across four seeds" {
    const alloc = std.testing.allocator;
    const pool = [_][]const u8{ "alpha", "beta", "gamma", "delta", "epsilon", "zeta", "eta", "theta", "iota", "kappa", "lambda", "mu" };
    const caps = [_]usize{ 0, 1, 2, 5, 16, 100 };
    const seeds = [_]u64{ 0x51a7_0001, 0x51a7_0002, 0x51a7_0003, 0x51a7_0004 };
    const Ref = struct {
        fn has(items: []const []const u8, needle: []const u8) bool {
            for (items) |item| if (std.mem.eql(u8, item, needle)) return true;
            return false;
        }
        fn apply(out: *std.ArrayList([]const u8), a: Allocator, texts: []const []const u8, cap: usize) !void {
            if (texts.len == 0) return;
            var next: std.ArrayList([]const u8) = .empty;
            defer next.deinit(a);
            if (cap == 0) {
                out.clearRetainingCapacity();
                return;
            }
            var ti = texts.len;
            while (ti > 0 and next.items.len < cap) {
                ti -= 1;
                if (!has(next.items, texts[ti])) try next.append(a, texts[ti]);
            }
            const promoted_len = next.items.len;
            var oi = out.items.len;
            while (oi > 0 and next.items.len < cap) {
                oi -= 1;
                const text = out.items[oi];
                if (has(next.items[0..promoted_len], text)) continue;
                if (next.items.len > promoted_len and std.mem.eql(u8, next.items[next.items.len - 1], text)) continue;
                try next.append(a, text);
            }
            std.mem.reverse([]const u8, next.items);
            out.clearRetainingCapacity();
            try out.appendSlice(a, next.items);
        }
    };

    var initial: std.ArrayList([]const u8) = .empty;
    defer initial.deinit(alloc);
    var chat_a: std.ArrayList([]const u8) = .empty;
    defer chat_a.deinit(alloc);
    var chat_b: std.ArrayList([]const u8) = .empty;
    defer chat_b.deinit(alloc);
    var model: std.ArrayList([]const u8) = .empty;
    defer model.deinit(alloc);

    for (seeds) |seed| {
        var prng = std.Random.DefaultPrng.init(seed);
        const rng = prng.random();
        for (0..80) |_| {
            const cap = caps[rng.uintLessThan(usize, caps.len)];
            initial.clearRetainingCapacity();
            chat_a.clearRetainingCapacity();
            chat_b.clearRetainingCapacity();
            model.clearRetainingCapacity();
            const init_len = rng.uintLessThan(usize, @min(cap, 24) + 1);
            const a_len = rng.uintLessThan(usize, 24);
            const b_len = rng.uintLessThan(usize, 24);
            for (0..init_len) |_| try initial.append(alloc, pool[rng.uintLessThan(usize, pool.len)]);
            for (0..a_len) |_| try chat_a.append(alloc, pool[rng.uintLessThan(usize, pool.len)]);
            for (0..b_len) |_| try chat_b.append(alloc, pool[rng.uintLessThan(usize, pool.len)]);
            try model.appendSlice(alloc, initial.items);

            var state: State = .{};
            defer state.deinit(alloc);
            try state.installTextEntries(alloc, initial.items);

            // A -> B -> A sequence against pure reference model.
            for ([_][]const []const u8{ chat_a.items, chat_b.items, chat_a.items }) |seq| {
                try state.promoteTexts(alloc, seq, cap);
                try Ref.apply(&model, alloc, seq, cap);
                try std.testing.expect(state.count() <= cap);
                try expectPromoteOrder(&state, model.items);
                // Every promoted text appears at most once and no two adjacent entries match.
                for (seq) |word| {
                    var seen: usize = 0;
                    for (state.entries.items) |entry| if (std.mem.eql(u8, entry.text.items, word)) {
                        seen += 1;
                    };
                    try std.testing.expect(seen <= 1);
                }
                if (seq.len > 0 and state.count() > 1) {
                    for (1..state.count()) |idx| {
                        try std.testing.expect(!std.mem.eql(u8, state.entryText(idx - 1).?, state.entryText(idx).?));
                    }
                }
            }
        }
    }
}
