const std = @import("std");
const display_width = @import("../shared/display_width.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const image_attachments = @import("../images/image_attachments.zig");
const paste_blocks = @import("pasted_blocks.zig");
const editor_state = @import("editor_state.zig");
const text_boundaries = @import("text_boundaries.zig");
const skill_contract = @import("../skills/skill_contract.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
const experiment_build = @import("../config/experiment_build.zig");
const host_target = @import("../hosts/target.zig");

const Allocator = std.mem.Allocator;
const mentions_enabled = experiment_build.native and !host_target.is_wasm;

pub const SkillTokenSpan = struct {
    raw_start: usize,
    raw_end: usize,
    name: []const u8,
    path: []const u8,
    display_source: ?skill_contract.SkillSource = null,
    owns_trailing_separator: bool = false,
};

pub const Kind = enum {
    paste,
    image,
    skill,
};

const Entity = struct {
    kind: Kind,
    index: usize,
    id: usize = 0,
    span: entity_spans.Span,
};

const AutoSeparatorOwner = union(enum) {
    file,
    skill: usize,
};

const PendingAutoSeparator = struct {
    raw_offset: usize,
    owner: AutoSeparatorOwner,
};

pub const BindError = error{
    InvalidSkillTokenRange,
    OutOfMemory,
    Overflow,
};

/// Owns pasted block backing text and skill token strings. Image token records
/// are non-owning references to attachments held by the interactive runtime.
pub const State = struct {
    pasted_blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty,
    image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,
    skill_tokens: std.ArrayList(SkillTokenSpan) = .empty,
    /// Immutable peer mentions picked from the `@` list; each `id` and `label`
    /// is owned here. Compiled to `void` on stable, `libfx`, and wasm builds.
    pending_peer_mentions: if (mentions_enabled) std.ArrayList(agent_mentions.Ref) else void = if (mentions_enabled) .empty else {},
    pending_auto_separator: ?PendingAutoSeparator = null,
    next_paste_id: usize = 1,

    pub fn deinit(self: *State, alloc: Allocator) void {
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        self.image_tokens.deinit(alloc);
        self.clearSkillTokens(alloc);
        self.skill_tokens.deinit(alloc);
        if (comptime mentions_enabled) agent_mentions.deinitRefs(alloc, &self.pending_peer_mentions);
        self.* = .{};
    }

    pub fn clearImageAndSkillTokens(self: *State, alloc: Allocator) void {
        self.image_tokens.clearRetainingCapacity();
        self.clearSkillTokens(alloc);
        self.clearPeerMentions(alloc);
    }

    pub fn clearPeerMentions(self: *State, alloc: Allocator) void {
        if (comptime mentions_enabled) agent_mentions.clearRefs(alloc, &self.pending_peer_mentions);
    }

    pub fn bindPeerMention(self: *State, alloc: Allocator, ref: agent_mentions.Ref) Allocator.Error!bool {
        if (comptime !mentions_enabled) return false;
        return agent_mentions.bindOnPick(alloc, &self.pending_peer_mentions, ref);
    }

    pub fn prunePeerMentions(self: *State, alloc: Allocator, input: []const u8) void {
        if (comptime !mentions_enabled) return;
        var index: usize = 0;
        while (index < self.pending_peer_mentions.items.len) {
            const ref = self.pending_peer_mentions.items[index];
            if (ref.len == 1 + ref.label.len and agent_mentions.readsIn(input, ref.start, ref.label)) {
                index += 1;
                continue;
            }
            agent_mentions.freeRef(alloc, self.pending_peer_mentions.orderedRemove(index));
        }
    }

    pub fn reconcilePeerMentions(self: *State, alloc: Allocator, old_text: []const u8, new_text: []const u8) void {
        if (comptime !mentions_enabled) return;
        agent_mentions.reconcileEdits(alloc, &self.pending_peer_mentions, old_text, new_text);
    }

    pub fn peerMentionsSlice(self: *const State) []const agent_mentions.Ref {
        if (comptime !mentions_enabled) return &.{};
        return self.pending_peer_mentions.items;
    }

    pub fn resetForSession(self: *State, alloc: Allocator) void {
        self.clearImageAndSkillTokens(alloc);
        if (self.pasted_blocks.items.len > 0) {
            debug_trace.logf(
                "input",
                "pasted blocks dropped count={d} reason=session_reset",
                .{self.pasted_blocks.items.len},
            );
        }
        paste_blocks.clearBlocks(alloc, &self.pasted_blocks);
        self.next_paste_id = 1;
    }

    pub fn discardPendingAutoSeparator(self: *State) void {
        self.pending_auto_separator = null;
    }

    pub fn registerPastedBlockAssumeCapacity(
        self: *State,
        block: paste_blocks.PastedBlock,
    ) void {
        var index: usize = 0;
        while (index < self.pasted_blocks.items.len and
            self.pasted_blocks.items[index].span.raw_start < block.span.raw_start) : (index += 1)
        {}
        self.pasted_blocks.insertAssumeCapacity(index, block);
    }

    pub fn registerImageTokenAssumeCapacity(
        self: *State,
        token: entity_spans.ImageTokenSpan,
    ) void {
        var index: usize = 0;
        while (index < self.image_tokens.items.len and
            self.image_tokens.items[index].span.raw_start < token.span.raw_start) : (index += 1)
        {}
        self.image_tokens.insertAssumeCapacity(index, token);
    }

    pub fn registerSkillTokenAssumeCapacity(
        self: *State,
        token: SkillTokenSpan,
    ) void {
        self.insertSkillTokenSortedAssumeCapacity(token);
    }

    pub fn isValidImageToken(
        self: *const State,
        input: []const u8,
        token: entity_spans.ImageTokenSpan,
    ) bool {
        _ = self;
        return validImageToken(input, token);
    }

    pub fn isValidSkillToken(
        self: *const State,
        input: []const u8,
        token: SkillTokenSpan,
    ) bool {
        _ = self;
        return validSkillToken(input, token);
    }

    pub fn nextPasteIdAfter(
        self: *const State,
        blocks: []const paste_blocks.PastedBlock,
    ) error{Overflow}!usize {
        var next_id = self.next_paste_id;
        for (blocks) |block| {
            if (block.id >= next_id) {
                next_id = try std.math.add(usize, block.id, 1);
            }
        }
        return next_id;
    }

    pub fn replace(
        self: *State,
        alloc: Allocator,
        next_pasted_blocks: *std.ArrayList(paste_blocks.PastedBlock),
        next_image_tokens: *std.ArrayList(entity_spans.ImageTokenSpan),
        next_skill_tokens: *std.ArrayList(SkillTokenSpan),
    ) void {
        paste_blocks.deinitBlocks(alloc, &self.pasted_blocks);
        self.image_tokens.deinit(alloc);
        self.clearSkillTokens(alloc);
        self.skill_tokens.deinit(alloc);

        self.pasted_blocks = next_pasted_blocks.*;
        next_pasted_blocks.* = .empty;
        self.image_tokens = next_image_tokens.*;
        next_image_tokens.* = .empty;
        self.skill_tokens = next_skill_tokens.*;
        next_skill_tokens.* = .empty;
        // Restored history/draft replacements never re-bind `relation: .peer`.
        self.clearPeerMentions(alloc);
        self.pending_auto_separator = null;
    }

    pub fn entityStartingAt(
        self: *const State,
        input: []const u8,
        raw_start: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (block.span.raw_start != raw_start) continue;
            const span = paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                raw_start,
                self.pasted_blocks.items,
            ) orelse return null;
            return .{
                .kind = .paste,
                .index = index,
                .id = block.id,
                .span = .{ .raw_start = span.start, .raw_end = span.end },
            };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (token.span.raw_start != raw_start) continue;
            if (!validImageToken(input, token)) return null;
            return .{
                .kind = .image,
                .index = index,
                .id = token.id,
                .span = token.span,
            };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start != raw_start) continue;
            if (!validSkillToken(input, token)) return null;
            return .{
                .kind = .skill,
                .index = index,
                .span = .{ .raw_start = token.raw_start, .raw_end = token.raw_end },
            };
        }
        return null;
    }

    pub fn entityEndingAt(
        self: *const State,
        input: []const u8,
        raw_end: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (block.span.raw_end != raw_end) continue;
            if (paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                block.span.raw_start,
                self.pasted_blocks.items,
            ) == null) return null;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (token.span.raw_end != raw_end) continue;
            if (!validImageToken(input, token)) return null;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_end != raw_end) continue;
            if (!validSkillToken(input, token)) return null;
            return .{
                .kind = .skill,
                .index = index,
                .span = .{ .raw_start = token.raw_start, .raw_end = token.raw_end },
            };
        }
        return null;
    }

    pub fn entityContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (!block.span.contains(raw_offset)) continue;
            if (paste_blocks.registeredPlaceholderSpanStartingAt(
                input,
                block.span.raw_start,
                self.pasted_blocks.items,
            ) == null) return null;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (!token.span.contains(raw_offset)) continue;
            if (!validImageToken(input, token)) return null;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            const span = entity_spans.Span{ .raw_start = token.raw_start, .raw_end = token.raw_end };
            if (!span.contains(raw_offset)) continue;
            if (!validSkillToken(input, token)) return null;
            return .{ .kind = .skill, .index = index, .span = span };
        }
        return null;
    }

    pub fn entityOverlapping(
        self: *const State,
        raw_start: usize,
        raw_end: usize,
    ) ?Entity {
        const edit_span = entity_spans.Span{ .raw_start = raw_start, .raw_end = raw_end };
        for (self.pasted_blocks.items, 0..) |block, index| {
            if (!entity_spans.overlaps(block.span, edit_span)) continue;
            return .{ .kind = .paste, .index = index, .id = block.id, .span = block.span };
        }
        for (self.image_tokens.items, 0..) |token, index| {
            if (!entity_spans.overlaps(token.span, edit_span)) continue;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        for (self.skill_tokens.items, 0..) |token, index| {
            const span = entity_spans.Span{ .raw_start = token.raw_start, .raw_end = token.raw_end };
            if (!entity_spans.overlaps(span, edit_span)) continue;
            return .{ .kind = .skill, .index = index, .span = span };
        }
        return null;
    }

    pub fn entityEndingAtOrContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        if (self.entityEndingAt(input, raw_offset)) |entity| return entity;
        return self.entityContaining(input, raw_offset);
    }

    pub fn entityStartingAtOrContaining(
        self: *const State,
        input: []const u8,
        raw_offset: usize,
    ) ?Entity {
        if (self.entityStartingAt(input, raw_offset)) |entity| return entity;
        return self.entityContaining(input, raw_offset);
    }

    pub fn remove(self: *State, alloc: Allocator, entity: Entity) ?usize {
        switch (entity.kind) {
            .paste => {
                const removed = self.pasted_blocks.orderedRemove(entity.index);
                debug_trace.logf(
                    "input",
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=atomic_entity_delete",
                    .{ removed.id, removed.text.len },
                );
                alloc.free(removed.text);
                return null;
            },
            .image => {
                _ = self.image_tokens.orderedRemove(entity.index);
                debug_trace.logf(
                    "input",
                    "placeholder backing dropped kind=image id={d} reason=atomic_entity_delete",
                    .{entity.id},
                );
                return entity.id;
            },
            .skill => {
                self.removeSkillTokenAt(alloc, entity.index);
                return null;
            },
        }
    }

    pub fn convertSkillTokenContaining(
        self: *State,
        alloc: Allocator,
        raw_offset: usize,
    ) void {
        if (self.skillTokenIndexContaining(raw_offset)) |index| {
            self.removeSkillTokenAt(alloc, index);
        }
    }

    pub fn shiftForInsert(
        self: *State,
        alloc: Allocator,
        raw_offset: usize,
        byte_len: usize,
    ) void {
        if (byte_len == 0) return;

        var skill_index: usize = 0;
        while (skill_index < self.skill_tokens.items.len) {
            const token = &self.skill_tokens.items[skill_index];
            if (insertSplitsSeparator(token.raw_end, raw_offset)) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterInsert(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
            }, raw_offset, byte_len) orelse {
                self.removeSkillTokenAt(alloc, skill_index);
                continue;
            };
            token.raw_start = projected.raw_start;
            token.raw_end = projected.raw_end;
            skill_index += 1;
        }

        if (comptime mentions_enabled) {
            var peer_index: usize = 0;
            while (peer_index < self.pending_peer_mentions.items.len) {
                const ref = &self.pending_peer_mentions.items[peer_index];
                const end = std.math.add(usize, ref.start, ref.len) catch {
                    agent_mentions.freeRef(alloc, self.pending_peer_mentions.orderedRemove(peer_index));
                    continue;
                };
                const projected = entity_spans.afterInsert(.{
                    .raw_start = ref.start,
                    .raw_end = end,
                }, raw_offset, byte_len) orelse {
                    agent_mentions.freeRef(alloc, self.pending_peer_mentions.orderedRemove(peer_index));
                    continue;
                };
                ref.start = projected.raw_start;
                peer_index += 1;
            }
        }

        var paste_index: usize = 0;
        while (paste_index < self.pasted_blocks.items.len) {
            const block = &self.pasted_blocks.items[paste_index];
            const projected = entity_spans.afterInsert(block.span, raw_offset, byte_len) orelse {
                debug_trace.logf(
                    "input",
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=interior_insert",
                    .{ block.id, block.text.len },
                );
                const removed = self.pasted_blocks.orderedRemove(paste_index);
                alloc.free(removed.text);
                continue;
            };
            block.span = projected;
            paste_index += 1;
        }

        var image_index: usize = 0;
        while (image_index < self.image_tokens.items.len) {
            const token = &self.image_tokens.items[image_index];
            if (insertSplitsSeparator(token.span.raw_end, raw_offset)) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterInsert(token.span, raw_offset, byte_len) orelse {
                debug_trace.logf(
                    "input",
                    "placeholder registration dropped kind=image id={d} reason=interior_insert",
                    .{token.id},
                );
                _ = self.image_tokens.orderedRemove(image_index);
                continue;
            };
            token.span = projected;
            image_index += 1;
        }
    }

    pub fn adjustForDelete(
        self: *State,
        alloc: Allocator,
        start: usize,
        end: usize,
    ) void {
        var skill_index: usize = 0;
        while (skill_index < self.skill_tokens.items.len) {
            const token = &self.skill_tokens.items[skill_index];
            if (deleteTakesSeparator(token.raw_end, start, end)) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterDelete(.{
                .raw_start = token.raw_start,
                .raw_end = token.raw_end,
            }, start, end) orelse {
                self.removeSkillTokenAt(alloc, skill_index);
                continue;
            };
            token.raw_start = projected.raw_start;
            token.raw_end = projected.raw_end;
            skill_index += 1;
        }

        if (comptime mentions_enabled) {
            var peer_index: usize = 0;
            while (peer_index < self.pending_peer_mentions.items.len) {
                const ref = &self.pending_peer_mentions.items[peer_index];
                const ref_end = std.math.add(usize, ref.start, ref.len) catch {
                    agent_mentions.freeRef(alloc, self.pending_peer_mentions.orderedRemove(peer_index));
                    continue;
                };
                const projected = entity_spans.afterDelete(.{
                    .raw_start = ref.start,
                    .raw_end = ref_end,
                }, start, end) orelse {
                    agent_mentions.freeRef(alloc, self.pending_peer_mentions.orderedRemove(peer_index));
                    continue;
                };
                ref.start = projected.raw_start;
                peer_index += 1;
            }
        }

        var paste_index: usize = 0;
        while (paste_index < self.pasted_blocks.items.len) {
            const block = &self.pasted_blocks.items[paste_index];
            const projected = entity_spans.afterDelete(block.span, start, end) orelse {
                const removed = self.pasted_blocks.orderedRemove(paste_index);
                debug_trace.logf(
                    "input",
                    "placeholder backing dropped kind=paste id={d} backing_bytes={d} reason=range_delete",
                    .{ removed.id, removed.text.len },
                );
                alloc.free(removed.text);
                continue;
            };
            block.span = projected;
            paste_index += 1;
        }

        var image_index: usize = 0;
        while (image_index < self.image_tokens.items.len) {
            const token = &self.image_tokens.items[image_index];
            if (deleteTakesSeparator(token.span.raw_end, start, end)) {
                token.owns_trailing_separator = false;
            }
            const projected = entity_spans.afterDelete(token.span, start, end) orelse {
                debug_trace.logf(
                    "input",
                    "placeholder registration dropped kind=image id={d} reason=range_delete",
                    .{token.id},
                );
                _ = self.image_tokens.orderedRemove(image_index);
                continue;
            };
            token.span = projected;
            image_index += 1;
        }
    }

    pub fn bindSkillToken(
        self: *State,
        alloc: Allocator,
        editor: *editor_state.State,
        replace_start: usize,
        replace_end: usize,
        name: []const u8,
        path: []const u8,
        display_source: ?skill_contract.SkillSource,
    ) BindError!void {
        if (replace_start > replace_end or replace_end > editor.input.items.len) {
            return error.InvalidSkillTokenRange;
        }

        const append_separator = shouldAppendSkillTokenSeparator(
            editor.input.items,
            replace_end,
        );
        const token_len = try std.math.add(usize, 1, name.len);
        const inserted_len = try std.math.add(
            usize,
            token_len,
            @intFromBool(append_separator),
        );
        const retained_len = editor.input.items.len - (replace_end - replace_start);
        const final_len = try std.math.add(usize, retained_len, inserted_len);
        const raw = try alloc.print(
            "${s}{s}",
            .{ name, if (append_separator) " " else "" },
        );
        defer alloc.free(raw);

        const owned_name = try alloc.dupe(u8, name);
        errdefer alloc.free(owned_name);
        const owned_path = try alloc.dupe(u8, path);
        errdefer alloc.free(owned_path);
        try editor.input.ensureTotalCapacity(alloc, final_len);
        try self.skill_tokens.ensureTotalCapacity(
            alloc,
            try std.math.add(usize, self.skill_tokens.items.len, 1),
        );

        self.pending_auto_separator = null;
        if (replace_start < replace_end) {
            self.adjustForDelete(alloc, replace_start, replace_end);
            std.debug.assert(editor.deleteTextRange(replace_start, replace_end));
        }
        _ = editor.setCursor(replace_start);
        self.convertSkillTokenContaining(alloc, replace_start);
        editor.insertSliceAssumeCapacity(raw);
        self.shiftForInsert(alloc, replace_start, raw.len);
        self.prunePeerMentions(alloc, editor.input.items);
        self.insertSkillTokenSortedAssumeCapacity(.{
            .raw_start = replace_start,
            .raw_end = replace_start + token_len,
            .name = owned_name,
            .path = owned_path,
            .display_source = display_source,
            .owns_trailing_separator = append_separator,
        });
        _ = editor.setCursor(replace_start + inserted_len);
        if (append_separator) {
            self.pending_auto_separator = .{
                .raw_offset = replace_start + token_len,
                .owner = .{ .skill = replace_start },
            };
        }
    }

    pub fn skillTokenInsertedLen(
        self: *const State,
        input: []const u8,
        replace_end: usize,
        name: []const u8,
    ) usize {
        _ = self;
        return 1 + name.len + @as(
            usize,
            if (shouldAppendSkillTokenSeparator(input, replace_end)) 1 else 0,
        );
    }

    pub fn markFileCompletionSeparator(
        self: *State,
        input: []const u8,
        cursor: usize,
        raw_offset: usize,
    ) void {
        if (raw_offset >= input.len or
            input[raw_offset] != ' ' or
            cursor != raw_offset + 1)
        {
            self.pending_auto_separator = null;
            return;
        }
        self.pending_auto_separator = .{
            .raw_offset = raw_offset,
            .owner = .file,
        };
    }

    /// Whether a typed `byte` at `cursor` is the space fx already added
    /// there, so the composer keeps that one instead of adding a second.
    /// Claiming gives the space to the person: the next typed space adds one.
    pub fn claimAutoSeparator(
        self: *State,
        input: []const u8,
        cursor: usize,
        byte: u8,
    ) bool {
        if (self.claimPendingAutoSeparator(input, cursor, byte)) return true;
        return byte == ' ' and self.claimImageSeparator(input, cursor);
    }

    /// The part of `pasted` that a paste at `cursor` inserts: all of it, but
    /// its first space when an image's own separator ends at `cursor`, since
    /// that separator stands in for it. The image keeps its separator, so an
    /// undo of the paste leaves the draft as it was. Changes nothing.
    pub fn textToPasteAt(self: *const State, input: []const u8, cursor: usize, pasted: []const u8) []const u8 {
        if (pasted.len == 0 or pasted[0] != ' ') return pasted;
        if (self.imageWithSeparatorEndingAt(input, cursor) == null) return pasted;
        return pasted[1..];
    }

    /// Gives the image's separator that ends at `cursor` to the person. It
    /// stays the image's until a space is typed, or pasted alone, right
    /// after it, also after an undo or an edit elsewhere, unlike the
    /// one-shot separator of a completion.
    pub fn claimImageSeparator(self: *State, input: []const u8, cursor: usize) bool {
        const image = self.imageWithSeparatorEndingAt(input, cursor) orelse return false;
        self.image_tokens.items[image.index].owns_trailing_separator = false;
        return true;
    }

    /// The image whose own separator, the space fx added after it, ends at
    /// `cursor`. Backspace there deletes the image with it, as Backspace
    /// right after the placeholder did before fx added the space.
    pub fn imageWithSeparatorEndingAt(self: *const State, input: []const u8, cursor: usize) ?Entity {
        if (cursor == 0 or cursor > input.len or input[cursor - 1] != ' ') return null;
        for (self.image_tokens.items, 0..) |token, index| {
            if (token.span.raw_end + 1 != cursor) continue;
            if (!token.owns_trailing_separator or !validImageToken(input, token)) return null;
            return .{ .kind = .image, .index = index, .id = token.id, .span = token.span };
        }
        return null;
    }

    fn claimPendingAutoSeparator(
        self: *State,
        input: []const u8,
        cursor: usize,
        byte: u8,
    ) bool {
        const pending = self.pending_auto_separator orelse return false;
        if (byte != ' ' or
            pending.raw_offset >= input.len or
            input[pending.raw_offset] != ' ' or
            cursor != pending.raw_offset + 1)
        {
            self.pending_auto_separator = null;
            return false;
        }

        switch (pending.owner) {
            .file => {},
            .skill => |raw_start| {
                const index = self.skillTokenIndexStartingAt(raw_start) orelse {
                    self.pending_auto_separator = null;
                    return false;
                };
                const token = &self.skill_tokens.items[index];
                if (token.raw_end != pending.raw_offset or !token.owns_trailing_separator) {
                    self.pending_auto_separator = null;
                    return false;
                }
                token.owns_trailing_separator = false;
            },
        }

        self.pending_auto_separator = null;
        return true;
    }

    /// Where a backward run scan from `cursor` stops, as
    /// `text_boundaries.previousRunStart` does, when it also stops at the end
    /// of a registered entity and gives the entity's start. A scan reaches an
    /// entity end at the cursor, and before it only one that starts a
    /// character; the entity's own last character is never a space, so it
    /// stops at the last such end it meets.
    pub fn previousRunStart(
        self: *const State,
        input: []const u8,
        cursor: usize,
        lower_bound: usize,
        run: text_boundaries.Run,
    ) usize {
        const upper_cursor = @min(cursor, input.len);
        var upper = upper_cursor;
        const lower = @min(lower_bound, upper);
        while (self.lastEntityEndingWithin(input, lower, upper)) |entity| {
            const entity_end = entity.span.raw_end;
            if (entity_end == upper_cursor or text_boundaries.isCharacterStart(input, entity_end)) {
                const start = text_boundaries.previousRunStart(input, cursor, entity_end, run);
                return if (start == entity_end) entity.span.raw_start else start;
            }
            upper = entity_end - 1;
        }
        return text_boundaries.previousRunStart(input, cursor, lower, run);
    }

    /// The registered entity with the last end after `lower` and at or before
    /// `upper` that `entityEndingAt` finds there.
    fn lastEntityEndingWithin(self: *const State, input: []const u8, lower: usize, upper: usize) ?Entity {
        var last: ?Entity = null;
        for (self.pasted_blocks.items) |block| last = laterEntityEnding(self, input, lower, upper, block.span.raw_end, last);
        for (self.image_tokens.items) |token| last = laterEntityEnding(self, input, lower, upper, token.span.raw_end, last);
        for (self.skill_tokens.items) |token| last = laterEntityEnding(self, input, lower, upper, token.raw_end, last);
        return last;
    }

    /// Where deleting `entity` whole, with the cursor at `cursor`, ends: past
    /// the separator fx added after it when that separator would be left
    /// over. A skill's goes in a forward delete. An image's goes either way
    /// unless it is all that would keep text before the image apart from
    /// text after it.
    pub fn atomicDeleteEnd(
        self: *const State,
        input: []const u8,
        cursor: usize,
        entity: Entity,
    ) usize {
        const owns_separator = switch (entity.kind) {
            .paste => false,
            .skill => cursor == entity.span.raw_start and
                self.skill_tokens.items[entity.index].owns_trailing_separator,
            .image => self.image_tokens.items[entity.index].owns_trailing_separator and
                !(textTouchesBefore(input, entity.span.raw_start) and textTouchesAfter(input, entity.span.raw_end + 1)),
        };
        const raw_end = entity.span.raw_end;
        if (!owns_separator or raw_end >= input.len or input[raw_end] != ' ') return raw_end;
        return raw_end + 1;
    }

    fn clearSkillTokens(self: *State, alloc: Allocator) void {
        for (self.skill_tokens.items) |token| {
            alloc.free(token.name);
            alloc.free(token.path);
        }
        self.skill_tokens.clearRetainingCapacity();
        self.pending_auto_separator = null;
    }

    fn insertSkillTokenSortedAssumeCapacity(
        self: *State,
        token: SkillTokenSpan,
    ) void {
        var index: usize = 0;
        while (index < self.skill_tokens.items.len and
            self.skill_tokens.items[index].raw_start < token.raw_start) : (index += 1)
        {}
        self.skill_tokens.insertAssumeCapacity(index, token);
    }

    fn removeSkillTokenAt(self: *State, alloc: Allocator, index: usize) void {
        const token = self.skill_tokens.orderedRemove(index);
        alloc.free(token.name);
        alloc.free(token.path);
    }

    fn skillTokenIndexStartingAt(self: *const State, raw_start: usize) ?usize {
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start == raw_start) return index;
            if (token.raw_start > raw_start) return null;
        }
        return null;
    }

    fn skillTokenIndexContaining(self: *const State, raw_offset: usize) ?usize {
        for (self.skill_tokens.items, 0..) |token, index| {
            if (token.raw_start < raw_offset and raw_offset < token.raw_end) return index;
            if (token.raw_start >= raw_offset) return null;
        }
        return null;
    }
};

fn laterEntityEnding(
    state: *const State,
    input: []const u8,
    lower: usize,
    upper: usize,
    end: usize,
    last: ?Entity,
) ?Entity {
    if (end <= lower or end > upper) return last;
    if (last) |entity| if (end <= entity.span.raw_end) return last;
    return state.entityEndingAt(input, end) orelse last;
}

fn validImageToken(input: []const u8, token: entity_spans.ImageTokenSpan) bool {
    if (!token.span.isValid(input.len)) return false;
    const match = image_attachments.matchImagePlaceholder(
        input,
        token.span.raw_start,
    ) orelse return false;
    return match.id == token.id and
        token.span.raw_start + match.length == token.span.raw_end;
}

fn validSkillToken(input: []const u8, token: SkillTokenSpan) bool {
    if (token.raw_start >= token.raw_end or token.raw_end > input.len) return false;
    const raw = input[token.raw_start..token.raw_end];
    return raw.len == token.name.len + 1 and
        raw[0] == '$' and
        std.mem.eql(u8, raw[1..], token.name);
}

/// Whether an image placeholder inserted at `raw_offset` of `input` needs a
/// space after it: the text after it, or the next character the person
/// types at the end, would touch it.
pub fn imageSeparatorNeeded(input: []const u8, raw_offset: usize) bool {
    return raw_offset >= input.len or !std.ascii.isWhitespace(input[raw_offset]);
}

/// Whether a character that is not whitespace ends right at `offset`.
fn textTouchesBefore(input: []const u8, offset: usize) bool {
    return offset > 0 and !std.ascii.isWhitespace(input[offset - 1]);
}

/// Whether a character that is not whitespace starts right at `offset`.
fn textTouchesAfter(input: []const u8, offset: usize) bool {
    return offset < input.len and !std.ascii.isWhitespace(input[offset]);
}

/// An insertion at an entity's end goes between the entity and its separator.
fn insertSplitsSeparator(entity_end: usize, raw_offset: usize) bool {
    return raw_offset == entity_end;
}

/// A deletion of `start..end` removes the separator right after an entity.
fn deleteTakesSeparator(entity_end: usize, start: usize, end: usize) bool {
    return start <= entity_end and end > entity_end;
}

fn shouldAppendSkillTokenSeparator(input: []const u8, replace_end: usize) bool {
    if (replace_end >= input.len) return true;
    return text_boundaries.isWordCharacter(display_width.decodeNextRune(input, replace_end).codepoint);
}

test "a skill token gets a separator only before a word character" {
    for ([_][]const u8{ "", "x", "7", "_", "é", "日", "µ", "½" }) |after| {
        try std.testing.expect(shouldAppendSkillTokenSeparator(after, 0));
    }
    for ([_][]const u8{ " ", "\n", "'", ".", "—", "。", "™", "・", "🙂", "\u{a0}" }) |after| {
        try std.testing.expect(!shouldAppendSkillTokenSeparator(after, 0));
    }
}

test "registered entity lookup accepts only canonical registered bytes" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    const placeholder = "[Pasted text #1, 2 lines]";
    try state.pasted_blocks.append(alloc, .{
        .id = 1,
        .text = try alloc.dupe(u8, "first\nsecond"),
        .line_count = 2,
        .span = .{ .raw_start = 0, .raw_end = placeholder.len },
    });

    try std.testing.expectEqual(
        Kind.paste,
        state.entityStartingAt(placeholder, 0).?.kind,
    );
    try std.testing.expect(state.entityStartingAt("[Pasted text #1, 3 lines]", 0) == null);
}

test "registered entity projections shift external edits and drop interior edits" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try state.skill_tokens.append(alloc, .{
        .raw_start = 4,
        .raw_end = 11,
        .name = try alloc.dupe(u8, "review"),
        .path = try alloc.dupe(u8, "/skills/review.md"),
    });

    state.shiftForInsert(alloc, 2, 3);
    try std.testing.expectEqual(@as(usize, 7), state.skill_tokens.items[0].raw_start);
    try std.testing.expectEqual(@as(usize, 14), state.skill_tokens.items[0].raw_end);

    state.adjustForDelete(alloc, 8, 9);
    try std.testing.expectEqual(@as(usize, 0), state.skill_tokens.items.len);
}

test "skill binding and separator claim form one atomic state transition" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    var editor: editor_state.State = .{};
    defer editor.deinit(alloc);

    try editor.setText(alloc, "$rev");
    try state.bindSkillToken(
        alloc,
        &editor,
        0,
        editor.input.items.len,
        "review",
        "/skills/review.md",
        null,
    );
    try std.testing.expectEqualStrings("$review ", editor.input.items);
    try std.testing.expect(state.skill_tokens.items[0].owns_trailing_separator);
    try std.testing.expect(state.claimPendingAutoSeparator(
        editor.input.items,
        editor.cursor,
        ' ',
    ));
    try std.testing.expect(!state.skill_tokens.items[0].owns_trailing_separator);
    try std.testing.expectEqualStrings("$review ", editor.input.items);
}

test "an image placeholder gets a separator unless whitespace already follows it" {
    for ([_][]const u8{ "", "x", "[", ",", "é" }) |after| {
        try std.testing.expect(imageSeparatorNeeded(after, 0));
    }
    for ([_][]const u8{ " ", "\n", "\t" }) |after| {
        try std.testing.expect(!imageSeparatorNeeded(after, 0));
    }
}

fn testImageWithSeparator(alloc: Allocator, state: *State, raw_start: usize) !void {
    try state.image_tokens.append(alloc, .{
        .id = 1,
        .span = .{ .raw_start = raw_start, .raw_end = raw_start + "[Image #1]".len },
        .owns_trailing_separator = true,
    });
}

test "a space typed right after an image's separator is that separator, once" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const input = "[Image #1] ";
    try testImageWithSeparator(alloc, &state, 0);

    try std.testing.expect(!state.claimAutoSeparator(input, input.len, 'a'));
    try std.testing.expect(state.image_tokens.items[0].owns_trailing_separator);
    try std.testing.expect(!state.claimAutoSeparator(input, input.len - 1, ' '));
    try std.testing.expect(state.claimAutoSeparator(input, input.len, ' '));
    try std.testing.expect(!state.image_tokens.items[0].owns_trailing_separator);
    try std.testing.expect(!state.claimAutoSeparator(input, input.len, ' '));
}

test "an image keeps its separator through edits after it and loses it to edits on it" {
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);
    const end = "[Image #1]".len;
    try testImageWithSeparator(alloc, &state, 0);

    state.shiftForInsert(alloc, end + 1, 3);
    state.adjustForDelete(alloc, end + 1, end + 4);
    try std.testing.expect(state.image_tokens.items[0].owns_trailing_separator);

    state.adjustForDelete(alloc, end, end + 1);
    try std.testing.expect(!state.image_tokens.items[0].owns_trailing_separator);

    state.image_tokens.items[0].owns_trailing_separator = true;
    state.shiftForInsert(alloc, end, 1);
    try std.testing.expect(!state.image_tokens.items[0].owns_trailing_separator);
}

test "deleting an image takes its separator only where nothing would then touch" {
    const alloc = std.testing.allocator;
    const Case = struct { input: []const u8, raw_start: usize, takes: bool };
    const cases = [_]Case{
        .{ .input = "[Image #1] tail", .raw_start = 0, .takes = true },
        .{ .input = "look [Image #1] tail", .raw_start = 5, .takes = true },
        .{ .input = "look\n[Image #1] tail", .raw_start = 5, .takes = true },
        .{ .input = "look:[Image #1] tail", .raw_start = 5, .takes = false },
        .{ .input = "[Image #1]tail", .raw_start = 0, .takes = false },
    };
    for (cases) |case| {
        var state: State = .{};
        defer state.deinit(alloc);
        try testImageWithSeparator(alloc, &state, case.raw_start);
        const entity = state.entityStartingAt(case.input, case.raw_start).?;
        const end = entity.span.raw_end + @intFromBool(case.takes);
        try std.testing.expectEqual(end, state.atomicDeleteEnd(case.input, entity.span.raw_start, entity));
        try std.testing.expectEqual(end, state.atomicDeleteEnd(case.input, entity.span.raw_end, entity));

        state.image_tokens.items[0].owns_trailing_separator = false;
        try std.testing.expectEqual(entity.span.raw_end, state.atomicDeleteEnd(case.input, entity.span.raw_start, entity));
    }
}

test "deleting an image after text takes its separator when only whitespace or nothing follows it" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "look:[Image #1] ", "look:[Image #1]  tail", "look:[Image #1] \ntail" }) |input| {
        var state: State = .{};
        defer state.deinit(alloc);
        try testImageWithSeparator(alloc, &state, "look:".len);
        const entity = state.entityStartingAt(input, "look:".len).?;
        try std.testing.expectEqual(entity.span.raw_end + 1, state.atomicDeleteEnd(input, entity.span.raw_start, entity));
        try std.testing.expectEqual(entity.span.raw_end + 1, state.atomicDeleteEnd(input, entity.span.raw_end, entity));
    }
}

test "peer mentions shift on outer edits, drop on inner/suffix edits, and clear on reset or replace" {
    if (comptime !mentions_enabled) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(alloc);

    try std.testing.expect(try state.bindPeerMention(alloc, .{
        .start = 4,
        .len = "@calm-fox".len,
        .relation = .peer,
        .id = "sess-1",
        .label = "calm-fox",
    }));
    state.shiftForInsert(alloc, 0, 3);
    try std.testing.expectEqual(@as(usize, 7), state.peerMentionsSlice()[0].start);
    try std.testing.expectEqualStrings("sess-1", state.peerMentionsSlice()[0].id);

    state.adjustForDelete(alloc, 0, 2);
    try std.testing.expectEqual(@as(usize, 5), state.peerMentionsSlice()[0].start);

    // Extending the handle drops it via prunePeerMentions; trailing punctuation keeps it.
    state.prunePeerMentions(alloc, "01234@calm-fox!");
    try std.testing.expectEqual(@as(usize, 1), state.peerMentionsSlice().len);
    state.prunePeerMentions(alloc, "01234@calm-fox2");
    try std.testing.expectEqual(@as(usize, 0), state.peerMentionsSlice().len);

    // History/draft replacement clears peer mentions (never re-bound).
    try std.testing.expect(try state.bindPeerMention(alloc, .{
        .start = 0,
        .len = "@calm-fox".len,
        .relation = .peer,
        .id = "sess-1",
        .label = "calm-fox",
    }));
    var empty_pastes: std.ArrayList(paste_blocks.PastedBlock) = .empty;
    var empty_images: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
    var empty_skills: std.ArrayList(SkillTokenSpan) = .empty;
    state.replace(alloc, &empty_pastes, &empty_images, &empty_skills);
    try std.testing.expectEqual(@as(usize, 0), state.peerMentionsSlice().len);

    // Interior insert and clear drop pending peer mentions.
    try std.testing.expect(try state.bindPeerMention(alloc, .{
        .start = 0,
        .len = "@calm-fox".len,
        .relation = .peer,
        .id = "sess-1",
        .label = "calm-fox",
    }));
    state.shiftForInsert(alloc, 3, 1);
    try std.testing.expectEqual(@as(usize, 0), state.peerMentionsSlice().len);

    try std.testing.expect(try state.bindPeerMention(alloc, .{
        .start = 0,
        .len = "@calm-fox".len,
        .relation = .peer,
        .id = "sess-1",
        .label = "calm-fox",
    }));
    state.clearImageAndSkillTokens(alloc);
    try std.testing.expectEqual(@as(usize, 0), state.peerMentionsSlice().len);
}
