const std = @import("std");
const agents = @import("../agents/agents.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const paste_blocks = @import("../input/pasted_blocks.zig");
const composer_history = @import("../input/composer_history.zig");
const registered_entities = @import("../input/registered_entities.zig");
const image_attachments = @import("../images/image_attachments.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const io_mod = @import("../shared/io.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const sign_in_trace = @import("../auth/sign_in_trace.zig");
const entity_spans = @import("../shared/entity_spans.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const turn_clock = @import("../output/turn_clock.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const app_upgrade_runtime = @import("app_upgrade_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const submission_state = @import("../session/submission_state.zig");
const composer_menu = @import("composer_menu.zig");
const wait = @import("../wait/wait.zig");
const status_note = @import("../output/status_note.zig");
pub const PendingPhase = submission_state.PendingPhase;
const PendingPhaseError = submission_state.PendingPhaseError;
pub const PendingPromptDraft = submission_state.PendingPromptDraft;
pub const PendingSubmission = submission_state.PendingSubmission;
pub const PromptView = submission_state.PromptView;
pub const PendingSkillRefresh = submission_state.PendingSkillRefresh;
pub const PendingMcpReload = submission_state.PendingMcpReload;
pub const State = submission_state.State;

fn buildPendingPromptDraft(
    alloc: std.mem.Allocator,
    turn_id: u64,
    prompt_source: []const u8,
    image_source: []const types.ImageAttachment,
    skill_tokens: []const registered_entities.SkillTokenSpan,
) !PendingPromptDraft {
    if (turn_id == 0) return error.InvalidTurnId;

    const prompt = try alloc.dupe(u8, prompt_source);
    errdefer alloc.free(prompt);
    const images = try types.dupeImageAttachmentSlice(alloc, image_source);
    errdefer types.freeImageAttachmentSlice(alloc, images);

    const spans: []worker_runtime.SkillDisplaySpan = if (skill_tokens.len == 0)
        @constCast(&.{})
    else
        try alloc.alloc(worker_runtime.SkillDisplaySpan, skill_tokens.len);
    var span_count: usize = 0;
    errdefer {
        for (spans[0..span_count]) |span| {
            alloc.free(span.name);
            alloc.free(span.path);
        }
        if (spans.len > 0) alloc.free(spans);
    }
    while (span_count < skill_tokens.len) : (span_count += 1) {
        const token = skill_tokens[span_count];
        const name = try alloc.dupe(u8, token.name);
        errdefer alloc.free(name);
        spans[span_count] = .{
            .raw_start = token.raw_start,
            .raw_end = token.raw_end,
            .name = name,
            .path = try alloc.dupe(u8, token.path),
            .display_source = token.display_source,
            .owns_trailing_separator = token.owns_trailing_separator,
        };
    }

    return .{
        .turn_id = turn_id,
        .prompt = prompt,
        .images = images,
        .skill_display_spans = spans,
    };
}

/// Builds an owned recalled `composer_history.Snapshot` for `draft` via
/// `Snapshot.prepareRecall`, rewriting matched image placeholders and cloning
/// verified snapshots starting at `first_image_id` while projecting skill spans.
/// Caller frees the result with `composer_history.Snapshot.deinit` (RULES A8, RULES D7).
noinline fn preparePendingDraftRecall(alloc: std.mem.Allocator, draft: *const PendingPromptDraft, first_image_id: usize) !composer_history.Snapshot {
    const image_tokens = try alloc.alloc(entity_spans.ImageTokenSpan, draft.images.len);
    defer alloc.free(image_tokens);
    if (draft.images.len > 0) {
        const used = try alloc.alloc(bool, draft.images.len);
        defer alloc.free(used);
        @memset(used, false);
        var found: usize = 0;
        var cursor: usize = 0;
        while (cursor < draft.prompt.len) {
            if (image_attachments.matchImagePlaceholder(draft.prompt, cursor)) |match| {
                if (image_attachments.findImageIndexById(draft.images, match.id)) |index| if (!used[index]) {
                    used[index] = true;
                    image_tokens[found] = .{ .id = match.id, .span = .{ .raw_start = cursor, .raw_end = cursor + match.length } };
                    found += 1;
                };
                cursor += match.length;
            } else cursor += 1;
        }
        if (found != draft.images.len) return error.InvalidImageOccurrence;
    }
    const skill_tokens = try alloc.alloc(registered_entities.SkillTokenSpan, draft.skill_display_spans.len);
    defer alloc.free(skill_tokens);
    for (draft.skill_display_spans, skill_tokens) |s, *out| out.* = .{ .raw_start = s.raw_start, .raw_end = s.raw_end, .name = s.name, .path = s.path, .display_source = s.display_source, .owns_trailing_separator = s.owns_trailing_separator };
    const view: composer_history.Snapshot = .{ .text = .fromOwnedSlice(draft.prompt), .images = .fromOwnedSlice(draft.images), .image_tokens = .fromOwnedSlice(image_tokens), .skill_tokens = .fromOwnedSlice(skill_tokens) };
    return view.prepareRecall(alloc, first_image_id);
}

fn shiftCollapsedOffset(
    ranges: []const entity_spans.ByteRange,
    blocks: []const paste_blocks.PastedBlock,
    offset: usize,
) usize {
    var src: usize = 0;
    var dst: usize = 0;
    for (ranges, blocks) |range, block| {
        if (offset < range.end) break;
        src = range.end;
        dst = block.span.raw_end;
    }
    return dst + (offset - src);
}

/// Collapses every non-empty `" \t\r\n"`-trimmed text gap around `prepared`'s
/// sorted image and skill tokens into `PastedBlock`s starting at
/// `first_paste_id` and projects entity spans through the rewrite. Returns the
/// next unused paste id. Leaves `prepared` untouched and returns
/// `error.InvalidPasteRange` when no collapsible gap exists, an entity span is
/// invalid/unsorted/overlapping, or `paste_blocks.collapseRanges` falls back
/// without collapsing every range (RULES A8, RULES D7).
noinline fn collapsePreparedText(
    alloc: std.mem.Allocator,
    prepared: *composer_history.Snapshot,
    first_paste_id: usize,
) !usize {
    const text = prepared.text.items;
    const images = prepared.image_tokens.items;
    const skills = prepared.skill_tokens.items;
    const trim_chars = " \t\r\n";

    var ranges: std.ArrayList(entity_spans.ByteRange) = .empty;
    defer ranges.deinit(alloc);

    var cursor: usize = 0;
    var img_i: usize = 0;
    var skill_i: usize = 0;
    while (true) {
        const has_entity = img_i < images.len or skill_i < skills.len;
        const span: entity_spans.Span = if (has_entity) blk: {
            const take_image = if (img_i < images.len and skill_i < skills.len)
                images[img_i].span.raw_start <= skills[skill_i].raw_start
            else
                img_i < images.len;
            if (take_image) {
                const s = images[img_i].span;
                img_i += 1;
                break :blk s;
            }
            const s = skills[skill_i];
            skill_i += 1;
            break :blk .{ .raw_start = s.raw_start, .raw_end = s.raw_end };
        } else .{ .raw_start = text.len, .raw_end = text.len };
        if (has_entity and (span.raw_start < cursor or !span.isValid(text.len))) return error.InvalidPasteRange;
        var start = cursor;
        var end = span.raw_start;
        while (start < end and std.mem.findScalar(u8, trim_chars, text[start]) != null) : (start += 1) {}
        while (end > start and std.mem.findScalar(u8, trim_chars, text[end - 1]) != null) : (end -= 1) {}
        if (start < end) try ranges.append(alloc, .{ .start = start, .end = end });
        if (!has_entity) break;
        cursor = span.raw_end;
    }

    if (ranges.items.len == 0) return error.InvalidPasteRange;

    var collapsed = try paste_blocks.collapseRanges(alloc, text, ranges.items, 0, first_paste_id);
    errdefer collapsed.deinit(alloc);
    if (collapsed.blocks.items.len != ranges.items.len) return error.InvalidPasteRange;

    for (prepared.image_tokens.items) |*token| {
        token.span.raw_start = shiftCollapsedOffset(ranges.items, collapsed.blocks.items, token.span.raw_start);
        token.span.raw_end = shiftCollapsedOffset(ranges.items, collapsed.blocks.items, token.span.raw_end);
    }
    for (prepared.skill_tokens.items) |*token| {
        token.raw_start = shiftCollapsedOffset(ranges.items, collapsed.blocks.items, token.raw_start);
        token.raw_end = shiftCollapsedOffset(ranges.items, collapsed.blocks.items, token.raw_end);
    }
    prepared.text.deinit(alloc);
    paste_blocks.deinitBlocks(alloc, &prepared.pasted_blocks);
    prepared.text = collapsed.raw;
    prepared.pasted_blocks = collapsed.blocks;
    return collapsed.next_id;
}

noinline fn ensureRestoredEntityCapacity(alloc: std.mem.Allocator, entities: *registered_entities.State, pending_images: ?*std.ArrayList(types.ImageAttachment), prepared: *const composer_history.Snapshot) !void {
    try entities.pasted_blocks.ensureUnusedCapacity(alloc, prepared.pasted_blocks.items.len);
    try entities.image_tokens.ensureUnusedCapacity(alloc, prepared.image_tokens.items.len);
    try entities.skill_tokens.ensureUnusedCapacity(alloc, prepared.skill_tokens.items.len);
    if (pending_images) |images| try images.ensureUnusedCapacity(alloc, prepared.images.items.len);
}

noinline fn registerRestoredEntitiesAssumeCapacity(entities: *registered_entities.State, prepared: *composer_history.Snapshot, base: usize) bool {
    for (prepared.pasted_blocks.items) |block| {
        var shifted = block;
        shifted.span.raw_start += base;
        shifted.span.raw_end += base;
        entities.registerPastedBlockAssumeCapacity(shifted);
    }
    prepared.pasted_blocks.clearRetainingCapacity();
    for (prepared.image_tokens.items) |token| {
        var shifted = token;
        shifted.span.raw_start += base;
        shifted.span.raw_end += base;
        entities.registerImageTokenAssumeCapacity(shifted);
    }
    const had_skills = prepared.skill_tokens.items.len > 0;
    for (prepared.skill_tokens.items) |token| {
        var shifted = token;
        shifted.raw_start += base;
        shifted.raw_end += base;
        entities.registerSkillTokenAssumeCapacity(shifted);
    }
    prepared.skill_tokens.clearRetainingCapacity();
    return had_skills;
}

const collapsed_paste_slash_command_notice = "Slash commands can't include a collapsed paste.";

const CollapsedPasteSubmit = enum {
    allow_commands,
    refuse_known_command,
    prompt,
};

const Span = struct {
    start: usize,
    end: usize,
};

fn validRawImageToken(
    raw_input: []const u8,
    token: entity_spans.ImageTokenSpan,
) bool {
    if (!token.span.isValid(raw_input.len)) return false;
    const match = image_attachments.matchImagePlaceholder(
        raw_input,
        token.span.raw_start,
    ) orelse return false;
    return match.id == token.id and
        token.span.raw_start + match.length == token.span.raw_end;
}

fn projectedImageTokenAt(
    raw_input: []const u8,
    pasted_blocks: []const paste_blocks.PastedBlock,
    image_tokens: []const entity_spans.ImageTokenSpan,
    images: []const types.ImageAttachment,
    expanded_start: usize,
) ?Span {
    for (image_tokens) |token| {
        if (!validRawImageToken(raw_input, token)) continue;
        if (image_attachments.findImageIndexById(images, token.id) == null) continue;
        const start = paste_blocks.projectOffsetThroughExpansion(
            raw_input,
            pasted_blocks,
            token.span.raw_start,
        ) orelse continue;
        if (start < expanded_start) continue;
        if (start > expanded_start) return null;
        const end = paste_blocks.projectOffsetThroughExpansion(
            raw_input,
            pasted_blocks,
            token.span.raw_end,
        ) orelse return null;
        return .{ .start = start, .end = end };
    }
    return null;
}

fn pendingImagesPrefixEnd(
    raw_input: []const u8,
    expanded_text: []const u8,
    pasted_blocks: []const paste_blocks.PastedBlock,
    image_tokens: []const entity_spans.ImageTokenSpan,
    images: []const types.ImageAttachment,
) ?usize {
    var index: usize = 0;
    while (index < expanded_text.len and std.ascii.isWhitespace(expanded_text[index])) : (index += 1) {}

    var saw_placeholder = false;
    while (projectedImageTokenAt(
        raw_input,
        pasted_blocks,
        image_tokens,
        images,
        index,
    )) |projected| {
        saw_placeholder = true;
        index = projected.end;
        while (index < expanded_text.len and std.ascii.isWhitespace(expanded_text[index])) : (index += 1) {}
    }
    if (!saw_placeholder) return null;
    return index;
}

fn lookupSlashCommand(registry: command_specs.SlashRegistry, text: []const u8) ?*const command_specs.PackedSlashSpec {
    if (text.len == 0 or text[0] != '/') return null;
    var command_end: usize = 1;
    while (command_end < text.len and !std.ascii.isWhitespace(text[command_end])) : (command_end += 1) {}
    return registry.lookup(text[0..command_end]);
}

/// Inspects only unexpanded `raw_input` (never expanded paste text or autocomplete)
/// when a registered collapsed paste is present.
fn classifyCollapsedPasteSubmit(
    registry: command_specs.SlashRegistry,
    raw_input: []const u8,
    expanded_owned: bool,
    image_tokens: []const entity_spans.ImageTokenSpan,
    images: []const types.ImageAttachment,
) CollapsedPasteSubmit {
    if (!expanded_owned) return .allow_commands;
    const left_trimmed = std.mem.trimStart(u8, raw_input, " \t\r\n");
    if (lookupSlashCommand(registry, left_trimmed) != null) return .refuse_known_command;
    if (pendingImagesPrefixEnd(raw_input, raw_input, &.{}, image_tokens, images)) |command_start| {
        if (lookupSlashCommand(registry, raw_input[command_start..]) != null) return .refuse_known_command;
    }
    return .prompt;
}

pub fn SubmitRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        pub fn request_context_compaction(app: *App, agent: *AppAgent) !void {
            if (agent.submission.compaction_pending) return;
            const observed = agent.worker.compactionActivitySnapshot();
            if (observed.operation) |op| if (op.active()) return;
            defer app.shell.render_requests.request(.footer);
            if (!app.hasContextToCompact(agent)) {
                agent.worker.rejectCompactionActivity(.no_op);
                return;
            }
            if (agent.submission.pending != null or agent.worker.isProcessing() or
                agent.worker.queuedPromptCount() > 0 or agent.worker.contextCompactionStatus() != .idle)
            {
                agent.worker.rejectCompactionActivity(.busy);
                return;
            }
            agent.submission.compaction_operation = agent.worker.beginCompactionActivity(.manual, null);
            agent.submission.compaction_pending = true;
            collect_context_compaction(app, agent);
            if (agent.submission.compaction_pending) {
                debug_trace.logf("input", "manual_compaction_auth_pending", .{});
            }
        }

        fn collect_context_compaction(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(App, "enqueueContextCompaction")) return;
            if (!agent.submission.compaction_pending) return;
            admit_context_compaction(app, agent) catch |err| {
                settle_pending_compaction(agent, if (err == error.WorkerBusy) .{ .outcome = .busy } else compaction_activity.failure(err, .preparation, false));
                clear_context_compaction(app, agent, "admission_failed");
                debug_trace.logf("input", "manual compaction admission failed err={s}", .{@errorName(err)});
                app.shell.render_requests.request(.footer);
            };
        }

        fn admit_context_compaction(app: *App, agent: *AppAgent) !void {
            switch (try App.collectPendingPromptCredential(app, agent)) {
                .pending => return,
                .rejected => {
                    settle_pending_compaction(agent, compaction_activity.failure(error.CompactionAuthenticationRejected, .preparation, false));
                    clear_context_compaction(app, agent, "auth_rejected");
                    return;
                },
                .current => {},
            }
            const queued = try app.enqueueContextCompaction(agent, agent.submission.compaction_operation.?);
            if (!queued) settle_pending_compaction(agent, .{ .outcome = .busy });
            agent.submission.compaction_pending = false;
            agent.submission.compaction_operation = null;
            app.shell.render_requests.request(.footer);
        }

        fn settle_pending_compaction(agent: *AppAgent, feedback: compaction_activity.Feedback) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "settleCompactionActivity")) return;
            const id = agent.submission.compaction_operation orelse return;
            agent.worker.settleCompactionActivity(id, feedback);
        }

        fn clear_context_compaction(app: *App, agent: *AppAgent, reason: []const u8) void {
            if (!agent.submission.compaction_pending) return;
            settle_pending_compaction(agent, .{ .outcome = .cancelled });
            agent.submission.compaction_pending = false;
            agent.submission.compaction_operation = null;
            // A sign-in retry set while the compaction waited is its own, so it goes with it.
            agent.submission.retry_after_auth = false;
            debug_trace.logf("input", "manual compaction intent cleared reason={s}", .{reason});
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@TypeOf(app.auth), "cancelPromptCredentialRefresh")) app.auth.cancelPromptCredentialRefresh();
            }
        }

        pub fn requestPromptRetryAfterAuth(agent: *AppAgent) void {
            agent.submission.retry_after_auth = true;
        }

        /// The person cancelled the sign-in the waiting prompt needs. The prompts held behind it need the same
        /// sign-in, so none takes its place, as on Ctrl+C: each would only ask for it again. They all leave, and
        /// fx says how many (`tests/tla/submit_gate/SubmitGate.tla` NoWaitOnCancelledSignIn).
        pub fn cancelPromptRetryAfterAuth(app: *App, agent: *AppAgent) void {
            cancelPromptRetryAfterAuthImpl(app, agent, false);
        }

        /// Same as `cancelPromptRetryAfterAuth`, restoring `pending.draft` and held prompts into the composer in order
        /// before discarding them (RULES D9).
        pub fn cancelPromptRetryAfterAuthToComposer(app: *App, agent: *AppAgent) void {
            cancelPromptRetryAfterAuthImpl(app, agent, true);
        }

        noinline fn cancelPromptRetryAfterAuthImpl(app: *App, agent: *AppAgent, restore_to_composer: bool) void {
            agent.submission.retry_after_auth = false;
            const pending = if (agent.submission.pending) |*value| value else return;
            if (pending.phase != .awaiting_auth) return;
            if (restore_to_composer) restorePendingDraftsToComposer(app, agent, &pending.draft);
            const dropped = discardSubmissions(app, agent, "auth_retry_cancelled");
            app_session_runtime.Runtime(App).noteDroppedPrompts(app, .{ .unsent = dropped });
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
        }

        noinline fn restorePendingDraftsToComposer(app: *App, agent: *AppAgent, first_draft: *const PendingPromptDraft) void {
            if (comptime !@hasField(App, "input_runtime")) return;
            const Input = @TypeOf(app.input_runtime);
            if (comptime !@hasDecl(Input, "composerHoldsInput") or !@hasDecl(Input, "textReplacementState") or !@hasDecl(Input, "insertionState")) return;
            for (0..agent.submission.held.items.len + 1) |i| {
                const draft: *const PendingPromptDraft = if (i == 0) first_draft else &agent.submission.held.items[i - 1];
                restorePendingDraftToComposer(app, agent, draft) catch |err| debug_trace.logf("input", "event=pending_prompt_restore_failed err={s}", .{@errorName(err)});
            }
        }

        noinline fn restorePendingDraftToComposer(app: *App, agent: *AppAgent, draft: *const PendingPromptDraft) !void {
            if (draft.prompt.len == 0 and draft.images.len == 0) return;
            const worker_rt = app_worker_runtime.Runtime(App);
            if (worker_rt.offScreen(app, agent)) {
                if (!draft.prompt_only) _ = try worker_rt.placeGivenBackPrompt(app, agent, draft.prompt, .after_draft);
                return;
            }
            const has_images = comptime agents.hasAgentField(App, "pending_images");
            if (!has_images and draft.images.len > 0) return;
            const input = &app.input_runtime;
            if (draft.prompt_only) {
                if (worker_rt.giveBackBorrowedComposer(app, "prompt_given_back")) app.shell.render_requests.request(.footer);
                if (comptime @hasField(@TypeOf(input.*), "model_picker_draft")) if (input.model_picker_draft != null) return;
                if (app_session_runtime.Runtime(App).keyEntryHoldsComposer(app)) return;
                if (comptime agents.hasAgentField(App, "session_persistence")) {
                    try app_session_runtime.Runtime(App).returnToBrowsedDraft(app, agent, comptime has_images and agents.hasAgentField(App, "next_image_id"));
                }
            }
            var first_image_id = firstRemappedImageId(app, agent);
            if (draft.images.len > 0) {
                if (comptime has_images) first_image_id = @max(first_image_id, try firstAvailableImageId(agent.pending_images.items));
                first_image_id = @max(first_image_id, try firstAvailableImageId(draft.images));
            }
            var prepared = try preparePendingDraftRecall(app.alloc, draft, first_image_id);
            defer prepared.deinit(app.alloc);

            const expanded_len = prepared.text.items.len;
            var next_paste_id: ?usize = null;
            if (draft.prompt_only) {
                const first_paste_id = try input.entities.nextPasteIdAfter(input.entities.pasted_blocks.items);
                next_paste_id = try collapsePreparedText(app.alloc, &prepared, first_paste_id);
            }
            const max_bytes = if (comptime @hasDecl(App, "input_limits")) App.input_limits.composer_bytes else std.math.maxInt(usize);
            const needed = @max(expanded_len, prepared.text.items.len);
            if (draft.prompt_only) {
                const sep_len: usize = if (input.composerHoldsInput()) 2 else 0; // own_draft.separator.len
                const added = std.math.add(usize, sep_len, needed) catch return;
                if (!input.insertionState().canInsert(added, max_bytes)) return;
            } else if (needed > max_bytes) return;
            const pending_images: ?*std.ArrayList(types.ImageAttachment) = if (comptime has_images) &agent.pending_images else null;
            try ensureRestoredEntityCapacity(app.alloc, &input.entities, pending_images, &prepared);
            if (!try worker_rt.placeGivenBackPrompt(app, agent, prepared.text.items, .after_draft)) return;
            if (comptime @hasField(@TypeOf(input.*), "model_picker_draft")) if (input.model_picker_draft != null) return;
            // Re-check in case `placeGivenBackPrompt` swapped in a set-aside draft list.
            try ensureRestoredEntityCapacity(app.alloc, &input.entities, pending_images, &prepared);

            const base = input.edit_state.input.items.len - prepared.text.items.len;
            const had_skills = registerRestoredEntitiesAssumeCapacity(&input.entities, &prepared, base);
            if (next_paste_id) |id| {
                input.entities.next_paste_id = id;
                if (comptime @hasDecl(@TypeOf(input.*), "historyBoundary")) if (base > 0) input.historyBoundary(app.alloc);
            }
            const image_count = prepared.images.items.len;
            if (pending_images) |images| if (image_count > 0) {
                images.appendSliceAssumeCapacity(prepared.images.items);
                prepared.images.clearRetainingCapacity();
                commitRemappedImageIds(app, agent, first_image_id + image_count);
            };
            if (comptime @hasDecl(App, "syncSkillListToDraft")) if (had_skills) app.syncSkillListToDraft();
        }

        fn takePromptRetryAfterAuth(agent: *AppAgent) bool {
            const pending = agent.submission.retry_after_auth;
            agent.submission.retry_after_auth = false;
            return pending;
        }

        fn resumePendingPromptAfterAuth(app: *App, agent: *AppAgent, trigger: []const u8) bool {
            const pending = if (agent.submission.pending) |*value| value else return false;
            if (pending.phase != .awaiting_auth) return false;
            pending.phase = .adopted;
            pending.wait = null;
            // The sign-in is done, so the prompt's clock goes on from where it stopped.
            pending.syncClock(wallNowMs(app));
            agent.submission.retry_after_auth = false;
            app.shell.render_requests.request(.footer);
            debug_trace.eventf(
                "input",
                "pending_prompt_auth_resumed",
                .{ .turn_id = pending.draft.turn_id },
                "trigger={s}",
                .{trigger},
            );
            sign_in_trace.record(.prompt, false, "outcome=resumed screen={s} turn_id={d} trigger={s}", .{
                sign_in_trace.screenName(agent),
                pending.draft.turn_id,
                trigger,
            });
            return true;
        }

        pub fn resumePromptAfterAuth(app: *App, agent: *AppAgent, max_prompt_history: usize) !void {
            if (!takePromptRetryAfterAuth(agent)) return;
            if (resumePendingPromptAfterAuth(app, agent, "auth_completion")) return;
            try submit(app, max_prompt_history);
        }
        const completion_rt = input_completion_runtime.CompletionRuntime(App);

        const PromptAdmission = enum {
            rejected,
            /// Refused: `submission_state.held_prompt_cap` prompts already wait behind the pending one. The
            /// caller says why, in its own words for where the prompt goes.
            held_list_full,
            pending,
            /// Waits behind the pending prompt until the worker has that one.
            held,
            enqueued,

            fn refused(admission: PromptAdmission) bool {
                return admission == .rejected or admission == .held_list_full;
            }
        };

        const PendingInstall = enum {
            unavailable,
            installed,
            /// Another prompt waits to start and the worker does not have it yet, so the new prompt waits behind
            /// it in `State.held` instead of going ahead of it.
            held,
            /// `submission_state.held_prompt_cap` prompts already wait behind it, so the new one stays in the
            /// composer.
            held_list_full,
        };

        const PendingSnapshotCleanup = enum {
            discard,
            preserve,
        };

        const ComposerHistoryProjection = struct {
            input: []const u8,
            pasted_blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty,
            image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty,
            skill_tokens: std.ArrayList(registered_entities.SkillTokenSpan) = .empty,

            fn deinit(self: *ComposerHistoryProjection, alloc: std.mem.Allocator) void {
                self.pasted_blocks.deinit(alloc);
                self.image_tokens.deinit(alloc);
                self.skill_tokens.deinit(alloc);
                self.* = undefined;
            }
        };

        fn composerHistoryEnabled(app: *const App) bool {
            if (comptime @hasField(App, "prompt_history")) {
                return app.prompt_history.enabled;
            }
            return true;
        }

        pub fn noteCommittedFrame(app: *App, agent: *AppAgent) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            const pending = if (agent.submission.pending) |*value| value else return;
            if (!pending.markFrameCommitted()) return;
            debug_trace.eventf(
                "input",
                "pending_prompt_frame_committed",
                .{ .turn_id = pending.draft.turn_id },
                "",
                .{},
            );
            adoptPendingSubmission(app, agent) catch |err| {
                debug_trace.eventf(
                    "input",
                    "pending_prompt_adoption_retry",
                    .{ .turn_id = pending.draft.turn_id },
                    "err={s}",
                    .{@errorName(err)},
                );
            };
        }

        /// Sends the `fx "<prompt>"` prompt once the first frame is on screen,
        /// through the same path as typing it and pressing Enter. The prompt
        /// belongs to the first instance, so it waits while another is shown,
        /// and while a menu holds the composer as its search box (D112).
        pub fn collectLaunchPromptFacts(app: *App, max_prompt_history: usize) !void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            const agent = agents.screenAgentOf(app);
            const prompt = agent.submission.launch_prompt orelse return;
            if (app.shell.render_requests.hasReason(.first_frame)) return;
            // Typed input waits out a live session switch; so does this.
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (agent.session_persistence.pending_live_session_policy != null) return;
            }
            // Menus that hold the composer include the picker the launch
            // opened, and the agent list Ctrl+X opens in its place.
            const menu_holds_composer = composer_menu.Menus(App).active(app, agent) != null;
            const step = submission_state.launchPromptStep(agent.submission.launch_prompt_waits, menu_holds_composer);
            if (step == .wait) return;
            agent.submission.launch_prompt = null;
            agent.submission.launch_prompt_waits = false;
            defer app.alloc.free(prompt);
            if (step == .to_composer) return placeLaunchPromptInComposer(app, prompt);
            if (app.input_runtime.edit_state.input.items.len != 0) return noteComposerHeldText(app, prompt);
            debug_trace.logf("input", "event=launch_prompt_submit prompt_bytes={d}", .{prompt.len});
            try app.input_runtime.edit_state.setText(app.alloc, prompt);
            try submit(app, max_prompt_history);
        }

        /// The picker the launch opened closed without opening a session
        /// (D112): the prompt waits in the composer, unsent. A composer that
        /// holds the person's own text keeps it, and a notice says the
        /// prompt was not sent (RULES D9).
        fn placeLaunchPromptInComposer(app: *App, prompt: []const u8) !void {
            if (app.input_runtime.edit_state.input.items.len != 0) return noteComposerHeldText(app, prompt);
            debug_trace.logf("input", "event=launch_prompt_to_composer prompt_bytes={d}", .{prompt.len});
            try app.input_runtime.edit_state.setText(app.alloc, prompt);
            if (comptime @hasDecl(App, "syncSkillListToDraft")) app.syncSkillListToDraft();
            app.shell.render_requests.request(.footer);
        }

        /// The composer holds the person's own text, such as keys typed
        /// before fx started, so the launch prompt is neither sent nor put
        /// over it, and a notice says so (RULES D9).
        fn noteComposerHeldText(app: *App, prompt: []const u8) !void {
            debug_trace.logf("input", "event=launch_prompt_dropped reason=composer_not_empty prompt_bytes={d}", .{prompt.len});
            return app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = "the first prompt of the launch was not sent: the composer held text",
            }, true);
        }

        /// The first instance closes while its launch prompt still waits,
        /// because a menu held its composer or another instance was shown:
        /// the prompt is freed, and the instance that takes over says it was
        /// not sent (RULES D9).
        pub fn dropLaunchPromptOnFirstClose(app: *App) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            if (app.main_agent.submission.launch_prompt == null) return;
            discardLaunchPrompt(app, "first_instance_closed");
            if (comptime !@hasDecl(App, "writeDomainNotice")) return;
            app.writeDomainNotice(.{
                .topic = "session",
                .tone = .warning,
                .body = "the first prompt of the launch was not sent: its instance was closed",
            }, true) catch |err| {
                debug_trace.logf("input", "event=launch_prompt_notice_dropped reason=first_instance_closed err={s}", .{@errorName(err)});
            };
        }

        /// Frees a launch prompt that was never sent, such as when fx exits
        /// before its first frame.
        pub fn discardLaunchPrompt(app: *App, reason: []const u8) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            const agent = &app.main_agent;
            const prompt = agent.submission.launch_prompt orelse return;
            agent.submission.launch_prompt = null;
            agent.submission.launch_prompt_waits = false;
            debug_trace.logf(
                "input",
                "event=launch_prompt_dropped reason={s} prompt_bytes={d}",
                .{ reason, prompt.len },
            );
            app.alloc.free(prompt);
        }

        pub fn collectPendingSubmissionFacts(app: *App, agent: *AppAgent) void {
            collectWaitingPrompt(app, agent, .on_screen);
        }

        /// Whether fx refuses the pane's size and so commits no frame (`resize_runtime.handleInvalidResize`).
        fn sizeRefused(app: *const App) bool {
            if (comptime !@hasField(App, "shell")) return false;
            if (comptime !@hasField(@TypeOf(app.shell), "terminal_dimensions_invalid")) return false;
            return app.shell.terminal_dimensions_invalid;
        }

        /// Moves the waiting prompt of an agent that another one hides on as far as it can go without its screen:
        /// from its adoption on, once it passed its credential check, through Token Pass, the skill refresh, the
        /// hook check, and the worker's queue with the prompts held behind it. The rest waits until it shows again.
        pub fn collectHiddenPendingSubmissionFacts(app: *App, agent: *AppAgent) void {
            collectWaitingPrompt(app, agent, .off_screen);
        }

        /// Clears the passed credential check of `agent`'s waiting prompt when its agent leaves the screen and the
        /// check holds only on screen, as a configured connection's does, so the prompt checks its credential
        /// again when it shows. It holds by the switch, not by a later hidden tick, which a pending scrollback
        /// handoff can hold back (RULES S3).
        pub fn noteLeftScreen(app: *App, agent: *AppAgent) void {
            clearStaleCredentialCheck(app, agent, .off_screen);
        }

        fn collectWaitingPrompt(app: *App, agent: *AppAgent, view: PromptView) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            // First, before any wait returns, so no passed check outlives the credential it was for.
            clearStaleCredentialCheck(app, agent, view);
            // A compaction checks the credential before it starts, which runs only on screen.
            if (view == .on_screen) collect_context_compaction(app, agent);
            var pending = if (agent.submission.pending) |*value| value else return;
            // Every phase change below syncs too; this catches one made elsewhere, such as a cancelled sign-in.
            pending.syncClock(wallNowMs(app));
            if (view == .on_screen and pending.phase == .awaiting_frame and sizeRefused(app)) {
                // fx refuses an unreadable or oversized pane and commits no frame, so no frame can show
                // the prompt's preview. Adoption writes the prompt's own card, and the first frame after a
                // readable size returns shows it with the reply, as for a band too short for the preview.
                _ = pending.markFrameCommitted();
                debug_trace.eventf(
                    "input",
                    "pending_prompt_frame_skipped",
                    .{ .turn_id = pending.draft.turn_id },
                    "reason=size_refused",
                    .{},
                );
            }
            if (pending.phase == .awaiting_adoption) {
                // The card goes where the person reads it.
                if (view == .off_screen) return;
                adoptPendingSubmission(app, agent) catch |err| {
                    debug_trace.eventf(
                        "input",
                        "pending_prompt_adoption_retry",
                        .{ .turn_id = pending.draft.turn_id },
                        "err={s}",
                        .{@errorName(err)},
                    );
                    return;
                };
                pending = &agent.submission.pending.?;
            }
            // A prompt that parked for a setting change's hook check continues once the check has finished. The gate
            // clears its pending change only in `take`, and the finish applies the result before this runs (RULES H3).
            if (pending.phase == .awaiting_hook_check) {
                if (holdsForHookCheck(app)) return;
                pending.phase = .adopted;
                pending.wait = null;
                debug_trace.eventf(
                    "input",
                    "pending_prompt_hook_check_released",
                    .{ .turn_id = pending.draft.turn_id },
                    "",
                    .{},
                );
                app.shell.render_requests.request(.footer);
            }
            if (pending.phase != .adopted) return;

            if (!pending.credential_admitted) {
                // The check chooses the app's credential for this agent's provider and can ask the person to sign
                // in, so it runs only on screen.
                if (view == .off_screen) return;
                if (comptime @hasDecl(App, "collectPendingPromptCredential")) {
                    const readiness = App.collectPendingPromptCredential(app, agent) catch |err| {
                        finishPendingSubmissionFailure(app, agent, err);
                        return;
                    };
                    switch (readiness) {
                        .pending => |name| {
                            noteWait(&agent.submission.pending.?, name);
                            return;
                        },
                        .current => {},
                        .rejected => {
                            pending = &agent.submission.pending.?;
                            pending.phase = .awaiting_auth;
                            pending.syncClock(wallNowMs(app));
                            requestPromptRetryAfterAuth(agent);
                            debug_trace.eventf(
                                "input",
                                "pending_prompt_awaiting_auth",
                                .{ .turn_id = pending.draft.turn_id },
                                "",
                                .{},
                            );
                            sign_in_trace.recordPromptWaitsForSignIn(agent, pending.draft.turn_id);
                            return;
                        },
                    }
                } else if (comptime @hasDecl(App, "ensurePromptCredential")) {
                    const admitted = preflightPrompt(app, agent) catch |err| {
                        finishPendingSubmissionFailure(app, agent, err);
                        return;
                    };
                    pending = &agent.submission.pending.?;
                    if (!admitted) {
                        pending.phase = .awaiting_auth;
                        pending.syncClock(wallNowMs(app));
                        requestPromptRetryAfterAuth(agent);
                        debug_trace.eventf(
                            "input",
                            "pending_prompt_awaiting_auth",
                            .{ .turn_id = pending.draft.turn_id },
                            "",
                            .{},
                        );
                        sign_in_trace.recordPromptWaitsForSignIn(agent, pending.draft.turn_id);
                        return;
                    }
                }
                agent.submission.pending.?.credential_admitted = true;
                pending = &agent.submission.pending.?;
            }

            if (comptime @hasDecl(App, "collectPendingTokenPass")) {
                if (App.collectPendingTokenPass(app, agent) == .pending) {
                    noteWait(pending, .checking_token_pass);
                    return;
                }
            }

            if (comptime @hasDecl(App, "collectPendingSkillRefresh")) {
                const readiness = App.collectPendingSkillRefresh(app, pending) catch |err| {
                    finishPendingSubmissionFailure(app, agent, err);
                    return;
                };
                if (readiness == .pending and skillRefreshStillHolds(app, pending)) {
                    noteWait(pending, .loading_skills);
                    return;
                }
            }

            // A setting change waits for its hooks (RULES H3). The prompt waits with it, and nothing starts. The turn-start hold
            // stays with the prompt, so no turn begins before the check is applied.
            if (holdsForHookCheck(app)) {
                pending.phase = .awaiting_hook_check;
                debug_trace.eventf(
                    "input",
                    "pending_prompt_awaiting_hook_check",
                    .{ .turn_id = pending.draft.turn_id },
                    "",
                    .{},
                );
                app.shell.render_requests.request(.footer);
                return;
            }
            // Last, right before the turn starts: a changed MCP config loads off this thread, and the prompt waits for
            // it, so its turn has the servers the config names. Past the limit it goes with the servers fx has.
            if (comptime @hasDecl(App, "collectPendingMcpReload")) {
                if (App.collectPendingMcpReload(app) == .pending and mcpReloadStillHolds(app, pending)) {
                    noteWait(pending, .loading_mcp_config);
                    return;
                }
            }
            if (comptime !@hasDecl(App, "finalizePendingSubmission")) {
                finishPendingSubmissionFailure(app, agent, error.PendingFinalizationUnsupported);
                return;
            }
            App.finalizePendingSubmission(app, agent, &pending.draft) catch |err| {
                finishPendingSubmissionFailure(app, agent, err);
                return;
            };
            // Only a prompt the worker took is in the history, as for the held prompts (`admitHeldPrompts`).
            if (pending.draft.prompt.len > 0 and pending.draft.images.len == 0) {
                recordAcceptedInput(app, pending.draft.prompt);
            }
            if (!pending.markQueued()) {
                debug_trace.eventf(
                    "input",
                    "pending_prompt_queue_phase_invalid",
                    .{ .turn_id = pending.draft.turn_id },
                    "phase={s}",
                    .{@tagName(pending.phase)},
                );
                return;
            }
            // The worker has the prompt now, and it waits for the worker to start its turn.
            noteWait(pending, .starting_turn);
            // Before the release, so no turn can start, and none can be steered, until every held prompt is
            // queued behind this one (`tests/tla/submit_gate/SubmitGate.tla` InOrder).
            admitHeldPrompts(app, agent);
            agent.worker.releaseTurnStartHold();
            debug_trace.eventf(
                "input",
                "pending_prompt_queued",
                .{ .turn_id = pending.draft.turn_id },
                "",
                .{},
            );
        }

        /// Clears the waiting prompt's passed credential check when it no longer holds in `view`, so the check
        /// runs again on screen before the prompt is queued. The worker gets the app's credential when the prompt
        /// is queued (RULES S3).
        fn clearStaleCredentialCheck(app: *App, agent: *AppAgent, view: PromptView) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            const pending = if (agent.submission.pending) |*value| value else return;
            if (!pending.credential_admitted or credentialCheckHolds(app, agent, view)) return;
            pending.credential_admitted = false;
            debug_trace.eventf(
                "input",
                "pending_prompt_credential_check_cleared",
                .{ .turn_id = pending.draft.turn_id },
                "view={s}",
                .{@tagName(view)},
            );
        }

        /// Whether the waiting prompt's passed credential check still holds for the credential the worker will
        /// get with it (RULES S3). An App with no credentials of its own always holds it.
        fn credentialCheckHolds(app: *App, agent: *AppAgent, view: PromptView) bool {
            if (comptime !@hasDecl(App, "waitingPromptCredentialHolds")) return true;
            return App.waitingPromptCredentialHolds(app, agent, view);
        }

        /// Sends the prompts held behind the pending prompt to the worker, in the order the person sent them. The
        /// caller has just queued the pending prompt, so each one lands behind it.
        fn admitHeldPrompts(app: *App, agent: *AppAgent) void {
            const held = &agent.submission.held;
            defer held.clearAndFree(app.alloc);
            for (held.items, 0..) |*draft, index| {
                admitHeldPrompt(app, agent, draft) catch |err| {
                    const not_sent = held.items[index..];
                    discardHeldDrafts(app, agent, not_sent, "admission_failed");
                    writeHeldPromptsNotSentNotice(app, not_sent.len, err);
                    return;
                };
                if (draft.prompt.len > 0 and draft.images.len == 0) recordAcceptedInput(app, draft.prompt);
                // The worker's copy names the same image snapshot files, which are its own now.
                draft.deinit(app.alloc);
            }
        }

        fn admitHeldPrompt(app: *App, agent: *AppAgent, draft: *const PendingPromptDraft) !void {
            if (comptime !@hasDecl(App, "admitHeldPrompt")) return error.HeldAdmissionUnsupported;
            try App.admitHeldPrompt(app, agent, draft);
        }

        /// Frees held prompts the worker never got and withdraws their records. Their image snapshot files go
        /// too, unless Up history names them. Traces each prompt's kind and size, never its text (RULES D9); the
        /// caller tells the person.
        fn discardHeldDrafts(app: *App, agent: *AppAgent, drafts: []PendingPromptDraft, reason: []const u8) void {
            for (drafts) |*draft| {
                withdrawDraftRecord(agent, draft);
                debug_trace.eventf(
                    "input",
                    "held_prompt_dropped",
                    .{ .turn_id = draft.turn_id },
                    "kind=prompt prompt_bytes={d} images={d} reason={s}",
                    .{ draft.prompt.len, draft.images.len, reason },
                );
                if (!historyClaimsSnapshots(app, draft.images)) {
                    image_attachments.discardImageSnapshots(app.alloc, draft.images);
                }
                draft.deinit(app.alloc);
            }
        }

        fn writeHeldPromptsNotSentNotice(app: *App, count: usize, err: anyerror) void {
            var body_buf: [160]u8 = undefined;
            const printed = if (count == 1)
                std.mem.print(&body_buf, "1 queued prompt was not sent ({s}).", .{@errorName(err)})
            else
                std.mem.print(&body_buf, "{d} queued prompts were not sent ({s}).", .{ count, @errorName(err) });
            const body = printed catch "Queued prompts were not sent.";
            app.writeDomainNotice(.{ .topic = "prompt", .tone = .@"error", .body = body }, true) catch |notice_err| {
                debug_trace.logf("input", "held prompt failure notice output failed err={s}", .{@errorName(notice_err)});
            };
        }

        pub fn acceptPresentedPrompt(app: *App, agent: *AppAgent, turn_id: u64) !void {
            if (comptime !agents.hasAgentField(App, "submission")) {
                return error.PendingSubmissionUnsupported;
            }
            const pending = agent.submission.pending orelse return error.MissingPendingSubmission;
            if (pending.phase != .queued) return error.InvalidPendingPhase;
            if (pending.draft.turn_id != turn_id) return error.PendingTurnIdMismatch;
            clearPendingSubmissionWithSnapshots(
                app,
                agent,
                "worker_begin_presented",
                .preserve,
            );
        }

        pub fn cancelPendingSubmission(app: *App, agent: *AppAgent) bool {
            if (comptime !agents.hasAgentField(App, "submission")) return false;
            if (agent.submission.compaction_pending) {
                clear_context_compaction(app, agent, "cancelled");
                app.shell.render_requests.request(.footer);
                return true;
            }
            const pending = agent.submission.pending orelse return false;
            if (pending.phase == .queued) {
                if (comptime !@hasDecl(@TypeOf(agent.worker), "removeQueuedPrompt")) {
                    return false;
                }
                const carried_stale_note = if (comptime @hasDecl(@TypeOf(agent.worker), "queuedPromptCarriesStaleShellHandles"))
                    agent.worker.queuedPromptCarriesStaleShellHandles(pending.draft.turn_id)
                else
                    false;
                if (!agent.worker.removeQueuedPrompt(
                    std.heap.c_allocator,
                    pending.draft.turn_id,
                    pending.draft.images,
                )) {
                    const Worker = @TypeOf(agent.worker);
                    if (comptime @hasDecl(Worker, "cancelRunningTurn") or
                        (@hasDecl(Worker, "activeTurnId") and @hasDecl(Worker, "requestCancel")))
                    {
                        // The person withdrew the prompt the running turn
                        // took: that turn, and no later one, is cancelled,
                        // and its log keeps the cancel (D108).
                        const cancelled = if (comptime @hasDecl(Worker, "cancelRunningTurn"))
                            agent.worker.cancelRunningTurn(pending.draft.turn_id, .kept_in_log, .turn)
                        else if (agent.worker.activeTurnId() == pending.draft.turn_id) blk: {
                            agent.worker.requestCancel();
                            break :blk true;
                        } else false;
                        if (cancelled) {
                            debug_trace.eventf(
                                "input",
                                "pending_prompt_active_cancel_requested",
                                .{ .turn_id = pending.draft.turn_id },
                                "",
                                .{},
                            );
                            app.shell.render_requests.request(.footer);
                            return true;
                        }
                    }
                    debug_trace.eventf(
                        "input",
                        "pending_prompt_cancel_missed",
                        .{ .turn_id = pending.draft.turn_id },
                        "phase={s}",
                        .{@tagName(pending.phase)},
                    );
                    return false;
                }
                // The removed prompt never ran, so the next one tells the
                // model its earlier shell handles are gone.
                if (carried_stale_note) {
                    if (comptime agents.hasAgentField(App, "session") and @hasDecl(@TypeOf(agent.session), "returnStaleShellHandles")) {
                        agent.session.returnStaleShellHandles(pending.draft.turn_id);
                    }
                }
            }
            clearPendingSubmission(app, agent, "ctrl_c_pending_submission");
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// The pending prompt leaves, as on Ctrl+C or a failure, and the first prompt held behind it takes its
        /// place.
        pub fn clearPendingSubmission(app: *App, agent: *AppAgent, reason: []const u8) void {
            if (comptime agents.hasAgentField(App, "submission")) clear_context_compaction(app, agent, reason);
            const snapshot_cleanup: PendingSnapshotCleanup = if (transferPendingImageSnapshotsToComposerHistory(app, agent))
                .preserve
            else
                .discard;
            clearPendingSubmissionWithSnapshots(app, agent, reason, snapshot_cleanup);
        }

        /// Frees the pending prompt and the prompts held behind it, as at shutdown, and withdraws the records of
        /// the ones the worker never had, so no resume gives them back. Returns how many it dropped that the
        /// worker never had, so the caller says they were not sent (RULES D9); a queued prompt is the worker's.
        pub fn discardSubmissions(app: *App, agent: *AppAgent, reason: []const u8) usize {
            var dropped: usize = 0;
            if (comptime agents.hasAgentField(App, "submission")) {
                if (agent.submission.pending) |pending| {
                    if (pending.phase != .queued) dropped += 1;
                }
                dropped += agent.submission.held.items.len;
                discardHeldDrafts(app, agent, agent.submission.held.items, reason);
                agent.submission.held.clearAndFree(app.alloc);
            }
            clearPendingSubmission(app, agent, reason);
            return dropped;
        }

        /// Returns how many prompts it dropped that the worker never had: the
        /// pending prompt and the ones held behind it. Their records are
        /// withdrawn, so the caller says they were not sent (RULES D9).
        pub fn clearPendingSubmissionForSessionTransition(app: *App, agent: *AppAgent) usize {
            if (comptime agents.hasAgentField(App, "submission")) {
                clear_context_compaction(app, agent, "session_transition");
                // The session goes, and the composer draft a sign-in retry would send goes with it, whatever waits.
                agent.submission.retry_after_auth = false;
            }
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@TypeOf(app.auth), "cancelProviderPreparation")) _ = app.auth.cancelProviderPreparation();
            }
            if (comptime !agents.hasAgentField(App, "submission")) {
                agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
                return 0;
            }
            const pending = agent.submission.pending orelse {
                agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
                return 0;
            };
            const history_owns_snapshots =
                transferPendingImageSnapshotsToComposerHistory(app, agent);
            if (pending.phase == .queued) {
                const retained_images = if (history_owns_snapshots)
                    pending.draft.images
                else
                    &.{};
                if (comptime @hasDecl(
                    @TypeOf(agent.worker),
                    "clearQueuedPromptsForSessionTransition",
                )) {
                    agent.worker.clearQueuedPromptsForSessionTransition(
                        std.heap.c_allocator,
                        pending.draft.turn_id,
                        retained_images,
                    );
                } else {
                    agent.worker.clearQueuedPrompts(
                        std.heap.c_allocator,
                        retained_images,
                    );
                }
                clearPendingSubmissionWithSnapshots(
                    app,
                    agent,
                    "session_transition",
                    .preserve,
                );
                return 0;
            }

            const held_count = agent.submission.held.items.len;
            discardHeldDrafts(app, agent, agent.submission.held.items, "session_transition");
            agent.submission.held.clearAndFree(app.alloc);
            agent.worker.clearQueuedPrompts(std.heap.c_allocator, &.{});
            clearPendingSubmissionWithSnapshots(
                app,
                agent,
                "session_transition",
                if (history_owns_snapshots) .preserve else .discard,
            );
            return 1 + held_count;
        }

        /// Clears the pending prompt. Its turn-start hold goes to the first held prompt, which becomes the pending
        /// one, or else is released.
        fn clearPendingSubmissionWithSnapshots(
            app: *App,
            agent: *AppAgent,
            reason: []const u8,
            snapshot_cleanup: PendingSnapshotCleanup,
        ) void {
            if (comptime !agents.hasAgentField(App, "submission")) return;
            var pending = agent.submission.pending orelse return;
            agent.submission.pending = null;
            // A sign-in retry set while this prompt waited is its own, so it goes with it: a held prompt promoted
            // below starts over and asks for its own at its credential check. Once a prompt is queued, a retry is
            // the composer's (`preflightQueuedPrompt`), and a waiting compaction keeps its own.
            if (pending.phase != .queued and !agent.submission.compaction_pending) {
                agent.submission.retry_after_auth = false;
            }
            if (snapshot_cleanup == .discard) {
                image_attachments.discardImageSnapshots(app.alloc, pending.draft.images);
            }
            debug_trace.eventf(
                "input",
                "pending_prompt_cleared",
                .{ .turn_id = pending.draft.turn_id },
                "reason={s} phase={s}",
                .{ reason, @tagName(pending.phase) },
            );
            const owned_hold = pending.ownsTurnStartHold();
            // A queued prompt and its record are the worker's, which withdraws the record if the prompt leaves.
            if (pending.phase != .queued) withdrawDraftRecord(agent, &pending.draft);
            pending.deinit(app.alloc);
            if (!owned_hold) return;
            if (!promoteHeldPrompt(app, agent)) agent.worker.releaseTurnStartHold();
        }

        /// Makes the first held prompt the pending one. It keeps the turn-start hold the cleared prompt had, so no
        /// turn starts between them. Returns false when no prompt is held.
        fn promoteHeldPrompt(app: *App, agent: *AppAgent) bool {
            const held = &agent.submission.held;
            if (held.items.len == 0) return false;
            const draft = held.orderedRemove(0);
            agent.submission.pending = PendingSubmission.init(draft);
            // The held prompt's own clock starts now: it waited behind another prompt, not on its own setup.
            agent.submission.pending.?.startClock(wallNowMs(app));
            noteWait(&agent.submission.pending.?, .starting_turn);
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf("input", "held_prompt_promoted", .{ .turn_id = draft.turn_id }, "held={d}", .{held.items.len});
            return true;
        }

        /// The draft's prompt left the composer, so the session log keeps it from now on (RULES H1), through the
        /// worker's own writer, until the worker takes it with this id or it leaves before that
        /// (`tests/tla/submit_gate/SubmitRecord.tla` KeptAcrossCrash, OneRecord).
        fn recordDraftAccepted(agent: *AppAgent, draft: *PendingPromptDraft) void {
            if (comptime !agents.hasAgentField(App, "worker")) return;
            if (comptime !@hasDecl(@TypeOf(agent.worker), "acceptUserInput")) return;
            draft.input_id = agent.worker.acceptUserInput(draft.turn_id, draft.prompt, draft.images);
        }

        /// The draft leaves before the worker took it, so its record leaves the session log too, and no resume
        /// gives it back (`tests/tla/submit_gate/SubmitRecord.tla` LeftNeverRestored).
        fn withdrawDraftRecord(agent: *AppAgent, draft: *PendingPromptDraft) void {
            const input_id = draft.input_id orelse return;
            draft.input_id = null;
            if (comptime !agents.hasAgentField(App, "worker")) return;
            if (comptime !@hasDecl(@TypeOf(agent.worker), "withdrawAcceptedInput")) return;
            agent.worker.withdrawAcceptedInput(input_id);
        }

        /// Notes the setup step the waiting prompt waits for now. The same
        /// wait keeps its start (`wait.begin`). The activity row names no
        /// step: it says Working on the prompt's clock from Enter.
        fn noteWait(pending: *PendingSubmission, name: wait.Name) void {
            pending.wait = wait.begin(pending.wait, name, io_mod.milliTimestamp());
        }

        /// The wall clock the activity row reads. A test app that declares
        /// `wallNowMs` steps it to an exact time.
        fn wallNowMs(app: *App) i64 {
            if (comptime @hasDecl(App, "wallNowMs")) return app.wallNowMs();
            return io_mod.milliTimestamp();
        }

        /// Whether a prompt whose skill refresh has not finished keeps
        /// waiting for it. Past the limit, the prompt goes with the catalog
        /// fx already has, and the refresh goes on in the background.
        fn skillRefreshStillHolds(app: *App, pending: *PendingSubmission) bool {
            const now_ms = awakeNowMs(app);
            const started_ms = pending.skill_refresh_wait_started_ms orelse {
                pending.skill_refresh_wait_started_ms = now_ms;
                return true;
            };
            if (submission_state.waitsForSkillRefresh(started_ms, now_ms)) return true;
            debug_trace.eventf(
                "input",
                "pending_prompt_skill_refresh_skipped",
                .{ .turn_id = pending.draft.turn_id },
                "generation={d} waited_ms={d} limit_ms={d} reason=refresh_not_finished sent_with=current_catalog",
                .{ pending.skill_refresh_generation orelse 0, now_ms - started_ms, submission_state.skill_refresh_wait_ms },
            );
            return false;
        }

        /// Whether a prompt keeps waiting for the MCP reload that still runs.
        /// Past the limit, the prompt goes with the servers fx has: the reload
        /// changes them after its turn. A reload that is
        /// changing the host right then holds the prompt until it is done, so
        /// no turn starts on servers that change under it.
        fn mcpReloadStillHolds(app: *App, pending: *PendingSubmission) bool {
            const now_ms = awakeNowMs(app);
            // One clock for both waits: a prompt that waited for its skill refresh counts this wait from then, so the
            // two together hold it no longer than the limit.
            if (pending.mcp_reload_wait_started_ms == null) {
                pending.mcp_reload_wait_started_ms = pending.skill_refresh_wait_started_ms orelse now_ms;
            }
            const started_ms = pending.mcp_reload_wait_started_ms.?;
            if (submission_state.waitsForMcpReload(started_ms, now_ms)) return true;
            if (!App.holdMcpReloadPastTurn(app)) return true;
            // A routine fallback: the trace keeps the record, and the transcript says nothing.
            debug_trace.eventf(
                "input",
                "pending_prompt_mcp_reload_skipped",
                .{ .turn_id = pending.draft.turn_id },
                "waited_ms={d} limit_ms={d} reason=reload_not_finished sent_with=current_servers",
                .{ now_ms - started_ms, submission_state.mcp_reload_wait_ms },
            );
            return false;
        }

        /// The awake clock the skill refresh limit reads. A test app that
        /// declares `awakeNowMs` steps it to the limit exactly.
        fn awakeNowMs(app: *App) i64 {
            if (comptime @hasDecl(App, "awakeNowMs")) return app.awakeNowMs();
            return io_mod.awakeMilliTimestamp();
        }

        fn adoptPendingSubmission(app: *App, agent: *AppAgent) !void {
            const pending = &agent.submission.pending.?;
            if (pending.phase != .awaiting_adoption) return error.InvalidPendingPhase;
            if (comptime !@hasDecl(App, "adoptPendingUserPrompt")) {
                return error.PendingAdoptionUnsupported;
            }
            try App.adoptPendingUserPrompt(app, agent, &pending.draft);
            try pending.markAdopted();
            debug_trace.eventf(
                "input",
                "pending_prompt_adopted",
                .{ .turn_id = pending.draft.turn_id },
                "",
                .{},
            );
        }

        fn finishPendingSubmissionFailure(app: *App, agent: *AppAgent, err: anyerror) void {
            const turn_id = agent.submission.pending.?.draft.turn_id;
            const body = app.alloc.print(
                "failed to submit prompt after presentation ({s})",
                .{@errorName(err)},
            ) catch |notice_err| {
                debug_trace.logf(
                    "input",
                    "pending prompt failure notice allocation failed err={s}",
                    .{@errorName(notice_err)},
                );
                clearPendingSubmission(app, agent, "finalization_failure");
                return;
            };
            defer app.alloc.free(body);
            app.writeDomainNotice(.{
                .topic = "prompt",
                .tone = .@"error",
                .body = body,
            }, true) catch |notice_err| {
                debug_trace.logf(
                    "input",
                    "pending prompt failure notice output failed err={s}",
                    .{@errorName(notice_err)},
                );
            };
            debug_trace.eventf(
                "input",
                "pending_prompt_finalization_failed",
                .{ .turn_id = turn_id },
                "err={s}",
                .{@errorName(err)},
            );
            clearPendingSubmission(app, agent, "finalization_failure");
        }

        fn transferPendingImageSnapshotsToComposerHistory(app: *App, agent: *AppAgent) bool {
            const pending = agent.submission.pending orelse return false;
            return historyClaimsSnapshots(app, pending.draft.images);
        }

        /// Whether the Up history entry of a prompt that never reached the worker takes over its image snapshot
        /// files, so recalling it still finds them.
        fn historyClaimsSnapshots(app: *App, images: []const types.ImageAttachment) bool {
            if (comptime !@hasField(App, "input_runtime")) return false;
            if (comptime !@hasField(@TypeOf(app.input_runtime), "composer_history")) {
                return false;
            }
            return app.input_runtime.composer_history.claimImageSnapshots(images);
        }

        pub fn submit(app: *App, max_prompt_history: usize) !void {
            // A pending upgrade restart never holds a prompt: it goes out at
            // once, and the restart waits for the next idle moment. Only in
            // the moment after the held turns were let go for the relaunch
            // does the text stay in the composer. `/quit` still quits.
            // A host that never upgrades itself has no restart to wait for.
            const restart_waits = comptime runtime_profile.allows(App, .auto_upgrade) and @hasField(App, "upgrader") and @hasField(@FieldType(App, "upgrader"), "restart");
            const restart: app_upgrade_runtime.PromptRestart = if (comptime restart_waits)
                (if (submitsQuit(app) or composerSendsNothing(app)) .go else app_upgrade_runtime.Runtime(App).restartWhenIdleForPrompt(app))
            else
                .go;
            // The held turns go on only after this submit has queued the
            // prompt or refused it, so the steering's cancel is set before a
            // held turn wakes and sees it (`worker_runtime.holdForRestart`).
            defer if (restart == .go_release_held_turns) {
                if (comptime @hasDecl(App, "cancelTurnYields")) app.cancelTurnYields();
            };
            if (comptime restart_waits) {
                if (restart == .stay) {
                    debug_trace.logf("input", "submit held reason=upgrade_restart_releasing input_bytes={d}", .{app.input_runtime.edit_state.input.items.len});
                    try app_upgrade_runtime.Runtime(App).writeHeldPromptNotice(app);
                    return;
                }
            }
            if (comptime agents.hasAgentField(App, "worker")) {
                if (comptime @hasDecl(@TypeOf(agents.screenAgentOf(app).worker), "compactionActivitySnapshot")) {
                    const observed = agents.screenAgentOf(app).worker.compactionActivitySnapshot();
                    if (observed.operation) |op| {
                        if (agents.screenAgentOf(app).worker.dismissCompactionActivity(op.id, observed.revision)) app.shell.render_requests.request(.footer);
                    }
                }
            }
            const expanded_len = paste_blocks.expandedLen(
                app.input_runtime.edit_state.input.items,
                app.input_runtime.entities.pasted_blocks.items,
            ) orelse std.math.maxInt(usize);
            const max_input_len = if (comptime @hasDecl(App, "input_limits"))
                App.input_limits.composer_bytes
            else if (comptime @hasDecl(App, "input_byte_limit"))
                App.input_byte_limit
            else
                std.math.maxInt(usize);
            if (expanded_len > max_input_len) {
                try input_limit_feedback.report(
                    App,
                    app,
                    .composer,
                    expanded_len,
                );
                return;
            }

            const raw_input = app.input_runtime.edit_state.input.items;
            const expanded = try paste_blocks.expand(app.alloc, raw_input, app.input_runtime.entities.pasted_blocks.items);
            defer if (expanded.owned) app.alloc.free(expanded.text);

            const collapsed_decision = classifyCollapsedPasteSubmit(
                app.slashRegistry(),
                raw_input,
                expanded.owned,
                app.input_runtime.entities.image_tokens.items,
                agents.screenAgentOf(app).pending_images.items,
            );
            if (collapsed_decision == .refuse_known_command) {
                debug_trace.logf(
                    "input",
                    "submit refused reason=slash_command_collapsed_paste input_bytes={d} expanded_bytes={d} paste_blocks={d}",
                    .{ raw_input.len, expanded.text.len, app.input_runtime.entities.pasted_blocks.items.len },
                );
                app.shell.render_requests.request(.footer);
                try status_note.showOn(app, .{
                    .topic = "input",
                    .tone = .@"error",
                    .body = collapsed_paste_slash_command_notice,
                });
                return;
            }
            const allow_slash_commands = collapsed_decision == .allow_commands;

            if (comptime agents.hasAgentField(App, "submission")) {
                if (agents.screenAgentOf(app).submission.compaction_pending and composerOnEnter(app, agents.screenAgentOf(app), expanded.text, allow_slash_commands) != .local_command) return;
                if (agents.screenAgentOf(app).submission.pending) |pending| {
                    const composer = composerOnEnter(app, agents.screenAgentOf(app), expanded.text, allow_slash_commands);
                    // The Enter sends nothing, so its blanks and an image
                    // staged without a placeholder leave, as they do below
                    // when no prompt waits.
                    if (composer == .empty) {
                        try clearComposerKeepingImagePrefix(app, agents.screenAgentOf(app), null);
                        app.shell.render_requests.request(.footer);
                    }
                    const enter = submission_state.pendingEnter(pending.phase, composer);
                    const trace_ctx: debug_trace.TraceContext = .{ .turn_id = pending.draft.turn_id };
                    switch (enter) {
                        .run_local_command => debug_trace.eventf("input", "pending_prompt_local_command_routed", trace_ctx, "phase={s}", .{@tagName(pending.phase)}),
                        .retry_sign_in => {
                            try retryHeldSignIn(app);
                            return;
                        },
                        // The prompt takes every step a prompt takes; `installPendingSubmission` holds it behind
                        // the waiting one or leaves it for the worker's queue.
                        .hold_behind, .queue_behind => {},
                        .keep_waiting => {
                            debug_trace.eventf("input", "prompt_submit_deferred_for_pending", trace_ctx, "phase={s}", .{@tagName(pending.phase)});
                            return;
                        },
                    }
                }
            }

            if (allow_slash_commands) {
                if (enteredCommand(app, agents.screenAgentOf(app), expanded.text)) |entered| {
                    if (try refuseSessionCommandOnSubagentScreen(app, agents.screenAgentOf(app), entered.command, entered.image_prefix)) return;
                    if (requiresPromptCredential(entered.command, entered.submission) and !try preflightQueuedPrompt(app, agents.screenAgentOf(app))) return;
                    try submitSlashCommand(app, entered.text, entered.image_prefix, max_prompt_history);
                    return;
                }
                const left_trimmed = std.mem.trimStart(u8, expanded.text, " \t\r\n");
                if (shouldRouteUnknownSlashCommand(app, resolvedSlashSubmission(app, agents.screenAgentOf(app), left_trimmed))) {
                    try submitSlashCommand(app, left_trimmed, null, max_prompt_history);
                    return;
                }
            }

            // Nothing to send: no turn is readied for it. Each image the
            // composer shows is a placeholder in its text, so an image staged
            // without one is not the person's and leaves with the rest.
            if (composerSendsNothing(app)) {
                try clearComposerKeepingImagePrefix(app, agents.screenAgentOf(app), null);
                app.shell.render_requests.request(.footer);
                return;
            }

            // On a subagent's screen the text is that subagent's own turn, as
            // on main, readied first so its profile limits it. Its work opens
            // only once the text is queued.
            const own_turn = if (comptime @hasDecl(App, "prepareSubagentOnScreen"))
                app.prepareSubagentOnScreen(agents.screenAgentOf(app)) catch |err| {
                    debug_trace.logf("host", "own turn refused agent={s} reason={s}", .{ app.screenAgentId(), @errorName(err) });
                    var name_buf: [32]u8 = undefined;
                    var body_buf: [160]u8 = undefined;
                    const home = homeHint(app, &name_buf);
                    try app.writeDomainNotice(.{
                        .topic = "subagent",
                        .tone = .@"error",
                        .body = if (err == error.OneOffChild)
                            std.mem.print(&body_buf, "This subagent ran a single task and can't take messages. Press {s} and pick {s} to go back.", .{ home.key, home.name }) catch
                                "This subagent ran a single task and can't take messages."
                        else
                            "This subagent can't take a message right now, so your message wasn't sent.",
                    }, true);
                    return;
                }
            else
                false;

            const first_image_id = if (comptime @hasDecl(App, "peekNextImageId"))
                app.peekNextImageId(agents.screenAgentOf(app))
            else
                try firstAvailableImageId(agents.screenAgentOf(app).pending_images.items);
            var extracted = image_attachments.extractInlineImageAttachments(
                app.alloc,
                app.workspace_root,
                expanded.text,
                first_image_id,
            ) catch |err| {
                const message = switch (err) {
                    error.InvalidImageId, error.ImageIdOverflow => return err,
                    error.UnsupportedImageType => try app.alloc.dupe(u8, "unsupported image type"),
                    error.FileNotFound => try app.alloc.dupe(u8, "image file not found"),
                    else => try app.alloc.print("failed to attach image: {s}", .{@errorName(err)}),
                };
                defer app.alloc.free(message);
                try app.writeDomainNotice(.{
                    .topic = "images",
                    .tone = .@"error",
                    .body = message,
                }, true);
                app.shell.render_requests.request(.footer);
                return;
            };
            var discard_extracted = true;
            defer if (discard_extracted)
                extracted.discard(app.alloc)
            else
                extracted.deinit(app.alloc);
            for (extracted.images) |image| {
                if (image_attachments.findImageIndexById(agents.screenAgentOf(app).pending_images.items, image.id) != null) return error.DuplicateImageId;
            }
            if (try captureExtractedImages(app, extracted.images) == .rejected) {
                app.shell.render_requests.request(.footer);
                return;
            }

            const has_inline_images = extracted.images.len > 0;
            const effective_text = extracted.text;

            var staged_images = if (agents.screenAgentOf(app).pending_images.items.len > 0 or extracted.images.len > 0)
                try stagePendingImages(app.alloc, agents.screenAgentOf(app).pending_images.items, extracted.images)
            else
                null;
            defer if (staged_images) |*images| deinitOwnedImageList(app.alloc, images);

            var image_occurrences = try projectImageOccurrencesForSubmit(
                app.alloc,
                app.input_runtime.edit_state.input.items,
                expanded.text,
                effective_text,
                app.input_runtime.entities.pasted_blocks.items,
                app.input_runtime.entities.image_tokens.items,
                agents.screenAgentOf(app).pending_images.items,
                extracted.edits,
                extracted.images,
            );
            defer image_occurrences.deinit(app.alloc);

            // One mapping owns both placeholder IDs and attachment order.
            const visual_text = if (staged_images) |*images|
                try mapSubmittedImages(
                    app.alloc,
                    effective_text,
                    images,
                    image_occurrences.items,
                    firstRemappedImageId(app, agents.screenAgentOf(app)),
                )
            else
                VisualText{ .text = effective_text, .owned = false };
            defer if (visual_text.owned) app.alloc.free(visual_text.text);
            const display_skill_tokens = try projectSkillTokensForSubmit(
                app.alloc,
                app.input_runtime.edit_state.input.items,
                expanded.text,
                effective_text,
                visual_text.text,
                app.input_runtime.entities.pasted_blocks.items,
                app.input_runtime.entities.skill_tokens.items,
                extracted.edits,
                image_occurrences.items,
            );
            defer if (display_skill_tokens.len > 0) app.alloc.free(display_skill_tokens);
            var history_projection: ?ComposerHistoryProjection = if (composerHistoryEnabled(app))
                try prepareComposerHistoryProjection(
                    app,
                    expanded.text,
                    visual_text.text,
                    display_skill_tokens,
                    image_occurrences.items,
                    has_inline_images,
                )
            else
                null;
            defer if (history_projection) |*projection| projection.deinit(app.alloc);
            const has_images_for_submit = if (staged_images) |*images|
                images.items.len > 0
            else
                agents.screenAgentOf(app).pending_images.items.len > 0;

            const admission = if (staged_images) |*images|
                try enqueuePromptWithStagedImages(
                    app,
                    agents.screenAgentOf(app),
                    visual_text.text,
                    display_skill_tokens,
                    images,
                    !allow_slash_commands,
                )
            else
                try enqueuePromptForSubmit(
                    app,
                    agents.screenAgentOf(app),
                    visual_text.text,
                    display_skill_tokens,
                    !allow_slash_commands,
                );
            if (try composerKeepsPrompt(app, admission)) return;
            if (own_turn) app.openSubagentTurnWork(admittedTurnId(agents.screenAgentOf(app), admission));
            commitStableExtractedImageIds(app, agents.screenAgentOf(app), extracted.images);
            commitRemappedImageIds(app, agents.screenAgentOf(app), visual_text.next_image_id);
            if (visual_text.text.len > 0) {
                if (history_projection) |*projection| {
                    recordAcceptedPromptComposerHistory(
                        app,
                        agents.screenAgentOf(app),
                        max_prompt_history,
                        projection,
                    );
                }
            }
            if (admission == .enqueued and !has_images_for_submit and visual_text.text.len > 0) {
                recordAcceptedInput(app, visual_text.text);
            }
            discard_extracted = false;
            releasePendingImages(app, agents.screenAgentOf(app));
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            if (acceptedPromptNeedsImmediateFooter(app, agents.screenAgentOf(app))) {
                app.shell.render_requests.request(.footer);
            }
        }

        /// The instance a notice on a subagent's screen sends the user back
        /// to, and the key that opens the agent list to pick it; `main` and
        /// ↓ for an app without instances.
        fn homeHint(app: *App, name_buf: []u8) struct { name: []const u8, key: []const u8 } {
            if (comptime @hasDecl(App, "subagentHome")) {
                if (app.subagentHome(name_buf)) |home| return .{ .name = home.name, .key = home.key };
            }
            return .{ .name = "main", .key = "↓" };
        }

        /// `/resume`, `/new`, `/fork`, `/clear`, and `/reset` replace main's
        /// session, so they don't run on a subagent's screen. On a
        /// subagent they would swap its saved conversation for a fresh one
        /// that is never saved. The command leaves the composer, and the
        /// images typed before it stay, as when a command after images
        /// runs. Returns true when it refused.
        fn refuseSessionCommandOnSubagentScreen(
            app: *App,
            agent: *AppAgent,
            command: *const command_specs.PackedSlashSpec,
            image_prefix: ?[]const u8,
        ) !bool {
            if (comptime !@hasDecl(App, "subagentOnScreen")) return false;
            if (!app.subagentOnScreen()) return false;
            switch (command.kind) {
                .new_session, .resume_session, .fork_session, .clear_screen, .reset_session => {},
                else => return false,
            }
            // The composer is cleared first, so the key the notice names is
            // the one the footer shows after it: ↓ once the composer is idle.
            try clearComposerKeepingImagePrefix(app, agent, image_prefix);
            var name_buf: [32]u8 = undefined;
            var body_buf: [192]u8 = undefined;
            const home = homeHint(app, &name_buf);
            const body = std.mem.print(&body_buf, "{s} works on {s}'s screen. Press {s} and pick {s} to go back.", .{ app.slashRegistry().commandText(command.*), home.name, home.key, home.name }) catch
                "This command works on an fx instance's screen, not a subagent's.";
            try app.writeDomainNotice(.{ .topic = "subagent", .tone = .neutral, .body = body }, true);
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn acceptedPromptNeedsImmediateFooter(_: *const App, agent: *const AppAgent) bool {
            if (comptime agents.hasAgentField(App, "stream")) return agent.stream.active;
            return true;
        }

        /// Whether a setting change waits for its ConfigChange check, so a submitted prompt waits too (RULES H3). An App
        /// without a hook gate never waits.
        fn holdsForHookCheck(app: *App) bool {
            if (comptime !@hasField(App, "hook_gate")) return false;
            return app.hook_gate.isPending();
        }

        fn preflightPrompt(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasDecl(App, "ensurePromptCredential")) {
                return App.ensurePromptCredential(app, agent);
            }
            return true;
        }

        /// A prompt that queues behind active work, or a command that needs a
        /// credential, must not wait on a credential refresh: the input loop
        /// would freeze until the network answers. The turn's worker, or the
        /// command's own background lookup, renews a due token.
        fn preflightQueuedPrompt(app: *App, agent: *AppAgent) !bool {
            if (comptime @hasDecl(App, "admitQueuedPromptCredential")) {
                return App.admitQueuedPromptCredential(app, agent);
            }
            return preflightPrompt(app, agent);
        }

        /// An empty Enter on a prompt held for a sign-in: refresh again and let the prompt go on.
        fn retryHeldSignIn(app: *App) !void {
            if (comptime @hasDecl(App, "retryPendingPromptCredential")) {
                switch (try App.retryPendingPromptCredential(app, agents.screenAgentOf(app))) {
                    // The prompt waits for a new refresh again, and
                    // its `/trace` record says it went on.
                    .pending => {
                        const resumed = resumePendingPromptAfterAuth(app, agents.screenAgentOf(app), "retry");
                        std.debug.assert(resumed);
                    },
                    .current => {
                        const resumed = resumePendingPromptAfterAuth(app, agents.screenAgentOf(app), "submit");
                        std.debug.assert(resumed);
                    },
                    .rejected => {},
                }
            } else if (try preflightPrompt(app, agents.screenAgentOf(app))) {
                const resumed = resumePendingPromptAfterAuth(app, agents.screenAgentOf(app), "submit");
                std.debug.assert(resumed);
            }
        }

        /// What Enter sends from the composer, whose text with its pastes expanded is `expanded_text`. A known
        /// slash command that needs no prompt credential runs even while a prompt waits to start. Images alone
        /// are a prompt, since each shows as its placeholder, so an Enter on them never retries a sign-in; a
        /// composer that sends nothing is empty (`composerSendsNothing`).
        fn composerOnEnter(app: *App, agent: *AppAgent, expanded_text: []const u8, allow_slash_commands: bool) submission_state.Composer {
            if (allow_slash_commands) {
                if (enteredCommand(app, agent, expanded_text)) |entered| {
                    return if (requiresPromptCredential(entered.command, entered.submission)) .credential_command else .local_command;
                }
            }
            if (composerSendsNothing(app)) return .empty;
            return .prompt;
        }

        /// A known slash command that Enter runs: at the start of the composer, or after its images.
        const EnteredCommand = struct {
            command: *const command_specs.PackedSlashSpec,
            /// What the credential check reads: the command the slash picker resolved.
            submission: []const u8,
            /// The command as typed, from its slash on.
            text: []const u8,
            /// The image placeholders before the command, or null when the command starts the composer.
            image_prefix: ?[]const u8,
        };

        /// Slices of `expanded_text`, the composer's text with its pastes expanded.
        fn enteredCommand(app: *App, agent: *AppAgent, expanded_text: []const u8) ?EnteredCommand {
            const left_trimmed = std.mem.trimStart(u8, expanded_text, " \t\r\n");
            const submission = resolvedSlashSubmission(app, agent, left_trimmed);
            if (knownSlashCommand(app, submission)) |command| {
                return .{ .command = command, .submission = submission, .text = left_trimmed, .image_prefix = null };
            }
            const command_start = pendingImagesPrefixEnd(
                app.input_runtime.edit_state.input.items,
                expanded_text,
                app.input_runtime.entities.pasted_blocks.items,
                app.input_runtime.entities.image_tokens.items,
                agent.pending_images.items,
            ) orelse return null;
            const command_text = expanded_text[command_start..];
            const command = knownSlashCommand(app, command_text) orelse return null;
            return .{ .command = command, .submission = command_text, .text = command_text, .image_prefix = expanded_text[0..command_start] };
        }

        fn knownSlashCommand(app: *const App, text: []const u8) ?*const command_specs.PackedSlashSpec {
            return lookupSlashCommand(app.slashRegistry(), text);
        }

        const ExternalPromptResult = enum {
            applied,
            busy,
            rejected,
        };

        /// Enqueues `text` on `agent` from an external control channel without
        /// modifying the interactive composer draft.
        pub fn submitExternalPrompt(app: *App, agent: *AppAgent, text: []const u8) !ExternalPromptResult {
            return switch (try enqueuePromptForSubmit(app, agent, text, &.{}, true)) {
                .pending, .held, .enqueued => .applied,
                .held_list_full => .busy,
                .rejected => .rejected,
            };
        }

        /// Sends `text` as the user's next prompt, the way Enter sends plain
        /// composer text: a turn that is already running queues it, and a
        /// prompt that waits to start holds it behind. The
        /// composer has already cleared its draft, so a refused prompt gets a
        /// notice rather than vanishing. Only `/sandbox setup` calls this.
        pub fn submitUserPrompt(app: *App, text: []const u8) !void {
            if (app.subagentOnScreen()) {
                try status_note.showOn(app, .{
                    .topic = "subagent",
                    .tone = .neutral,
                    .body = "This command works on main's screen. Go back to main to run it.",
                });
                return;
            }
            switch (try enqueuePromptForSubmit(app, agents.screenAgentOf(app), text, &.{}, false)) {
                .pending, .held, .enqueued => {},
                .held_list_full => try writeHeldListFullNotice(app, "was not sent. Run the command again to retry."),
                .rejected => try app.writeDomainNotice(.{
                    .topic = "",
                    .tone = .@"error",
                    .body = "Your message wasn't sent. Run the command again to retry.",
                }, true),
            }
        }

        /// Whether the composer holds exactly `/quit` (or an alias of it),
        /// which still runs while fx waits to restart for an upgrade.
        fn submitsQuit(app: *App) bool {
            const text = std.mem.trim(u8, app.input_runtime.edit_state.input.items, " \t\r\n");
            return command_specs.matchesSlashExact(app.slashRegistry(), text, .quit);
        }

        /// Whether Enter sends nothing: the composer's text, its pastes
        /// expanded, is blank. Each image the composer shows is a
        /// placeholder in that text, so an image staged without one does not
        /// count. `submit` sends nothing then, `composerOnEnter` calls it
        /// empty, and a waiting upgrade restart stays as it is.
        fn composerSendsNothing(app: *const App) bool {
            return paste_blocks.expandsToBlank(app.input_runtime.edit_state.input.items, app.input_runtime.entities.pasted_blocks.items);
        }

        /// When Enter on the composer sends nothing (`composerSendsNothing`),
        /// clears its blanks and an image staged without a placeholder, as
        /// `submit` does, and returns true. An Enter that answers something
        /// else on an empty composer, such as a request that waits for the
        /// user, asks this first.
        pub fn clearComposerThatSendsNothing(app: *App, agent: *AppAgent) !bool {
            if (!composerSendsNothing(app)) return false;
            try clearComposerKeepingImagePrefix(app, agent, null);
            app.shell.render_requests.request(.footer);
            return true;
        }

        fn shouldRouteUnknownSlashCommand(app: *App, text: []const u8) bool {
            if (text.len == 0 or text[0] != '/') return false;
            const command_end = std.mem.findAny(u8, text, " \t\r\n") orelse text.len;
            if (command_end != text.len) return false;
            if (std.mem.findScalar(u8, text[1..command_end], '/') != null) return false;
            if (app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state)) return false;
            if (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) != .slash) return false;
            return completion_rt.slashCompletionCandidateCount(app) == 0;
        }

        fn requiresPromptCredential(command: *const command_specs.PackedSlashSpec, submission: []const u8) bool {
            if (!command.requires_prompt_credential) return false;
            if (command.kind != .model) return true;

            var command_end: usize = 1;
            while (command_end < submission.len and !std.ascii.isWhitespace(submission[command_end])) : (command_end += 1) {}
            return std.mem.trim(u8, submission[command_end..], " \t\r\n").len > 0;
        }

        fn submitSlashCommand(
            app: *App,
            text: []const u8,
            retained_prefix: ?[]const u8,
            max_prompt_history: usize,
        ) !void {
            const command_text = resolvedSlashSubmission(app, agents.screenAgentOf(app), text);
            const command_copy = try app.alloc.dupe(u8, command_text);
            defer app.alloc.free(command_copy);
            try clearComposerKeepingImagePrefix(app, agents.screenAgentOf(app), retained_prefix);
            app.shell.render_requests.request(.footer);
            const origin: ?agents.ScreenToken = if (retained_prefix != null) agents.screenTokenOf(app) else null;
            defer if (origin) |token| if (agents.screenAgentIfSame(app, token)) |current| {
                if (current.pending_images.items.len == 0) {
                    app.input_runtime.inputResetState().clearCurrent(app.alloc);
                }
                app.shell.render_requests.request(.footer);
            };
            recordAcceptedSlashCommandHistory(
                app,
                max_prompt_history,
                command_copy,
            );
            try App.handleCommand(app, command_copy);
        }

        /// Clears the composer's text with its pasted blocks and its images,
        /// which are one draft (RULES D7), then puts back `image_prefix`, the
        /// image placeholders typed before a command, with their image
        /// tokens, so those images stay for the next prompt. Every other
        /// image leaves with its placeholder, as an edit that deletes a
        /// placeholder discards its image. `image_prefix` may point into the
        /// composer's own text. Nothing changes when it fails.
        fn clearComposerKeepingImagePrefix(app: *App, agent: *AppAgent, image_prefix: ?[]const u8) !void {
            const prefix_copy = try app.alloc.dupe(u8, image_prefix orelse "");
            defer app.alloc.free(prefix_copy);
            var retained_image_tokens = try projectRetainedImageTokens(app, agent, prefix_copy.len);
            defer retained_image_tokens.deinit(app.alloc);
            try app.input_runtime.edit_state.input.ensureTotalCapacity(app.alloc, prefix_copy.len);
            try app.input_runtime.entities.image_tokens.ensureTotalCapacity(app.alloc, retained_image_tokens.items.len);

            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            paste_blocks.clearBlocks(app.alloc, &app.input_runtime.entities.pasted_blocks);
            discardImagesNotRetained(app, agent, retained_image_tokens.items);
            app.input_runtime.edit_state.insertSliceAssumeCapacity(prefix_copy);
            app.input_runtime.entities.image_tokens.appendSliceAssumeCapacity(retained_image_tokens.items);
        }

        /// Discards each staged image that no token in `retained` shows, and
        /// its snapshot unless a retained image uses the same file. The
        /// retained images keep their order.
        fn discardImagesNotRetained(app: *App, agent: *AppAgent, retained: []const entity_spans.ImageTokenSpan) void {
            const images = agent.pending_images.items;
            var kept: usize = 0;
            for (images, 0..) |image, index| {
                for (retained) |token| {
                    if (token.id == image.id) break;
                } else continue;
                std.mem.swap(types.ImageAttachment, &images[kept], &images[index]);
                kept += 1;
            }
            const dropped = images[kept..];
            if (dropped.len == 0) return;
            debug_trace.logf("input", "draft images dropped count={d} kept={d} reason=left_composer", .{ dropped.len, kept });
            image_attachments.deleteUnreferencedImageSnapshots(dropped, images[0..kept]);
            for (dropped) |image| types.freeImageAttachment(app.alloc, image);
            agent.pending_images.shrinkRetainingCapacity(kept);
        }

        fn projectRetainedImageTokens(
            app: *App,
            agent: *AppAgent,
            expanded_prefix_len: usize,
        ) !std.ArrayList(entity_spans.ImageTokenSpan) {
            var projected: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
            errdefer projected.deinit(app.alloc);
            for (app.input_runtime.entities.image_tokens.items) |token| {
                if (!validRawImageToken(app.input_runtime.edit_state.input.items, token)) continue;
                if (image_attachments.findImageIndexById(
                    agent.pending_images.items,
                    token.id,
                ) == null) continue;
                const start = paste_blocks.projectOffsetThroughExpansion(
                    app.input_runtime.edit_state.input.items,
                    app.input_runtime.entities.pasted_blocks.items,
                    token.span.raw_start,
                ) orelse continue;
                const end = paste_blocks.projectOffsetThroughExpansion(
                    app.input_runtime.edit_state.input.items,
                    app.input_runtime.entities.pasted_blocks.items,
                    token.span.raw_end,
                ) orelse continue;
                if (end > expanded_prefix_len) continue;
                try projected.append(app.alloc, .{
                    .id = token.id,
                    .span = .{ .raw_start = start, .raw_end = end },
                });
            }
            return projected;
        }

        fn resolvedSlashSubmission(app: *App, agent: *AppAgent, text: []const u8) []const u8 {
            if (completion_rt.visibleSlashCompletionCount(app, agent) == 0) return text;
            return command_specs.resolveSlashSubmission(app.slashRegistry(), text, completion_rt.slashCompletionIndex(app, agent));
        }

        fn enqueuePromptForSubmit(
            app: *App,
            agent: *AppAgent,
            prompt: []const u8,
            skill_tokens: []const registered_entities.SkillTokenSpan,
            prompt_only: bool,
        ) !PromptAdmission {
            // Sending a prompt starts a reload of an MCP config changed
            // outside this session, then clears the MCP notices the user has
            // seen. What the reload brings, such as a server that needs a
            // login, hasn't been seen yet, so it stays on the status line.
            const mcp_loaded = if (comptime @hasDecl(App, "refreshMcpHostForPrompt")) app.refreshMcpHostForPrompt(agent) else false;
            if (comptime @hasField(App, "mcp") and @hasDecl(@FieldType(App, "mcp"), "dismissHostStatus")) {
                if (!mcp_loaded) app.mcp.dismissHostStatus();
            }
            // The first prompt starts the MCP servers whose tool names fx
            // holds none of; a launch starts none.
            if (comptime @hasField(App, "mcp") and @hasDecl(@FieldType(App, "mcp"), "noteFirstUse")) app.mcp.noteFirstUse();
            switch (try installPendingSubmission(app, agent, prompt, skill_tokens, prompt_only)) {
                .installed => return .pending,
                .held => return .held,
                .held_list_full => return .held_list_full,
                .unavailable => {},
            }
            if (!try preflightQueuedPrompt(app, agent)) return .rejected;
            const accepted = if (comptime @hasDecl(App, "enqueuePromptWithSkillBindings"))
                try App.enqueuePromptWithSkillBindings(app, agent, prompt, skill_tokens)
            else
                try App.enqueuePrompt(app, prompt);
            if (!accepted) return .rejected;
            return .enqueued;
        }

        fn installPendingSubmission(
            app: *App,
            agent: *AppAgent,
            prompt: []const u8,
            skill_tokens: []const registered_entities.SkillTokenSpan,
            prompt_only: bool,
        ) !PendingInstall {
            if (comptime !agents.hasAgentField(App, "submission") or
                !agents.hasAgentField(App, "worker") or
                !@hasDecl(@TypeOf(agent.worker), "tryHoldTurnStart") or
                !@hasDecl(@TypeOf(agent.worker), "releaseTurnStartHold"))
            {
                return .unavailable;
            }
            // Checked first, so no check below sends a new prompt to the worker ahead of one that waits.
            if (agent.submission.pending) |waiting| {
                // A queued prompt is the worker's, so a new one queues behind it.
                if (waiting.phase == .queued) return .unavailable;
                return holdBehindPending(app, agent, waiting, prompt, skill_tokens, prompt_only);
            }
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) return .unavailable;
            }
            if (comptime @hasField(App, "pacer") and
                @hasDecl(@TypeOf(app.pacer), "hasPending"))
            {
                if (app.pacer.hasPending()) return .unavailable;
            }
            if (comptime @hasField(App, "shell") and
                @hasDecl(@TypeOf(app.shell), "fullTranscriptActive"))
            {
                if (app.shell.fullTranscriptActive()) return .unavailable;
            }
            if (!agent.worker.tryHoldTurnStart()) return .unavailable;
            errdefer agent.worker.releaseTurnStartHold();

            var draft = try buildPendingPromptDraft(
                app.alloc,
                debug_trace.nextTurnId(),
                prompt,
                agent.pending_images.items,
                skill_tokens,
            );
            draft.prompt_only = prompt_only;
            recordDraftAccepted(agent, &draft);
            agent.submission.pending = PendingSubmission.init(draft);
            // The activity row counts from this Enter.
            agent.submission.pending.?.startClock(wallNowMs(app));
            // Taken here, before the composer empties, which forgets the draft refresh.
            if (comptime @hasDecl(App, "takeDraftSkillRefresh")) {
                agent.submission.pending.?.skill_refresh_generation = App.takeDraftSkillRefresh(app);
            }
            noteWait(&agent.submission.pending.?, .starting_turn);
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf(
                "input",
                "pending_prompt_installed",
                .{ .turn_id = draft.turn_id },
                "prompt_bytes={d} images={d} skill_spans={d} draft_skill_refresh={d}",
                .{
                    draft.prompt.len,
                    draft.images.len,
                    draft.skill_display_spans.len,
                    agent.submission.pending.?.skill_refresh_generation orelse 0,
                },
            );
            return .installed;
        }

        /// Holds a new prompt behind `waiting`, which the worker does not have yet, with its own copy of the
        /// staged images and skill spans (RULES D9).
        fn holdBehindPending(
            app: *App,
            agent: *AppAgent,
            waiting: PendingSubmission,
            prompt: []const u8,
            skill_tokens: []const registered_entities.SkillTokenSpan,
            prompt_only: bool,
        ) !PendingInstall {
            const held = &agent.submission.held;
            if (held.items.len >= submission_state.held_prompt_cap) {
                debug_trace.eventf("input", "held_prompt_refused", .{ .turn_id = waiting.draft.turn_id }, "kind=prompt prompt_bytes={d} images={d} reason=held_list_full held={d}", .{ prompt.len, agent.pending_images.items.len, held.items.len });
                return .held_list_full;
            }
            try held.ensureUnusedCapacity(app.alloc, 1);
            var draft = try buildPendingPromptDraft(
                app.alloc,
                debug_trace.nextTurnId(),
                prompt,
                agent.pending_images.items,
                skill_tokens,
            );
            draft.prompt_only = prompt_only;
            recordDraftAccepted(agent, &draft);
            held.appendAssumeCapacity(draft);
            app.shell.render_requests.request(.transcript);
            app.shell.render_requests.request(.footer);
            debug_trace.eventf(
                "input",
                "prompt_held_for_pending",
                .{ .turn_id = draft.turn_id },
                "phase={s} held={d} prompt_bytes={d} images={d} skill_spans={d}",
                .{ @tagName(waiting.phase), held.items.len, draft.prompt.len, draft.images.len, draft.skill_display_spans.len },
            );
            return .held;
        }

        /// Says the held list is full, then `outcome`: what happens to the refused prompt.
        fn writeHeldListFullNotice(app: *App, outcome: []const u8) !void {
            var body_buf: [192]u8 = undefined;
            const body = std.mem.print(&body_buf, "{d} prompts already wait behind one that has not started, so this one {s}", .{ submission_state.held_prompt_cap, outcome }) catch
                "Too many prompts already wait behind one that has not started.";
            try app.writeDomainNotice(.{ .topic = "prompt", .tone = .neutral, .body = body }, true);
        }

        /// The turn the prompt that `admission` admitted runs as, so the work
        /// it opens names the turn a stop of it stops; null when it was refused.
        fn admittedTurnId(agent: *AppAgent, admission: PromptAdmission) ?u64 {
            if (comptime !agents.hasAgentField(App, "submission") or !agents.hasAgentField(App, "last_prompt_turn_id")) return null;
            return switch (admission) {
                .rejected, .held_list_full => null,
                .pending => if (agent.submission.pending) |pending| pending.draft.turn_id else null,
                .held => if (agent.submission.held.items.len > 0) agent.submission.held.items[agent.submission.held.items.len - 1].turn_id else null,
                .enqueued => agent.last_prompt_turn_id,
            };
        }

        /// Whether Enter keeps the composer's text: the prompt was refused. A full held list says why.
        fn composerKeepsPrompt(app: *App, admission: PromptAdmission) !bool {
            if (admission == .held_list_full) try writeHeldListFullNotice(app, "stays in the composer.");
            return admission.refused();
        }

        fn enqueuePromptWithStagedImages(
            app: *App,
            agent: *AppAgent,
            prompt: []const u8,
            skill_tokens: []const registered_entities.SkillTokenSpan,
            staged_images: *std.ArrayList(types.ImageAttachment),
            prompt_only: bool,
        ) !PromptAdmission {
            const original_images = agent.pending_images;
            agent.pending_images = staged_images.*;
            staged_images.* = .empty;
            errdefer {
                deinitOwnedImageList(app.alloc, &agent.pending_images);
                agent.pending_images = original_images;
            }

            const admission = try enqueuePromptForSubmit(
                app,
                agent,
                prompt,
                skill_tokens,
                prompt_only,
            );
            if (admission.refused()) {
                staged_images.* = agent.pending_images;
                agent.pending_images = original_images;
                return admission;
            }

            var committed_images = original_images;
            deinitOwnedImageList(app.alloc, &committed_images);
            return admission;
        }

        fn firstAvailableImageId(images: []const types.ImageAttachment) !usize {
            var highest_id: usize = 0;
            for (images) |image| highest_id = @max(highest_id, image.id);
            return std.math.add(usize, highest_id, 1);
        }

        fn commitStableExtractedImageIds(
            app: *App,
            agent: *AppAgent,
            images: []const types.ImageAttachment,
        ) void {
            if (comptime !@hasDecl(App, "nextImageId")) return;
            for (images) |image| {
                const committed_id = app.nextImageId(agent);
                std.debug.assert(committed_id == image.id);
            }
        }

        fn captureExtractedImages(
            app: *App,
            images: []types.ImageAttachment,
        ) !image_attachments.CaptureAdmissionResult {
            return image_attachments.captureImageAttachmentsForAdmission(App, app, images);
        }

        fn stagePendingImages(
            alloc: std.mem.Allocator,
            pending: []const types.ImageAttachment,
            extracted: []const types.ImageAttachment,
        ) !std.ArrayList(types.ImageAttachment) {
            const pending_copy = try types.dupeImageAttachmentSlice(alloc, pending);
            var staged = std.ArrayList(types.ImageAttachment).fromOwnedSlice(pending_copy);
            errdefer deinitOwnedImageList(alloc, &staged);

            const extracted_copy = try types.dupeImageAttachmentSlice(alloc, extracted);
            errdefer types.freeImageAttachmentSlice(alloc, extracted_copy);
            if (extracted_copy.len > 0) {
                try staged.ensureUnusedCapacity(alloc, extracted_copy.len);
                staged.appendSliceAssumeCapacity(extracted_copy);
                alloc.free(extracted_copy);
            }
            return staged;
        }

        fn deinitOwnedImageList(alloc: std.mem.Allocator, images: *std.ArrayList(types.ImageAttachment)) void {
            for (images.items) |image| types.freeImageAttachment(alloc, image);
            images.deinit(alloc);
            images.* = .empty;
        }

        fn releasePendingImages(app: *App, agent: *AppAgent) void {
            if (comptime @hasDecl(App, "releasePendingImages")) {
                App.releasePendingImages(app, agent);
            } else {
                app.clearPendingImages(agent);
            }
        }

        fn recordAcceptedInput(app: *App, text: []const u8) void {
            if (comptime !@hasField(App, "prompt_history")) return;
            const outcome = app.prompt_history.recordAccepted(
                app.alloc,
                io_mod.milliTimestamp(),
                app.workspace_root,
                text,
            );
            if (outcome != .warning) return;
            const err = app.prompt_history.lastAppendError() orelse
                error.PromptHistoryWriteFailed;
            const notice = app.alloc.print(
                "failed to save input history ({s}); submission continued",
                .{@errorName(err)},
            ) catch |notice_err| {
                debug_trace.logf(
                    "prompt_history",
                    "warning allocation failed err={s}",
                    .{@errorName(notice_err)},
                );
                return;
            };
            defer app.alloc.free(notice);
            app.writeDomainNotice(.{
                .topic = "history",
                .tone = .warning,
                .body = notice,
            }, true) catch |notice_err| {
                debug_trace.logf(
                    "prompt_history",
                    "warning output failed err={s}",
                    .{@errorName(notice_err)},
                );
                return;
            };
            app.prompt_history.noteAppendWarningShown();
        }

        fn recordAcceptedPromptComposerHistory(
            app: *App,
            agent: *AppAgent,
            max_prompt_history: usize,
            projection: *const ComposerHistoryProjection,
        ) void {
            recordComposerHistory(
                app,
                max_prompt_history,
                projection.input,
                projection.pasted_blocks.items,
                agent.pending_images.items,
                projection.image_tokens.items,
                projection.skill_tokens.items,
            );
        }

        fn recordAcceptedSlashCommandHistory(
            app: *App,
            max_prompt_history: usize,
            command: []const u8,
        ) void {
            recordComposerHistory(
                app,
                max_prompt_history,
                command,
                &.{},
                &.{},
                &.{},
                &.{},
            );
            recordAcceptedInput(app, command);
        }

        fn recordComposerHistory(
            app: *App,
            max_prompt_history: usize,
            text: []const u8,
            pasted: []const paste_blocks.PastedBlock,
            images: []const types.ImageAttachment,
            image_tokens: []const entity_spans.ImageTokenSpan,
            skill_tokens: []const registered_entities.SkillTokenSpan,
        ) void {
            if (comptime @hasField(App, "prompt_history")) {
                if (!app.prompt_history.enabled) return;
            }
            app.input_runtime.composer_history.record(
                app.alloc,
                max_prompt_history,
                text,
                pasted,
                images,
                image_tokens,
                skill_tokens,
            ) catch |err| {
                debug_trace.logf(
                    "input",
                    "composer history record skipped err={s}",
                    .{@errorName(err)},
                );
            };
        }

        fn prepareComposerHistoryProjection(
            app: *App,
            expanded_text: []const u8,
            visual_text: []const u8,
            display_skill_tokens: []const registered_entities.SkillTokenSpan,
            image_occurrences: []const ImageOccurrence,
            has_extracted_images: bool,
        ) !ComposerHistoryProjection {
            var submitted_image_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
            defer submitted_image_tokens.deinit(app.alloc);
            try submitted_image_tokens.ensureTotalCapacity(
                app.alloc,
                image_occurrences.len,
            );
            for (image_occurrences) |occurrence| {
                if (occurrence.submitted_id == 0) continue;
                const span = occurrence.submitted_span orelse return error.InvalidImageOccurrence;
                submitted_image_tokens.appendAssumeCapacity(.{
                    .id = occurrence.submitted_id,
                    .span = .{
                        .raw_start = span.start,
                        .raw_end = span.end,
                    },
                });
            }

            if (app.input_runtime.entities.pasted_blocks.items.len > 0 and
                !has_extracted_images)
            {
                if (try prepareCompactComposerHistoryProjection(
                    app,
                    expanded_text,
                    visual_text,
                    display_skill_tokens,
                    submitted_image_tokens.items,
                )) |compact| return compact;
                debug_trace.logf(
                    "input",
                    "accepted draft paste provenance unavailable after projection blocks={d}",
                    .{app.input_runtime.entities.pasted_blocks.items.len},
                );
            }
            if (app.input_runtime.entities.pasted_blocks.items.len > 0 and
                has_extracted_images)
            {
                debug_trace.logf(
                    "input",
                    "accepted draft paste provenance unavailable after inline image extraction blocks={d}",
                    .{app.input_runtime.entities.pasted_blocks.items.len},
                );
            }

            var fallback = ComposerHistoryProjection{ .input = visual_text };
            errdefer fallback.deinit(app.alloc);
            try fallback.image_tokens.appendSlice(
                app.alloc,
                submitted_image_tokens.items,
            );
            try fallback.skill_tokens.appendSlice(
                app.alloc,
                display_skill_tokens,
            );
            return fallback;
        }

        fn prepareCompactComposerHistoryProjection(
            app: *App,
            expanded_text: []const u8,
            visual_text: []const u8,
            display_skill_tokens: []const registered_entities.SkillTokenSpan,
            submitted_image_tokens: []const entity_spans.ImageTokenSpan,
        ) !?ComposerHistoryProjection {
            const raw_input = app.input_runtime.edit_state.input.items;
            if (!std.mem.eql(u8, expanded_text, visual_text)) return null;
            const raw_start: usize = 0;
            const raw_end = raw_input.len;

            var compact = ComposerHistoryProjection{
                .input = raw_input[raw_start..raw_end],
            };
            var transferred = false;
            defer if (!transferred) compact.deinit(app.alloc);
            for (app.input_runtime.entities.pasted_blocks.items) |block| {
                if (block.span.raw_end <= raw_start or block.span.raw_start >= raw_end) {
                    continue;
                }
                if (block.span.raw_start < raw_start or block.span.raw_end > raw_end) {
                    return null;
                }
                try compact.pasted_blocks.append(app.alloc, .{
                    .id = block.id,
                    .text = block.text,
                    .line_count = block.line_count,
                    .span = .{
                        .raw_start = block.span.raw_start - raw_start,
                        .raw_end = block.span.raw_end - raw_start,
                    },
                });
            }

            const expanded_compact = try paste_blocks.expand(
                app.alloc,
                compact.input,
                compact.pasted_blocks.items,
            );
            defer if (expanded_compact.owned) app.alloc.free(expanded_compact.text);
            if (!std.mem.eql(u8, expanded_compact.text, visual_text)) return null;

            for (app.input_runtime.entities.image_tokens.items) |token| {
                if (token.span.raw_end <= raw_start or token.span.raw_start >= raw_end) {
                    continue;
                }
                if (token.span.raw_start < raw_start or token.span.raw_end > raw_end) {
                    return null;
                }
                try compact.image_tokens.append(app.alloc, .{
                    .id = token.id,
                    .span = .{
                        .raw_start = token.span.raw_start - raw_start,
                        .raw_end = token.span.raw_end - raw_start,
                    },
                });
            }
            if (!sameImageTokenIds(
                compact.image_tokens.items,
                submitted_image_tokens,
            )) {
                return null;
            }

            for (app.input_runtime.entities.skill_tokens.items) |token| {
                if (token.raw_end <= raw_start or token.raw_start >= raw_end) continue;
                if (token.raw_start < raw_start or token.raw_end > raw_end) return null;
                try compact.skill_tokens.append(app.alloc, .{
                    .raw_start = token.raw_start - raw_start,
                    .raw_end = token.raw_end - raw_start,
                    .name = token.name,
                    .path = token.path,
                    .display_source = token.display_source,
                    .owns_trailing_separator = token.owns_trailing_separator,
                });
            }
            if (!sameSkillSources(
                compact.skill_tokens.items,
                display_skill_tokens,
            )) {
                return null;
            }

            transferred = true;
            return compact;
        }

        fn sameImageTokenIds(
            raw_tokens: []const entity_spans.ImageTokenSpan,
            submitted_tokens: []const entity_spans.ImageTokenSpan,
        ) bool {
            if (raw_tokens.len != submitted_tokens.len) return false;
            for (raw_tokens, submitted_tokens) |raw, submitted| {
                if (raw.id != submitted.id) return false;
            }
            return true;
        }

        fn sameSkillSources(
            raw_tokens: []const registered_entities.SkillTokenSpan,
            submitted_tokens: []const registered_entities.SkillTokenSpan,
        ) bool {
            if (raw_tokens.len != submitted_tokens.len) return false;
            for (raw_tokens, submitted_tokens) |raw, submitted| {
                if (!std.mem.eql(u8, raw.name, submitted.name) or
                    !std.mem.eql(u8, raw.path, submitted.path) or
                    raw.display_source != submitted.display_source or
                    raw.owns_trailing_separator != submitted.owns_trailing_separator)
                {
                    return false;
                }
            }
            return true;
        }

        const VisualText = struct {
            text: []const u8,
            owned: bool,
            next_image_id: ?usize = null,
        };

        const ImageOccurrence = struct {
            /// Coordinates before collision-driven ID rewriting.
            span: Span,
            attachment_index: usize,
            source_id: usize,
            submitted_id: usize = 0,
            submitted_span: ?Span = null,
        };

        fn projectImageOccurrencesForSubmit(
            alloc: std.mem.Allocator,
            raw_input: []const u8,
            expanded_text: []const u8,
            effective_text: []const u8,
            pasted_blocks: []const paste_blocks.PastedBlock,
            image_tokens: []const entity_spans.ImageTokenSpan,
            pending_images: []const types.ImageAttachment,
            edits: []const image_attachments.InlineImageEdit,
            extracted_images: []const types.ImageAttachment,
        ) !std.ArrayList(ImageOccurrence) {
            var occurrences: std.ArrayList(ImageOccurrence) = .empty;
            errdefer occurrences.deinit(alloc);
            for (image_tokens) |token| {
                if (!validRawImageToken(raw_input, token)) continue;
                const attachment_index = image_attachments.findImageIndexById(pending_images, token.id) orelse continue;
                const expanded = projectSpanThroughPasteExpansion(raw_input, pasted_blocks, .{
                    .start = token.span.raw_start,
                    .end = token.span.raw_end,
                }) orelse continue;
                const span = project_inline_span(expanded_text.len, expanded, edits) orelse continue;
                try appendImageOccurrenceSorted(alloc, &occurrences, .{
                    .span = span,
                    .attachment_index = attachment_index,
                    .source_id = token.id,
                });
            }

            if (edits.len != extracted_images.len) return error.InvalidImageOccurrence;
            for (edits, extracted_images, 0..) |edit, image, index| {
                if (edit.id != image.id or !edit.output.isValid(effective_text.len)) return error.InvalidImageOccurrence;
                const match = image_attachments.matchImagePlaceholder(effective_text, edit.output.raw_start) orelse return error.InvalidImageOccurrence;
                if (match.id != edit.id or edit.output.raw_start + match.length != edit.output.raw_end) return error.InvalidImageOccurrence;
                try appendImageOccurrenceSorted(alloc, &occurrences, .{
                    .span = .{ .start = edit.output.raw_start, .end = edit.output.raw_end },
                    .attachment_index = pending_images.len + index,
                    .source_id = edit.id,
                });
            }
            return occurrences;
        }

        fn appendImageOccurrenceSorted(
            alloc: std.mem.Allocator,
            occurrences: *std.ArrayList(ImageOccurrence),
            occurrence: ImageOccurrence,
        ) !void {
            try occurrences.append(alloc, occurrence);
            var index = occurrences.items.len - 1;
            while (index > 0 and
                occurrences.items[index].span.start < occurrences.items[index - 1].span.start)
            {
                std.mem.swap(
                    ImageOccurrence,
                    &occurrences.items[index],
                    &occurrences.items[index - 1],
                );
                index -= 1;
            }
        }

        fn mapSubmittedImages(
            alloc: std.mem.Allocator,
            text: []const u8,
            images: *std.ArrayList(types.ImageAttachment),
            occurrences: []ImageOccurrence,
            first_remapped_id: usize,
        ) !VisualText {
            if (images.items.len == 0) return .{ .text = text, .owned = false };

            const used = try alloc.alloc(bool, images.items.len);
            defer alloc.free(used);
            @memset(used, false);

            var ordered: std.ArrayList(types.ImageAttachment) = .empty;
            defer ordered.deinit(alloc);
            try ordered.ensureTotalCapacity(alloc, images.items.len);

            var remapped_id = first_remapped_id;
            var ids_changed = false;
            for (occurrences) |*occurrence| {
                if (occurrence.attachment_index >= images.items.len or
                    used[occurrence.attachment_index])
                {
                    return error.InvalidImageOccurrence;
                }
                var image = images.items[occurrence.attachment_index];
                if (image.id != occurrence.source_id) return error.InvalidImageOccurrence;
                if (literalImageIdUsed(text, occurrences, image.id)) {
                    remapped_id = try nextRemappedImageId(
                        text,
                        occurrences,
                        images.items,
                        remapped_id,
                    );
                    image.id = remapped_id;
                    remapped_id = try std.math.add(usize, remapped_id, 1);
                    ids_changed = true;
                }
                occurrence.submitted_id = image.id;
                occurrence.submitted_span = occurrence.span;
                ordered.appendAssumeCapacity(image);
                used[occurrence.attachment_index] = true;
            }

            for (images.items, used) |image, retained| {
                if (!retained) types.freeImageAttachment(alloc, image);
            }
            @memcpy(images.items[0..ordered.items.len], ordered.items);
            images.items.len = ordered.items.len;

            if (!ids_changed) {
                return .{ .text = text, .owned = false };
            }
            var out: std.ArrayList(u8) = .empty;
            errdefer out.deinit(alloc);
            var cursor: usize = 0;
            for (occurrences) |*occurrence| {
                if (occurrence.span.start < cursor or occurrence.span.end > text.len) {
                    return error.InvalidImageOccurrence;
                }
                try out.appendSlice(alloc, text[cursor..occurrence.span.start]);
                const start = out.items.len;
                var placeholder_buf: [64]u8 = undefined;
                const placeholder = try image_attachments.formatImagePlaceholder(
                    &placeholder_buf,
                    occurrence.submitted_id,
                );
                try out.appendSlice(alloc, placeholder);
                occurrence.submitted_span = .{ .start = start, .end = out.items.len };
                cursor = occurrence.span.end;
            }
            try out.appendSlice(alloc, text[cursor..]);
            return .{
                .text = try out.toOwnedSlice(alloc),
                .owned = true,
                .next_image_id = if (ids_changed) remapped_id else null,
            };
        }

        fn firstRemappedImageId(app: *const App, agent: *const AppAgent) usize {
            if (comptime @hasDecl(App, "peekNextImageId")) {
                return app.peekNextImageId(agent);
            }
            return 1;
        }

        fn commitRemappedImageIds(app: *App, agent: *AppAgent, next_image_id: ?usize) void {
            const next = next_image_id orelse return;
            if (comptime @hasDecl(App, "peekNextImageId") and
                @hasDecl(App, "nextImageId"))
            {
                while (app.peekNextImageId(agent) < next) {
                    const committed_id = app.nextImageId(agent);
                    std.debug.assert(committed_id < next);
                }
            }
        }

        fn nextRemappedImageId(
            text: []const u8,
            occurrences: []const ImageOccurrence,
            images: []const types.ImageAttachment,
            first_candidate: usize,
        ) !usize {
            var candidate = first_candidate;
            while (literalImageIdUsed(text, occurrences, candidate) or image_attachments.findImageIndexById(images, candidate) != null) {
                candidate = try std.math.add(usize, candidate, 1);
            }
            return candidate;
        }

        fn literalImageIdUsed(
            text: []const u8,
            occurrences: []const ImageOccurrence,
            id: usize,
        ) bool {
            var index: usize = 0;
            while (index < text.len) {
                const match = image_attachments.matchImagePlaceholder(text, index) orelse {
                    index += 1;
                    continue;
                };
                const end = index + match.length;
                var registered = false;
                for (occurrences) |occurrence| {
                    if (occurrence.span.start == index and
                        occurrence.span.end == end and
                        occurrence.source_id == match.id)
                    {
                        registered = true;
                        break;
                    }
                }
                if (!registered and match.id == id) return true;
                index = end;
            }
            return false;
        }

        fn projectSpanThroughSubmittedImages(
            text: []const u8,
            occurrences: []const ImageOccurrence,
            span: Span,
        ) ?Span {
            if (span.start > span.end or span.end > text.len) return null;
            const start = projectOffsetThroughSubmittedImages(
                text,
                occurrences,
                span.start,
            ) orelse return null;
            const end = projectOffsetThroughSubmittedImages(
                text,
                occurrences,
                span.end,
            ) orelse return null;
            if (end < start) return null;
            return .{ .start = start, .end = end };
        }

        fn projectOffsetThroughSubmittedImages(
            text: []const u8,
            occurrences: []const ImageOccurrence,
            source_offset: usize,
        ) ?usize {
            if (source_offset > text.len) return null;

            var source_cursor: usize = 0;
            var output_cursor: usize = 0;
            for (occurrences) |occurrence| {
                const output = occurrence.submitted_span orelse return null;
                if (occurrence.span.start < source_cursor or
                    occurrence.span.end <= occurrence.span.start or
                    occurrence.span.end > text.len or
                    occurrence.submitted_id == 0 or output.end <= output.start)
                {
                    return null;
                }
                const start = std.math.add(usize, output_cursor, occurrence.span.start - source_cursor) catch return null;
                if (output.start != start) return null;
                if (source_offset < occurrence.span.start) {
                    return std.math.add(usize, output_cursor, source_offset - source_cursor) catch null;
                }
                if (source_offset < occurrence.span.end) {
                    return if (source_offset == occurrence.span.start) output.start else null;
                }
                output_cursor = output.end;
                source_cursor = occurrence.span.end;
            }
            return std.math.add(usize, output_cursor, source_offset - source_cursor) catch null;
        }

        fn projectSkillTokensForSubmit(
            alloc: std.mem.Allocator,
            raw_input: []const u8,
            expanded_text: []const u8,
            effective_text: []const u8,
            final_text: []const u8,
            pasted_blocks: []const paste_blocks.PastedBlock,
            skill_tokens: []const registered_entities.SkillTokenSpan,
            edits: []const image_attachments.InlineImageEdit,
            image_occurrences: []const ImageOccurrence,
        ) ![]registered_entities.SkillTokenSpan {
            if (skill_tokens.len == 0) return &.{};

            var projected: std.ArrayList(registered_entities.SkillTokenSpan) = .empty;
            errdefer projected.deinit(alloc);

            for (skill_tokens) |token| {
                if (token.name.len == 0 or token.path.len == 0) continue;
                const expanded = projectSpanThroughPasteExpansion(raw_input, pasted_blocks, .{
                    .start = token.raw_start,
                    .end = token.raw_end,
                }) orelse continue;
                const span = project_inline_span(expanded_text.len, expanded, edits) orelse continue;

                const final_span = projectSpanThroughSubmittedImages(
                    effective_text,
                    image_occurrences,
                    span,
                ) orelse continue;
                const marker = skillMarkerAt(
                    final_text,
                    final_span.start,
                    token.name,
                ) orelse continue;
                if (marker.end != final_span.end) continue;
                try projected.append(alloc, .{
                    .raw_start = final_span.start,
                    .raw_end = final_span.end,
                    .name = token.name,
                    .path = token.path,
                    .display_source = token.display_source,
                    .owns_trailing_separator = token.owns_trailing_separator,
                });
            }

            if (projected.items.len == 0) {
                projected.deinit(alloc);
                return &.{};
            }
            return try projected.toOwnedSlice(alloc);
        }

        fn projectSpanThroughPasteExpansion(
            raw_input: []const u8,
            pasted_blocks: []const paste_blocks.PastedBlock,
            span: Span,
        ) ?Span {
            if (span.start > span.end or span.end > raw_input.len) return null;
            const start = paste_blocks.projectOffsetThroughExpansion(raw_input, pasted_blocks, span.start) orelse return null;
            const end = paste_blocks.projectOffsetThroughExpansion(raw_input, pasted_blocks, span.end) orelse return null;
            if (end < start) return null;
            return .{ .start = start, .end = end };
        }

        fn project_inline_span(source_len: usize, span: Span, edits: []const image_attachments.InlineImageEdit) ?Span {
            const projected = image_attachments.project_inline_image_span(source_len, .{
                .raw_start = span.start,
                .raw_end = span.end,
            }, edits) orelse return null;
            return .{ .start = projected.raw_start, .end = projected.raw_end };
        }

        fn skillMarkerAt(text: []const u8, start: usize, name: []const u8) ?Span {
            if (start >= text.len or text[start] != '$') return null;
            const end = start + 1 + name.len;
            if (end > text.len) return null;
            if (!std.mem.eql(u8, text[start + 1 .. end], name)) return null;
            if (end < text.len and isSkillNameByte(text[end])) return null;
            return .{ .start = start, .end = end };
        }

        fn isSkillNameByte(byte: u8) bool {
            return (byte >= 'A' and byte <= 'Z') or
                (byte >= 'a' and byte <= 'z') or
                (byte >= '0' and byte <= '9') or
                byte == '_' or
                byte == '-';
        }
    };
}

test "inline image collision map keeps reserved stable IDs and final coordinates distinct" {
    const alloc = std.testing.allocator;
    const Rt = SubmitRuntime(struct {});
    const text = "literal [Image #9]\n[Image #9] $review [Image #10]";
    const first = "literal [Image #9]\n".len;
    const second = text.len - "[Image #10]".len;
    var occurrences = [_]Rt.ImageOccurrence{
        .{ .span = .{ .start = first, .end = first + "[Image #9]".len }, .attachment_index = 0, .source_id = 9 },
        .{ .span = .{ .start = second, .end = text.len }, .attachment_index = 1, .source_id = 10 },
    };
    const original_first = occurrences[0].span;
    const original_second = occurrences[1].span;
    var images = std.ArrayList(types.ImageAttachment).fromOwnedSlice(try types.dupeImageAttachmentSlice(alloc, &.{
        .{ .id = 9, .path = @constCast("first.png"), .media_type = @constCast("image/png") },
        .{ .id = 10, .path = @constCast("second.png"), .media_type = @constCast("image/png") },
    }));
    defer Rt.deinitOwnedImageList(alloc, &images);
    const result = try Rt.mapSubmittedImages(alloc, text, &images, &occurrences, 9);
    defer if (result.owned) alloc.free(result.text);
    try std.testing.expectEqualStrings("literal [Image #9]\n[Image #11] $review [Image #10]", result.text);
    try std.testing.expectEqual(@as(usize, 11), images.items[0].id);
    try std.testing.expectEqual(@as(usize, 10), images.items[1].id);
    try std.testing.expectEqualDeep(original_first, occurrences[0].span);
    try std.testing.expectEqualDeep(original_second, occurrences[1].span);
    for (occurrences, [_][]const u8{ "[Image #11]", "[Image #10]" }) |occurrence, expected| {
        const span = occurrence.submitted_span.?;
        try std.testing.expectEqualStrings(expected, result.text[span.start..span.end]);
    }
    const skill_start = std.mem.find(u8, text, "$review").?;
    const skill = Rt.projectSpanThroughSubmittedImages(text, &occurrences, .{ .start = skill_start, .end = skill_start + "$review".len }).?;
    try std.testing.expectEqualStrings("$review", result.text[skill.start..skill.end]);
}

test "pending submission phase methods keep hold ownership explicit" {
    const alloc = std.testing.allocator;
    var pending = PendingSubmission.init(try buildPendingPromptDraft(
        alloc,
        41,
        "use $review",
        &.{},
        &.{.{
            .raw_start = 4,
            .raw_end = 11,
            .name = "review",
            .path = "/tmp/review/SKILL.md",
        }},
    ));
    defer pending.deinit(alloc);

    try std.testing.expectEqual(PendingPhase.awaiting_frame, pending.phase);
    try std.testing.expect(pending.ownsTurnStartHold());
    try std.testing.expectError(error.InvalidPendingPhase, pending.markAdopted());

    try std.testing.expect(pending.markFrameCommitted());
    try std.testing.expectEqual(PendingPhase.awaiting_adoption, pending.phase);
    try std.testing.expect(pending.ownsTurnStartHold());
    try std.testing.expect(!pending.markFrameCommitted());

    try pending.markAdopted();
    try std.testing.expectEqual(PendingPhase.adopted, pending.phase);
    try std.testing.expect(pending.ownsTurnStartHold());
    try std.testing.expectError(error.InvalidPendingPhase, pending.markAdopted());

    try std.testing.expect(pending.markQueued());
    try std.testing.expectEqual(PendingPhase.queued, pending.phase);
    try std.testing.expect(!pending.ownsTurnStartHold());
    try std.testing.expect(!pending.markQueued());
    try std.testing.expectEqual(@as(u64, 41), pending.draft.turn_id);
    try std.testing.expectEqualStrings("use $review", pending.draft.prompt);
    try std.testing.expectEqual(@as(usize, 1), pending.draft.skill_display_spans.len);
}

test "a prompt parked for a hook check keeps its turn-start hold and cannot queue until adopted again" {
    const alloc = std.testing.allocator;
    var pending = PendingSubmission.init(try buildPendingPromptDraft(alloc, 42, "wait for the check", &.{}, &.{}));
    defer pending.deinit(alloc);

    try std.testing.expect(pending.markFrameCommitted());
    try pending.markAdopted();
    // The runtime parks an adopted prompt in this phase while a setting change waits for its hooks.
    pending.phase = .awaiting_hook_check;
    try std.testing.expect(pending.ownsTurnStartHold());
    try std.testing.expect(!pending.markQueued());
    try std.testing.expectError(error.InvalidPendingPhase, pending.markAdopted());

    // Released after the check is applied, it queues like any adopted prompt.
    pending.phase = .adopted;
    try std.testing.expect(pending.markQueued());
    try std.testing.expect(!pending.ownsTurnStartHold());
}

fn checkPendingDraftConstructionAllocationFailure(alloc: std.mem.Allocator) !void {
    const draft = try buildPendingPromptDraft(
        alloc,
        77,
        "hello $review",
        &.{.{
            .id = 5,
            .path = @constCast("/tmp/image.png"),
            .media_type = @constCast("image/png"),
        }},
        &.{.{
            .raw_start = 6,
            .raw_end = 13,
            .name = "review",
            .path = "/tmp/review/SKILL.md",
        }},
    );
    defer draft.deinit(alloc);
    try std.testing.expectEqual(@as(u64, 77), draft.turn_id);
    try std.testing.expectEqualStrings("hello $review", draft.prompt);
    try std.testing.expectEqual(@as(usize, 1), draft.images.len);
    try std.testing.expectEqual(@as(usize, 1), draft.skill_display_spans.len);
}

test "pending draft construction frees every partial allocation" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkPendingDraftConstructionAllocationFailure,
        .{},
    );
}

const CompactionAdmissionFake = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    main_agent: struct {
        submission: State = .{},
        worker: struct {
            busy: bool = false,
            queued: usize = 0,
            status: worker_runtime.ContextCompactionStatus = .idle,
            activity: compaction_activity.State = .{},
            released_holds: usize = 0,

            pub fn compactionActivitySnapshot(self: *@This()) compaction_activity.Snapshot {
                return self.activity.snapshot;
            }
            pub fn beginCompactionActivity(self: *@This(), origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
                return self.activity.begin(origin, turn_id, 0);
            }
            pub fn settleCompactionActivity(self: *@This(), id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
                self.activity.settle(id, feedback, 0);
            }
            fn rejectCompactionActivity(self: *@This(), outcome: compaction_activity.Outcome) void {
                const id = self.activity.begin(.manual, null, 0);
                self.activity.settle(id, .{ .outcome = outcome }, 0);
            }
            fn isProcessing(self: *@This()) bool {
                return self.busy;
            }
            pub fn queuedPromptCount(self: *@This()) usize {
                return self.queued;
            }
            pub fn contextCompactionStatus(self: *@This()) worker_runtime.ContextCompactionStatus {
                return self.status;
            }
            pub fn releaseTurnStartHold(self: *@This()) void {
                self.released_holds += 1;
            }
            fn clearQueuedPrompts(self: *@This(), _: std.mem.Allocator, _: []const types.ImageAttachment) void {
                self.queued = 0;
            }
        } = .{},
    } = .{},
    has_context: bool = true,
    readiness: enum { pending, current, rejected } = .pending,
    readiness_error: ?anyerror = null,
    enqueue_error: ?anyerror = null,
    credential_checks: usize = 0,
    enqueue_count: usize = 0,
    notice_error: bool = false,
    notice_count: usize = 0,
    notices: std.ArrayList(u8) = .empty,
    auth: struct {
        cancelled: usize = 0,
        pub fn cancelPromptCredentialRefresh(self: *@This()) void {
            self.cancelled += 1;
        }
    } = .{},
    shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},

    fn deinit(self: *CompactionAdmissionFake) void {
        SubmitRuntime(CompactionAdmissionFake).clear_context_compaction(self, self.agent(), "test_cleanup");
        self.notices.deinit(self.alloc);
    }
    fn hasContextToCompact(self: *CompactionAdmissionFake, _: anytype) bool {
        return self.has_context;
    }
    pub fn collectPendingPromptCredential(self: *CompactionAdmissionFake, _: anytype) !@TypeOf(self.readiness) {
        self.credential_checks += 1;
        if (self.readiness_error) |err| return err;
        return self.readiness;
    }
    pub fn enqueueContextCompaction(self: *CompactionAdmissionFake, _: anytype, id: compaction_activity.OperationId) !bool {
        if (self.enqueue_error) |err| return err;
        std.debug.assert(id == self.agent().submission.compaction_operation.?);
        self.agent().worker.activity.queued(id, 1, 10);
        self.enqueue_count += 1;
        return true;
    }
    pub fn writeDomainNotice(self: *CompactionAdmissionFake, notice: types.SemanticNotice, _: bool) !void {
        self.notice_count += 1;
        if (self.notice_error) return error.OutOfMemory;
        try self.notices.appendSlice(self.alloc, notice.body);
    }

    fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "manual compaction admission waits for authentication and enqueues once" {
    var app: CompactionAdmissionFake = .{};
    defer app.deinit();
    const Runtime = SubmitRuntime(CompactionAdmissionFake);
    try Runtime.request_context_compaction(&app, (&app).agent());
    const accepted = app.agent().worker.activity.snapshot;
    try Runtime.request_context_compaction(&app, (&app).agent());
    try std.testing.expectEqualDeep(accepted, app.agent().worker.activity.snapshot);
    try std.testing.expect(accepted.operation.?.phase == .preparing);
    try std.testing.expect(app.agent().submission.compaction_pending);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
    try std.testing.expectEqual(@as(usize, 0), app.enqueue_count);
    app.readiness = .current;
    Runtime.collect_context_compaction(&app, (&app).agent());
    Runtime.collect_context_compaction(&app, (&app).agent());
    try std.testing.expect(!app.agent().submission.compaction_pending);
    try std.testing.expectEqual(@as(usize, 1), app.enqueue_count);
    try std.testing.expectEqual(@as(usize, 0), app.auth.cancelled);
    try std.testing.expectEqual(accepted.operation.?.id, app.agent().worker.activity.snapshot.operation.?.id);
    try std.testing.expectEqual(@as(i64, 10), app.agent().worker.activity.snapshot.operation.?.started_at_ms);
    try std.testing.expectEqual(@as(?u64, 1), app.agent().worker.activity.snapshot.operation.?.turn_id);
}

test "manual compaction empty and busy admission does not prepare authentication" {
    for (0..4) |case| {
        var app: CompactionAdmissionFake = .{};
        defer app.deinit();
        switch (case) {
            0 => app.has_context = false,
            1 => app.agent().worker.busy = true,
            2 => app.agent().worker.queued = 1,
            3 => app.agent().worker.status = .queued,
            else => unreachable,
        }
        try SubmitRuntime(CompactionAdmissionFake).request_context_compaction(&app, (&app).agent());
        try std.testing.expect(!app.agent().submission.compaction_pending);
        try std.testing.expectEqual(@as(usize, 0), app.credential_checks);
        try std.testing.expectEqual(@as(usize, 0), app.enqueue_count);
        const feedback = app.agent().worker.activity.snapshot.operation.?.phase.terminal;
        try std.testing.expectEqual(if (case == 0) compaction_activity.Outcome.no_op else .busy, feedback.outcome);
    }
}

test "manual compaction rejected authentication cannot submit a draft later" {
    var app: CompactionAdmissionFake = .{ .readiness = .rejected };
    defer app.deinit();
    app.agent().submission.retry_after_auth = true;
    try SubmitRuntime(CompactionAdmissionFake).request_context_compaction(&app, (&app).agent());
    try std.testing.expect(!app.agent().submission.compaction_pending);
    try std.testing.expect(!app.agent().submission.retry_after_auth);
    app.readiness = .current;
    SubmitRuntime(CompactionAdmissionFake).collect_context_compaction(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.enqueue_count);
}

test "manual compaction admission errors stay local and release pending ownership" {
    for ([_]bool{ false, true }) |after_readiness| {
        var app: CompactionAdmissionFake = .{ .readiness = .current };
        defer app.deinit();
        if (after_readiness) app.enqueue_error = error.MissingApiKey else app.readiness_error = error.OutOfMemory;
        try SubmitRuntime(CompactionAdmissionFake).request_context_compaction(&app, (&app).agent());
        try std.testing.expect(!app.agent().submission.compaction_pending);
        try std.testing.expectEqual(@as(usize, 0), app.enqueue_count);
        try std.testing.expectEqual(@as(usize, 0), app.notices.items.len);
        const feedback = app.agent().worker.activity.snapshot.operation.?.phase.terminal;
        try std.testing.expectEqual(compaction_activity.Outcome.failed, feedback.outcome);
        try std.testing.expectEqual(if (after_readiness) @as(anyerror, error.MissingApiKey) else error.OutOfMemory, feedback.err.?);
    }
}

test "manual compaction queued work never produces a transcript notice" {
    var app: CompactionAdmissionFake = .{ .readiness = .current, .notice_error = true };
    defer app.deinit();
    try SubmitRuntime(CompactionAdmissionFake).request_context_compaction(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.enqueue_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expect(!app.agent().submission.compaction_pending);
    const accepted = app.agent().worker.activity.snapshot;
    try SubmitRuntime(CompactionAdmissionFake).request_context_compaction(&app, (&app).agent());
    try std.testing.expectEqualDeep(accepted, app.agent().worker.activity.snapshot);
    try std.testing.expectEqual(@as(usize, 1), app.enqueue_count);
}

test "manual compaction cancellation and transition clearing prevent late enqueue" {
    for (0..3) |boundary| {
        var app: CompactionAdmissionFake = .{};
        defer app.deinit();
        const Runtime = SubmitRuntime(CompactionAdmissionFake);
        try Runtime.request_context_compaction(&app, (&app).agent());
        switch (boundary) {
            0 => try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent())),
            1 => try std.testing.expectEqual(@as(usize, 0), Runtime.clearPendingSubmissionForSessionTransition(&app, (&app).agent())),
            2 => Runtime.clearPendingSubmission(&app, (&app).agent(), "shutdown"),
            else => unreachable,
        }
        Runtime.clearPendingSubmission(&app, (&app).agent(), "repeated_cleanup");
        app.readiness = .current;
        Runtime.collect_context_compaction(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 1), app.auth.cancelled);
        try std.testing.expectEqual(@as(usize, 0), app.enqueue_count);
        try std.testing.expectEqual(@as(usize, 0), app.agent().worker.released_holds);
        try std.testing.expectEqual(compaction_activity.Outcome.cancelled, app.agent().worker.activity.snapshot.operation.?.phase.terminal.outcome);
    }
}

const PendingLifecycleFake = struct {
    const CredentialReadiness = union(enum) { pending: wait.Name, current, rejected };

    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    /// The persistent prompt history: each prompt it recorded, owned by `alloc`.
    prompt_history: struct {
        accepted: std.ArrayList([]u8) = .empty,

        fn recordAccepted(self: *@This(), alloc: std.mem.Allocator, _: i64, _: []const u8, text: []const u8) enum { appended, warning } {
            const copy = alloc.dupe(u8, text) catch return .warning;
            self.accepted.append(alloc, copy) catch {
                alloc.free(copy);
                return .warning;
            };
            return .appended;
        }

        fn lastAppendError(_: *const @This()) ?anyerror {
            return null;
        }

        fn noteAppendWarningShown(_: *@This()) void {}

        fn deinit(self: *@This(), alloc: std.mem.Allocator) void {
            for (self.accepted.items) |text| alloc.free(text);
            self.accepted.deinit(alloc);
        }
    } = .{},
    main_agent: struct {
        submission: State = .{},
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        worker: struct {
            held: bool = true,
            release_count: usize = 0,
            queued_turn_id: ?u64 = null,
            queued_stale_shell_handles: bool = false,
            active_turn_id: u64 = 0,
            delete_count: usize = 0,
            cancel_count: usize = 0,
            log: FakeAcceptLog = .{},

            pub fn tryHoldTurnStart(self: *@This()) bool {
                if (self.held) return false;
                self.held = true;
                return true;
            }

            pub fn releaseTurnStartHold(self: *@This()) void {
                if (!self.held) return;
                self.held = false;
                self.release_count += 1;
            }

            pub fn queuedPromptCarriesStaleShellHandles(self: *@This(), turn_id: u64) bool {
                return self.queued_turn_id == turn_id and self.queued_stale_shell_handles;
            }

            pub fn removeQueuedPrompt(
                self: *@This(),
                _: std.mem.Allocator,
                turn_id: u64,
                _: []const types.ImageAttachment,
            ) bool {
                if (self.queued_turn_id == null or self.queued_turn_id.? != turn_id) return false;
                self.queued_turn_id = null;
                self.delete_count += 1;
                return true;
            }

            pub fn activeTurnId(self: *@This()) u64 {
                return self.active_turn_id;
            }

            pub fn requestCancel(self: *@This()) void {
                self.cancel_count += 1;
            }

            fn clearQueuedPrompts(self: *@This(), _: std.mem.Allocator, _: []const types.ImageAttachment) void {
                self.queued_turn_id = null;
            }

            pub fn acceptUserInput(self: *@This(), turn_id: u64, text: []const u8, images: []const types.ImageAttachment) ?u64 {
                return self.log.accept(turn_id, text, images);
            }

            pub fn withdrawAcceptedInput(self: *@This(), input_id: u64) void {
                self.log.records[input_id - 1].withdrawn += 1;
            }
        } = .{},
        session: struct {
            returned_stale_note_turn: ?u64 = null,

            pub fn returnStaleShellHandles(self: *@This(), turn_id: u64) void {
                self.returned_stale_note_turn = turn_id;
            }
        } = .{},
    } = .{},
    shell: struct {
        render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{},
        terminal_dimensions_invalid: bool = false,
    } = .{},
    adoption_failures_remaining: usize = 0,
    adoption_count: usize = 0,
    finalization_count: usize = 0,
    finalization_error: bool = false,
    notice_count: usize = 0,
    /// Whether an MCP reload still runs, and whether it is changing the host right now, so a prompt cannot close
    /// its gate.
    mcp_reload: PendingMcpReload = .current,
    mcp_reload_changing: bool = false,
    mcp_reload_checks: usize = 0,
    /// How many prompts closed the reload's gate for their turn.
    mcp_reload_held_past_turn: usize = 0,
    credential_checks: usize = 0,
    /// Whether the credential the app holds serves the agent's provider; a credential check chooses one that does.
    credential_holds: bool = true,
    /// The agent runs on a configured connection, whose passed check holds only on screen and only while the
    /// credential is its own connection's, as `app_auth_runtime.credentialCheckHolds` says.
    configured: bool = false,
    hook_gate: struct {
        pending: bool = false,

        fn isPending(self: *const @This()) bool {
            return self.pending;
        }
    } = .{},
    skill_refresh: enum { pending, current, failed } = .current,
    credential: CredentialReadiness = .current,
    token_pass: enum { pending, current } = .current,
    skill_refresh_checks: usize = 0,
    /// The refreshes a prompt asked for itself, and the one that ran while the
    /// prompt was written, which the next installed prompt takes.
    skill_refresh_requests: usize = 0,
    draft_skill_refresh: ?u64 = null,
    /// The awake clock `SubmitRuntime` reads for the skill refresh limit;
    /// null reads the real one.
    awake_now_ms: ?i64 = null,
    /// The wall clock the activity row's clock reads; null reads the real one.
    wall_now_ms: ?i64 = null,
    held_admissions: [8]HeldAdmission = undefined,
    held_admission_count: usize = 0,
    /// The held prompt, by its place in the flush, whose admission fails.
    held_admission_fails_at: ?usize = null,
    /// Prompts sent straight to the worker's queue.
    enqueued_prompt_count: usize = 0,
    last_notice: [256]u8 = undefined,
    last_notice_len: usize = 0,

    /// What the worker saw when a held prompt reached it.
    const HeldAdmission = struct {
        turn_id: u64,
        after_finalization: bool,
        hold_kept: bool,
    };

    fn deinit(self: *PendingLifecycleFake) void {
        _ = SubmitRuntime(PendingLifecycleFake).discardSubmissions(self, self.agent(), "test_deinit");
        self.agent().pending_images.deinit(self.alloc);
        self.prompt_history.deinit(self.alloc);
    }

    pub fn admitHeldPrompt(
        self: *PendingLifecycleFake,
        _: anytype,
        draft: *const PendingPromptDraft,
    ) !void {
        if (self.held_admission_fails_at == self.held_admission_count) return error.InjectedHeldAdmissionFailure;
        self.agent().worker.log.noteHanded(draft.input_id);
        self.held_admissions[self.held_admission_count] = .{
            .turn_id = draft.turn_id,
            .after_finalization = self.agent().worker.queued_turn_id != null,
            .hold_kept = self.agent().worker.held,
        };
        self.held_admission_count += 1;
    }

    fn enqueuePrompt(self: *PendingLifecycleFake, _: []const u8) !bool {
        self.enqueued_prompt_count += 1;
        return true;
    }

    pub fn subagentOnScreen(_: *const PendingLifecycleFake) bool {
        return false;
    }

    fn lastNotice(self: *const PendingLifecycleFake) []const u8 {
        return self.last_notice[0..self.last_notice_len];
    }

    pub fn adoptPendingUserPrompt(
        self: *PendingLifecycleFake,
        _: anytype,
        _: *const PendingPromptDraft,
    ) !void {
        if (self.adoption_failures_remaining > 0) {
            self.adoption_failures_remaining -= 1;
            return error.InjectedAdoptionFailure;
        }
        self.adoption_count += 1;
    }

    pub fn finalizePendingSubmission(
        self: *PendingLifecycleFake,
        _: anytype,
        draft: *const PendingPromptDraft,
    ) !void {
        self.finalization_count += 1;
        if (self.finalization_error) return error.InjectedFinalizationFailure;
        self.agent().worker.log.noteHanded(draft.input_id);
        self.agent().worker.queued_turn_id = draft.turn_id;
    }

    pub fn collectPendingPromptCredential(
        self: *PendingLifecycleFake,
        _: anytype,
    ) !CredentialReadiness {
        self.credential_checks += 1;
        // A check that passes chose a credential for the agent's own provider.
        if (self.credential == .current) self.credential_holds = true;
        return self.credential;
    }

    pub fn collectPendingTokenPass(self: *PendingLifecycleFake, _: anytype) @TypeOf(self.token_pass) {
        return self.token_pass;
    }

    pub fn waitingPromptCredentialHolds(self: *PendingLifecycleFake, _: anytype, view: submission_state.PromptView) bool {
        if (self.configured) return view == .on_screen and self.credential_holds;
        return self.credential_holds;
    }

    pub fn collectPendingSkillRefresh(
        self: *PendingLifecycleFake,
        pending: *PendingSubmission,
    ) !PendingSkillRefresh {
        self.skill_refresh_checks += 1;
        if (pending.skill_refresh_generation == null) {
            self.skill_refresh_requests += 1;
            pending.skill_refresh_generation = 1;
        }
        return switch (self.skill_refresh) {
            .pending => .pending,
            .current => .current,
            .failed => error.InjectedSkillRefreshFailure,
        };
    }

    pub fn collectPendingMcpReload(self: *PendingLifecycleFake) PendingMcpReload {
        self.mcp_reload_checks += 1;
        return self.mcp_reload;
    }

    fn holdMcpReloadPastTurn(self: *PendingLifecycleFake) bool {
        if (self.mcp_reload_changing) return false;
        self.mcp_reload_held_past_turn += 1;
        return true;
    }

    pub fn takeDraftSkillRefresh(self: *PendingLifecycleFake) ?u64 {
        defer self.draft_skill_refresh = null;
        return self.draft_skill_refresh;
    }

    pub fn awakeNowMs(self: *PendingLifecycleFake) i64 {
        return self.awake_now_ms orelse io_mod.awakeMilliTimestamp();
    }

    pub fn wallNowMs(self: *PendingLifecycleFake) i64 {
        return self.wall_now_ms orelse io_mod.milliTimestamp();
    }

    pub fn writeDomainNotice(
        self: *PendingLifecycleFake,
        notice: types.SemanticNotice,
        _: bool,
    ) !void {
        self.notice_count += 1;
        self.last_notice_len = @min(notice.body.len, self.last_notice.len);
        @memcpy(self.last_notice[0..self.last_notice_len], notice.body[0..self.last_notice_len]);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

/// The session log the fake worker's writer keeps: one record for each prompt `acceptUserInput` took, by id from
/// 1, and what became of it. `saves` off keeps none, as a session that saves no log.
const FakeAcceptLog = struct {
    const Record = struct {
        turn_id: u64,
        text_bytes: usize,
        images: usize,
        withdrawn: usize = 0,
        /// How many times the worker got the prompt with this id.
        handed: usize = 0,
    };

    saves: bool = true,
    records: [80]Record = undefined,
    len: usize = 0,

    fn accept(self: *FakeAcceptLog, turn_id: u64, text: []const u8, images: []const types.ImageAttachment) ?u64 {
        if (!self.saves) return null;
        self.records[self.len] = .{ .turn_id = turn_id, .text_bytes = text.len, .images = images.len };
        self.len += 1;
        return self.len;
    }

    fn noteHanded(self: *FakeAcceptLog, input_id: ?u64) void {
        const id = input_id orelse return;
        self.records[id - 1].handed += 1;
    }

    fn all(self: *const FakeAcceptLog) []const Record {
        return self.records[0..self.len];
    }

    /// The turn ids of the records that are neither withdrawn nor handed to the worker, in log order: what a
    /// resume gives back.
    fn open(self: *const FakeAcceptLog, buf: []u64) []const u64 {
        var count: usize = 0;
        for (self.all()) |record| {
            if (record.withdrawn > 0 or record.handed > 0) continue;
            buf[count] = record.turn_id;
            count += 1;
        }
        return buf[0..count];
    }
};

fn pendingLifecycleFake(alloc: std.mem.Allocator, turn_id: u64) !PendingLifecycleFake {
    return .{
        .alloc = alloc,
        .main_agent = .{ .submission = .{ .pending = PendingSubmission.init(try buildPendingPromptDraft(
            alloc,
            turn_id,
            "visible prompt",
            &.{},
            &.{},
        )) } },
    };
}

fn pendingLifecycleFakeWithSnapshot(
    alloc: std.mem.Allocator,
    turn_id: u64,
    snapshot_path: []const u8,
) !PendingLifecycleFake {
    return .{
        .alloc = alloc,
        .main_agent = .{ .submission = .{ .pending = PendingSubmission.init(try buildPendingPromptDraft(
            alloc,
            turn_id,
            "visible image prompt",
            &.{.{
                .id = 1,
                .path = @constCast("/tmp/original.png"),
                .media_type = @constCast("image/png"),
                .snapshot_path = @constCast(snapshot_path),
            }},
            &.{},
        )) } },
    };
}

fn writePendingSnapshotFixture(tmp: *std.testing.TmpDir, name: []const u8) ![]u8 {
    var file = try tmp.dir.createFile(std.testing.io, name, .{});
    defer file.close(std.testing.io);
    try file.writeStreamingAll(std.testing.io, "snapshot");
    return io_mod.dirRealpathAlloc(std.testing.allocator, tmp.dir, name);
}

fn expectPendingSnapshotMissing(path: []const u8) !void {
    try std.testing.expectError(
        error.FileNotFound,
        std.Io.Dir.openFileAbsolute(std.testing.io, path, .{}),
    );
}

test "post-commit adoption failure keeps one retryable owner and hold" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 501);
    defer app.deinit();
    app.adoption_failures_remaining = 1;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_adoption, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.adoption_count);
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);

    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
    try std.testing.expectEqual(@as(usize, 1), app.adoption_count);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);

    try std.testing.expectError(
        error.PendingTurnIdMismatch,
        Runtime.acceptPresentedPrompt(&app, (&app).agent(), 999),
    );
    try std.testing.expect(app.agent().submission.pending != null);
    try Runtime.acceptPresentedPrompt(&app, (&app).agent(), 501);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "a prompt sent while fx refuses the pane's size starts its turn without a frame" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 521);
    defer app.deinit();

    // A size fx takes waits for the frame that shows the prompt.
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_frame, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), app.adoption_count);

    // Below the rows the footer needs, no frame commits, so none is waited for.
    app.shell.terminal_dimensions_invalid = true;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.adoption_count);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "a hidden agent's prompt still waits for its own frame while the size is refused" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 522);
    defer app.deinit();
    app.shell.terminal_dimensions_invalid = true;

    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_frame, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), app.adoption_count);
}

test "pending submission waits for its skill catalog generation before queueing" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 502);
    defer app.deinit();
    app.skill_refresh = .pending;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);
    try std.testing.expectEqual(@as(?u64, 1), app.agent().submission.pending.?.skill_refresh_generation);

    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);

    app.skill_refresh = .current;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
}

test "pending submission goes with the current skill catalog when its refresh passes the limit" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(alloc, 503);
    defer app.deinit();
    app.skill_refresh = .pending;
    const started_ms: i64 = 1_000;
    app.awake_now_ms = started_ms;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(?i64, started_ms), app.agent().submission.pending.?.skill_refresh_wait_started_ms);
    try std.testing.expect(app.agent().worker.held);

    // One millisecond before the limit, the prompt still waits.
    app.awake_now_ms = started_ms + submission_state.skill_refresh_wait_ms - 1;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);

    // At the limit, the refresh still has not finished: the prompt goes.
    app.awake_now_ms = started_ms + submission_state.skill_refresh_wait_ms;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "[input] event=pending_prompt_skill_refresh_skipped turn_id=503 generation=1 waited_ms=5000 limit_ms=5000 reason=refresh_not_finished sent_with=current_catalog\n",
    ) != null);
}

test "a waiting prompt waits for the MCP reload that runs, names the wait, and its turn starts once the reload lands" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 504);
    defer app.deinit();
    app.mcp_reload = .pending;
    app.awake_now_ms = 1_000;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);
    const waiting = app.agent().submission.wait().?;
    try std.testing.expectEqual(wait.Name.loading_mcp_config, waiting.name);
    try std.testing.expectEqual(@as(?i64, 1_000), app.agent().submission.pending.?.mcp_reload_wait_started_ms);
    // The same wait on the next tick keeps its start, so its seconds go on.
    app.awake_now_ms = 2_000;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(waiting, app.agent().submission.wait().?);

    // The reload lands before the limit: the turn starts with its servers, and nothing is said.
    app.mcp_reload = .current;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_reload_held_past_turn);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

test "a prompt that waits for an MCP reload goes with the servers fx has at the limit, with no notice, and waits while the reload changes them" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(tmp_path);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ tmp_path, "trace.log" });
    defer alloc.free(trace_path);
    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTest(alloc, trace_path);

    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(alloc, 505);
    defer app.deinit();
    app.mcp_reload = .pending;
    const started_ms: i64 = 1_000;
    app.awake_now_ms = started_ms;
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(?i64, started_ms), app.agent().submission.pending.?.mcp_reload_wait_started_ms);

    // One millisecond before the limit, the prompt still waits.
    app.awake_now_ms = started_ms + submission_state.mcp_reload_wait_ms - 1;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_reload_held_past_turn);

    // At the limit the reload is changing the host right then: the prompt waits for that, and says nothing.
    app.awake_now_ms = started_ms + submission_state.mcp_reload_wait_ms;
    app.mcp_reload_changing = true;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expectEqual(wait.Name.loading_mcp_config, app.agent().submission.wait().?.name);

    // Then it still reads a busy pin: the prompt closes the gate for its turn and goes. The routine fallback
    // writes no notice; the trace line below keeps the record.
    app.mcp_reload_changing = false;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), app.mcp_reload_held_past_turn);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);

    debug_trace.shutdown();
    var trace_file = try std.Io.Dir.openFileAbsolute(std.testing.io, trace_path, .{});
    defer trace_file.close(std.testing.io);
    const trace = try io_mod.readFileToEnd(alloc, &trace_file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expect(std.mem.find(
        u8,
        trace,
        "[input] event=pending_prompt_mcp_reload_skipped turn_id=505 waited_ms=5000 limit_ms=5000 reason=reload_not_finished sent_with=current_servers\n",
    ) != null);
}

test "a prompt that waited its limit for its skill refresh does not wait for the MCP reload again" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 507);
    defer app.deinit();
    // The same busy pins hold both: the skill refresh and the MCP reload.
    app.skill_refresh = .pending;
    app.mcp_reload = .pending;
    const started_ms: i64 = 1_000;
    app.awake_now_ms = started_ms;
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(wait.Name.loading_skills, app.agent().submission.wait().?.name);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_reload_checks);

    // At the limit the skill refresh is skipped, and the MCP wait counts from the same start, so the prompt goes now.
    app.awake_now_ms = started_ms + submission_state.skill_refresh_wait_ms;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(?i64, started_ms), app.agent().submission.pending.?.mcp_reload_wait_started_ms);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), app.mcp_reload_held_past_turn);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

test "Ctrl+C while a prompt waits for an MCP reload withdraws the prompt and leaves the reload to land" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 506);
    defer app.deinit();
    app.mcp_reload = .pending;
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(wait.Name.loading_mcp_config, app.agent().submission.wait().?.name);
    const checks = app.mcp_reload_checks;

    // Ctrl+C cancels a waiting prompt this way, as during Loading skills. Esc does not, there as here.
    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
    // No turn starts, and the gate is left as it was, so the reload changes the host while no turn runs.
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), app.mcp_reload_held_past_turn);
    try std.testing.expectEqual(checks, app.mcp_reload_checks);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

test "post-ack finalization failure leaves notice and consumes pending owner" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 777);
    defer app.deinit();
    app.finalization_error = true;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
    try std.testing.expectEqual(@as(usize, 1), app.adoption_count);
    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
}

test "Ctrl+C cancels pending ownership from every pre-worker phase" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);

    var awaiting_frame = try pendingLifecycleFake(std.testing.allocator, 801);
    defer awaiting_frame.deinit();
    try std.testing.expect(Runtime.cancelPendingSubmission(&awaiting_frame, (&awaiting_frame).agent()));
    try std.testing.expect(awaiting_frame.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), awaiting_frame.agent().worker.release_count);

    var awaiting_adoption = try pendingLifecycleFake(std.testing.allocator, 802);
    defer awaiting_adoption.deinit();
    awaiting_adoption.adoption_failures_remaining = 1;
    Runtime.noteCommittedFrame(&awaiting_adoption, (&awaiting_adoption).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_adoption, awaiting_adoption.agent().submission.pending.?.phase);
    try std.testing.expect(Runtime.cancelPendingSubmission(&awaiting_adoption, (&awaiting_adoption).agent()));
    try std.testing.expect(awaiting_adoption.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), awaiting_adoption.agent().worker.release_count);
    try std.testing.expect(awaiting_adoption.shell.render_requests.hasReason(.transcript));
    try std.testing.expect(awaiting_adoption.shell.render_requests.hasReason(.footer));

    var adopted = try pendingLifecycleFake(std.testing.allocator, 803);
    defer adopted.deinit();
    Runtime.noteCommittedFrame(&adopted, (&adopted).agent());
    try std.testing.expectEqual(PendingPhase.adopted, adopted.agent().submission.pending.?.phase);
    try std.testing.expect(Runtime.cancelPendingSubmission(&adopted, (&adopted).agent()));
    try std.testing.expect(adopted.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), adopted.agent().worker.release_count);

    var queued = try pendingLifecycleFake(std.testing.allocator, 804);
    defer queued.deinit();
    Runtime.noteCommittedFrame(&queued, (&queued).agent());
    Runtime.collectPendingSubmissionFacts(&queued, (&queued).agent());
    try std.testing.expectEqual(PendingPhase.queued, queued.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(?u64, 804), queued.agent().worker.queued_turn_id);
    try std.testing.expect(Runtime.cancelPendingSubmission(&queued, (&queued).agent()));
    try std.testing.expect(queued.agent().submission.pending == null);
    try std.testing.expectEqual(@as(?u64, null), queued.agent().worker.queued_turn_id);
    try std.testing.expectEqual(@as(usize, 1), queued.agent().worker.delete_count);
    try std.testing.expectEqual(@as(usize, 1), queued.agent().worker.release_count);
}

test "a session change counts the prompts it dropped that the worker never had" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);

    var awaiting_frame = try pendingLifecycleFake(std.testing.allocator, 811);
    defer awaiting_frame.deinit();
    try std.testing.expectEqual(@as(usize, 1), Runtime.clearPendingSubmissionForSessionTransition(&awaiting_frame, (&awaiting_frame).agent()));
    try std.testing.expect(awaiting_frame.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), awaiting_frame.agent().worker.release_count);

    var adopted = try pendingLifecycleFake(std.testing.allocator, 812);
    defer adopted.deinit();
    Runtime.noteCommittedFrame(&adopted, (&adopted).agent());
    try std.testing.expectEqual(PendingPhase.adopted, adopted.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), Runtime.clearPendingSubmissionForSessionTransition(&adopted, (&adopted).agent()));
    try std.testing.expect(adopted.agent().submission.pending == null);

    // The prompts held behind the waiting one go with it, and the count says so.
    var with_held = try pendingLifecycleFake(std.testing.allocator, 814);
    defer with_held.deinit();
    Runtime.noteCommittedFrame(&with_held, (&with_held).agent());
    _ = try holdPrompt(&with_held, "second");
    _ = try holdPrompt(&with_held, "third");
    try std.testing.expectEqual(@as(usize, 3), Runtime.clearPendingSubmissionForSessionTransition(&with_held, (&with_held).agent()));
    try std.testing.expect(with_held.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), with_held.agent().submission.held.items.len);
    try std.testing.expectEqual(@as(usize, 1), with_held.agent().worker.release_count);
    try std.testing.expectEqual(@as(usize, 0), with_held.held_admission_count);

    // The worker has a queued prompt, and the session it leaves keeps it.
    var queued = try pendingLifecycleFake(std.testing.allocator, 813);
    defer queued.deinit();
    Runtime.noteCommittedFrame(&queued, (&queued).agent());
    Runtime.collectPendingSubmissionFacts(&queued, (&queued).agent());
    try std.testing.expectEqual(PendingPhase.queued, queued.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), Runtime.clearPendingSubmissionForSessionTransition(&queued, (&queued).agent()));
    try std.testing.expect(queued.agent().submission.pending == null);

    var none: PendingLifecycleFake = .{ .alloc = std.testing.allocator };
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), Runtime.clearPendingSubmissionForSessionTransition(&none, (&none).agent()));
}

test "dropping the submissions at exit counts the prompts the worker never had" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    const alloc = std.testing.allocator;

    var single = try pendingLifecycleFake(alloc, 661);
    defer single.deinit();
    try std.testing.expectEqual(@as(usize, 1), Runtime.discardSubmissions(&single, (&single).agent(), "shutdown"));
    try std.testing.expect(single.agent().submission.pending == null);

    var with_held = try pendingLifecycleFake(alloc, 662);
    defer with_held.deinit();
    _ = try holdPrompt(&with_held, "second");
    _ = try holdPrompt(&with_held, "third");
    try std.testing.expectEqual(@as(usize, 3), Runtime.discardSubmissions(&with_held, (&with_held).agent(), "shutdown"));
    try std.testing.expect(with_held.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), with_held.agent().submission.held.items.len);

    // A queued prompt is the worker's, which keeps it.
    var queued = try pendingLifecycleFake(alloc, 663);
    defer queued.deinit();
    Runtime.noteCommittedFrame(&queued, (&queued).agent());
    Runtime.collectPendingSubmissionFacts(&queued, (&queued).agent());
    try std.testing.expectEqual(PendingPhase.queued, queued.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), Runtime.discardSubmissions(&queued, (&queued).agent(), "shutdown"));

    var none: PendingLifecycleFake = .{ .alloc = alloc };
    defer none.deinit();
    try std.testing.expectEqual(@as(usize, 0), Runtime.discardSubmissions(&none, (&none).agent(), "shutdown"));
}

/// Sends `text` as a prompt while the fake's prompt waits, and returns the turn id of the draft held behind it.
fn holdPrompt(app: *PendingLifecycleFake, text: []const u8) !u64 {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    try std.testing.expectEqual(Runtime.PromptAdmission.held, try Runtime.enqueuePromptForSubmit(app, app.agent(), text, &.{}, false));
    const held = app.agent().submission.held.items;
    try std.testing.expectEqualStrings(text, held[held.len - 1].prompt);
    return held[held.len - 1].turn_id;
}

test "prompts held behind a waiting prompt reach the worker after it, in order, before its turn can start" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 601);
    defer app.deinit();
    const second = try holdPrompt(&app, "second");
    const third = try holdPrompt(&app, "third");
    try std.testing.expectEqual(@as(usize, 2), app.agent().submission.held.items.len);
    try std.testing.expectEqualStrings("visible prompt", app.agent().submission.pending.?.draft.prompt);

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
    try std.testing.expectEqual(@as(usize, 2), app.held_admission_count);
    try std.testing.expectEqual(second, app.held_admissions[0].turn_id);
    try std.testing.expectEqual(third, app.held_admissions[1].turn_id);
    for (app.held_admissions[0..app.held_admission_count]) |admission| {
        // `tests/tla/submit_gate/SubmitGate.tla` InOrder: after the waiting prompt, and before the turn can start.
        try std.testing.expect(admission.after_finalization);
        try std.testing.expect(admission.hold_kept);
    }
    try std.testing.expect(!app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

test "held prompts that the worker refuses are counted in a notice and freed" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 602);
    defer app.deinit();
    const second = try holdPrompt(&app, "second");
    _ = try holdPrompt(&app, "third");
    _ = try holdPrompt(&app, "fourth");
    app.held_admission_fails_at = 1;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.held_admission_count);
    try std.testing.expectEqual(second, app.held_admissions[0].turn_id);
    try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("2 queued prompts were not sent (InjectedHeldAdmissionFailure).", app.lastNotice());
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "the prompt history keeps only the held prompts the worker took" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 603);
    defer app.deinit();
    _ = try holdPrompt(&app, "second");
    _ = try holdPrompt(&app, "third");
    _ = try holdPrompt(&app, "fourth");
    app.held_admission_fails_at = 1;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    const accepted = app.prompt_history.accepted.items;
    try std.testing.expectEqual(@as(usize, 2), accepted.len);
    try std.testing.expectEqualStrings("visible prompt", accepted[0]);
    try std.testing.expectEqualStrings("second", accepted[1]);
}

test "a waiting prompt the worker refuses stays out of the prompt history" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 604);
    defer app.deinit();
    app.finalization_error = true;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.finalization_count);
    try std.testing.expectEqual(@as(usize, 0), app.prompt_history.accepted.items.len);
}

test "Ctrl+C on a waiting prompt puts the first prompt held behind it in its place, with the turn-start hold" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 611);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    const second = try holdPrompt(&app, "second");
    const third = try holdPrompt(&app, "third");

    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));

    const promoted = app.agent().submission.pending.?;
    try std.testing.expectEqual(second, promoted.draft.turn_id);
    try std.testing.expectEqualStrings("second", promoted.draft.prompt);
    try std.testing.expectEqual(PendingPhase.awaiting_frame, promoted.phase);
    try std.testing.expectEqual(@as(usize, 1), app.agent().submission.held.items.len);
    try std.testing.expectEqual(third, app.agent().submission.held.items[0].turn_id);
    // The hold moved to the promoted prompt: it was never let go and taken again.
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.release_count);
    // It waits to start from now, as a prompt sent from idle does.
    try std.testing.expectEqual(wait.Name.starting_turn, app.agent().submission.wait().?.name);

    // The promoted prompt goes on as any waiting prompt does.
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(second, app.agent().worker.queued_turn_id.?);
    try std.testing.expectEqual(@as(usize, 1), app.held_admission_count);
    try std.testing.expectEqual(third, app.held_admissions[0].turn_id);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "a prompt sent after its skill refresh ran while it was written waits on that refresh and asks for none" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator, .draft_skill_refresh = 9 };
    defer app.deinit();
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PendingInstall.installed, try Runtime.installPendingSubmission(&app, (&app).agent(), "written first", &.{}, false));
    try std.testing.expectEqual(@as(?u64, 9), app.agent().submission.pending.?.skill_refresh_generation);
    try std.testing.expectEqual(@as(?u64, null), app.draft_skill_refresh);

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.skill_refresh_checks);
    try std.testing.expectEqual(@as(usize, 0), app.skill_refresh_requests);
}

test "a prompt sent with no skill refresh from its writing asks for one of its own" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PendingInstall.installed, try Runtime.installPendingSubmission(&app, (&app).agent(), "pasted and sent", &.{}, false));
    try std.testing.expectEqual(@as(?u64, null), app.agent().submission.pending.?.skill_refresh_generation);

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.skill_refresh_requests);
}

test "a waiting prompt's row counts from its Enter through fx's own setup and a hook check, and holds still only while the person signs in" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator, .wall_now_ms = 10_000 };
    defer app.deinit();
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PendingInstall.installed, try Runtime.installPendingSubmission(&app, (&app).agent(), "count from here", &.{}, false));
    const turn_id = app.agent().submission.pending.?.draft.turn_id;
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 10_000 } }, app.agent().submission.row());
    app.wall_now_ms = 10_200;
    Runtime.noteCommittedFrame(&app, (&app).agent());

    // fx's own setup, each step on a later tick: none of them moves the clock's start.
    const steps = [_]struct { credential: PendingLifecycleFake.CredentialReadiness, token_pass: @TypeOf(app.token_pass), skill_refresh: @TypeOf(app.skill_refresh) }{
        .{ .credential = .{ .pending = .reading_keychain }, .token_pass = .current, .skill_refresh = .current },
        .{ .credential = .{ .pending = .refreshing_sign_in }, .token_pass = .current, .skill_refresh = .current },
        .{ .credential = .current, .token_pass = .pending, .skill_refresh = .current },
        .{ .credential = .current, .token_pass = .current, .skill_refresh = .pending },
    };
    for (steps, 1..) |step, tick| {
        app.wall_now_ms = 10_000 + @as(i64, @intCast(tick)) * 1_000;
        app.credential = step.credential;
        app.token_pass = step.token_pass;
        app.skill_refresh = step.skill_refresh;
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
        try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 10_000 } }, app.agent().submission.row());
    }

    // A hook check shows its own line, and its time counts: it is fx's work, not the person's.
    app.skill_refresh = .current;
    app.hook_gate.pending = true;
    app.wall_now_ms = 15_000;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_hook_check, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(submission_state.PromptRow.own_state, app.agent().submission.row());
    app.hook_gate.pending = false;
    app.wall_now_ms = 18_000;
    // The credential no longer holds, so the check runs again and renews the sign-in.
    app.credential_holds = false;
    app.credential = .{ .pending = .refreshing_sign_in };
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 10_000 } }, app.agent().submission.row());

    // The person signs in for 10 s: the row shows the sign-in, and that time is left out.
    app.credential = .rejected;
    app.wall_now_ms = 19_000;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_auth, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(submission_state.PromptRow.own_state, app.agent().submission.row());
    app.wall_now_ms = 25_000;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    app.wall_now_ms = 29_000;
    app.credential = .current;
    try std.testing.expect(Runtime.resumePendingPromptAfterAuth(&app, (&app).agent(), "auth_completion"));
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 20_000 } }, app.agent().submission.row());

    // Queued for the worker, the same clock goes on, and the turn of this prompt takes it.
    app.wall_now_ms = 30_000;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 20_000 } }, app.agent().submission.row());
    const clock = app.agent().submission.pending.?.clock;
    try std.testing.expectEqual(@as(i64, 20_000), turn_clock.turnStartMs(clock, turn_id, 31_000));
    // Another turn never takes it.
    try std.testing.expectEqual(@as(i64, 31_000), turn_clock.turnStartMs(clock, turn_id + 1, 31_000));
}

test "a held prompt that takes the waiting place starts a clock of its own" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator, .wall_now_ms = 1_000 };
    defer app.deinit();
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PendingInstall.installed, try Runtime.installPendingSubmission(&app, (&app).agent(), "first", &.{}, false));
    app.wall_now_ms = 2_000;
    try std.testing.expectEqual(Runtime.PendingInstall.held, try Runtime.installPendingSubmission(&app, (&app).agent(), "second", &.{}, false));
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 1_000 } }, app.agent().submission.row());

    // The first prompt leaves before the worker took it, and the held one takes its place later.
    app.wall_now_ms = 7_000;
    Runtime.clearPendingSubmission(&app, (&app).agent(), "test_withdrawn");
    try std.testing.expectEqualStrings("second", app.agent().submission.pending.?.draft.prompt);
    try std.testing.expectEqual(submission_state.PromptRow{ .clock = .{ .started_ms = 7_000 } }, app.agent().submission.row());
}

test "a waiting prompt notes the setup step it waits for, and each step's wait starts when it begins" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PendingInstall.installed, try Runtime.installPendingSubmission(&app, (&app).agent(), "wait for it", &.{}, false));
    const installed = app.agent().submission.wait().?;
    try std.testing.expectEqual(wait.Name.starting_turn, installed.name);
    try std.testing.expect(installed.started_ms > 0);

    // The frame and the adoption are part of starting.
    Runtime.noteCommittedFrame(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(installed, app.agent().submission.wait().?);

    const steps = [_]struct { credential: PendingLifecycleFake.CredentialReadiness, token_pass: @TypeOf(app.token_pass), skill_refresh: @TypeOf(app.skill_refresh), expected: wait.Name }{
        .{ .credential = .{ .pending = .reading_keychain }, .token_pass = .current, .skill_refresh = .current, .expected = .reading_keychain },
        .{ .credential = .{ .pending = .refreshing_sign_in }, .token_pass = .current, .skill_refresh = .current, .expected = .refreshing_sign_in },
        .{ .credential = .{ .pending = .switching_provider }, .token_pass = .current, .skill_refresh = .current, .expected = .switching_provider },
        .{ .credential = .current, .token_pass = .pending, .skill_refresh = .current, .expected = .checking_token_pass },
        .{ .credential = .current, .token_pass = .current, .skill_refresh = .pending, .expected = .loading_skills },
    };
    var previous = installed;
    for (steps) |step| {
        app.credential = step.credential;
        app.token_pass = step.token_pass;
        app.skill_refresh = step.skill_refresh;
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
        const current = app.agent().submission.wait().?;
        try std.testing.expectEqual(step.expected, current.name);
        try std.testing.expect(current.started_ms >= previous.started_ms);
        // The same wait on the next tick keeps its start, so its seconds go on.
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expectEqual(current, app.agent().submission.wait().?);
        previous = current;
    }

    // Queued, the prompt waits for the worker to start its turn.
    app.skill_refresh = .current;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(wait.Name.starting_turn, app.agent().submission.wait().?.name);
    try std.testing.expect(app.agent().submission.wait().?.started_ms >= previous.started_ms);
}

test "a hidden prompt names the same waits as one on screen, and keeps its wait while its check waits for its screen" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 653);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    app.token_pass = .pending;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expect(app.agent().submission.pending.?.credential_admitted);

    // Off screen, each step it can take names its wait as it does on screen.
    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(wait.Name.checking_token_pass, app.agent().submission.wait().?.name);
    app.token_pass = .current;
    app.skill_refresh = .pending;
    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    const loading = app.agent().submission.wait().?;
    try std.testing.expectEqual(wait.Name.loading_skills, loading.name);

    // A configured check holds only on screen. Leaving the screen clears it, and the prompt keeps the wait it
    // had, with its start, so its row names it at once when it shows again.
    app.configured = true;
    Runtime.noteLeftScreen(&app, (&app).agent());
    try std.testing.expect(!app.agent().submission.pending.?.credential_admitted);
    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(loading, app.agent().submission.wait().?);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);

    // On screen the check runs again, and the same wait goes on from its start.
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
    try std.testing.expectEqual(loading, app.agent().submission.wait().?);

    // Off screen again, with a check that holds there, the prompt goes to the worker and waits for its turn.
    app.configured = false;
    app.skill_refresh = .current;
    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(wait.Name.starting_turn, app.agent().submission.wait().?.name);
}

test "a prompt held for a sign-in publishes no wait, since the sign-in shows its own state" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 652);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    app.credential = .{ .pending = .refreshing_sign_in };
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(wait.Name.refreshing_sign_in, app.agent().submission.wait().?.name);

    app.credential = .rejected;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_auth, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(?wait.Wait, null), app.agent().submission.wait());

    // Once the sign-in lets it go on, its next wait starts then, not at the first refresh.
    app.credential = .{ .pending = .refreshing_sign_in };
    try std.testing.expect(Runtime.resumePendingPromptAfterAuth(&app, (&app).agent(), "auth_completion"));
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(wait.Name.refreshing_sign_in, app.agent().submission.wait().?.name);
}

test "cancelling the sign-in a waiting prompt needs drops it and the prompts held behind it, and says how many" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    const cases = [_]struct { held: []const []const u8, notice: []const u8 }{
        .{ .held = &.{}, .notice = "Your last prompt had not started, so it was not sent." },
        .{ .held = &.{ "second", "third" }, .notice = "Your last 3 prompts had not started, so they were not sent." },
    };
    for (cases) |case| {
        var app = try pendingLifecycleFake(std.testing.allocator, 631);
        defer app.deinit();
        Runtime.noteCommittedFrame(&app, (&app).agent());
        app.agent().submission.pending.?.phase = .awaiting_auth;
        Runtime.requestPromptRetryAfterAuth(app.agent());
        for (case.held) |text| _ = try holdPrompt(&app, text);

        Runtime.cancelPromptRetryAfterAuth(&app, (&app).agent());

        // No held prompt takes the waiting one's place, so none asks for the cancelled sign-in again.
        try std.testing.expect(app.agent().submission.pending == null);
        try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
        try std.testing.expect(!app.agent().submission.retry_after_auth);
        try std.testing.expectEqual(@as(usize, 1), app.notice_count);
        try std.testing.expectEqualStrings(case.notice, app.lastNotice());
        try std.testing.expect(!app.agent().worker.held);
        try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
    }
}

test "a waiting prompt that fails to queue puts the first prompt held behind it in its place" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 621);
    defer app.deinit();
    const second = try holdPrompt(&app, "second");
    app.finalization_error = true;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(second, app.agent().submission.pending.?.draft.turn_id);
    try std.testing.expectEqual(PendingPhase.awaiting_frame, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
    try std.testing.expect(app.agent().worker.held);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.release_count);

    app.finalization_error = false;
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(second, app.agent().worker.queued_turn_id.?);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "/sandbox setup while the waiting prompt is queued sends its prompt to the worker behind it" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 641);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);

    try Runtime.submitUserPrompt(&app, "Help me choose where fx runs remote shell commands.");

    try std.testing.expectEqual(@as(usize, 1), app.enqueued_prompt_count);
    try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
    try std.testing.expectEqual(@as(u64, 641), app.agent().submission.pending.?.draft.turn_id);
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
}

/// A fake whose prompt has its frame and waits for a sign-in, with the retry the sign-in owes it.
fn promptAwaitingSignIn(turn_id: u64) !PendingLifecycleFake {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, turn_id);
    Runtime.noteCommittedFrame(&app, (&app).agent());
    app.agent().submission.pending.?.phase = .awaiting_auth;
    Runtime.requestPromptRetryAfterAuth(app.agent());
    return app;
}

test "a prompt that waited for a sign-in takes its retry with it when Ctrl+C, a session change, a close, or a failure clears it" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);

    var cancelled = try promptAwaitingSignIn(651);
    defer cancelled.deinit();
    try std.testing.expect(Runtime.cancelPendingSubmission(&cancelled, (&cancelled).agent()));
    try std.testing.expect(!cancelled.agent().submission.retry_after_auth);

    var switched = try promptAwaitingSignIn(652);
    defer switched.deinit();
    try std.testing.expectEqual(@as(usize, 1), Runtime.clearPendingSubmissionForSessionTransition(&switched, (&switched).agent()));
    try std.testing.expect(!switched.agent().submission.retry_after_auth);

    var closed = try promptAwaitingSignIn(653);
    defer closed.deinit();
    try std.testing.expectEqual(@as(usize, 1), Runtime.discardSubmissions(&closed, (&closed).agent(), "agent_closed"));
    try std.testing.expect(!closed.agent().submission.retry_after_auth);

    var failed = try promptAwaitingSignIn(654);
    defer failed.deinit();
    Runtime.clearPendingSubmission(&failed, (&failed).agent(), "finalization_failure");
    try std.testing.expect(!failed.agent().submission.retry_after_auth);
}

test "a held prompt that takes the place of one that waited for a sign-in does not take its retry" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptAwaitingSignIn(661);
    defer app.deinit();
    const second = try holdPrompt(&app, "second");

    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));

    // The promoted prompt starts over, so a sign-in it needs asks again at its own credential check.
    try std.testing.expectEqual(second, app.agent().submission.pending.?.draft.turn_id);
    try std.testing.expectEqual(PendingPhase.awaiting_frame, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().submission.retry_after_auth);
}

test "a queued prompt that leaves keeps a sign-in retry, which is the composer's" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 671);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    // A prompt sent behind the queued one was refused for its credential and stays in the composer.
    Runtime.requestPromptRetryAfterAuth(app.agent());

    try Runtime.acceptPresentedPrompt(&app, (&app).agent(), 671);

    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expect(app.agent().submission.retry_after_auth);
}

test "a session change forgets a sign-in retry when no prompt waits or the waiting prompt is queued" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);

    var none = try pendingLifecycleFake(std.testing.allocator, 681);
    defer none.deinit();
    Runtime.clearPendingSubmission(&none, (&none).agent(), "test_setup");
    Runtime.requestPromptRetryAfterAuth(none.agent());
    try std.testing.expectEqual(@as(usize, 0), Runtime.clearPendingSubmissionForSessionTransition(&none, (&none).agent()));
    try std.testing.expect(!none.agent().submission.retry_after_auth);

    var queued = try pendingLifecycleFake(std.testing.allocator, 682);
    defer queued.deinit();
    Runtime.noteCommittedFrame(&queued, (&queued).agent());
    Runtime.collectPendingSubmissionFacts(&queued, (&queued).agent());
    try std.testing.expectEqual(PendingPhase.queued, queued.agent().submission.pending.?.phase);
    Runtime.requestPromptRetryAfterAuth(queued.agent());
    try std.testing.expectEqual(@as(usize, 0), Runtime.clearPendingSubmissionForSessionTransition(&queued, (&queued).agent()));
    try std.testing.expect(!queued.agent().submission.retry_after_auth);
}

test "cancelling a waiting compaction forgets its sign-in retry" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 683);
    defer app.deinit();
    app.agent().submission.compaction_pending = true;
    Runtime.requestPromptRetryAfterAuth(app.agent());

    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));

    try std.testing.expect(!app.agent().submission.compaction_pending);
    try std.testing.expect(!app.agent().submission.retry_after_auth);
}

test "past the held prompt cap, /sandbox setup writes one notice that says why and how to try again" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 633);
    defer app.deinit();
    for (0..submission_state.held_prompt_cap) |_| _ = try holdPrompt(&app, "held");

    // The command cleared the composer, so its prompt does not stay there.
    try Runtime.submitUserPrompt(&app, "Help me choose where fx runs remote shell commands.");
    try std.testing.expectEqual(submission_state.held_prompt_cap, app.agent().submission.held.items.len);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("64 prompts already wait behind one that has not started, so this one was not sent. Run the command again to retry.", app.lastNotice());
}

test "past the held prompt cap a prompt stays in the composer with a notice that says why" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 631);
    defer app.deinit();
    for (0..submission_state.held_prompt_cap) |_| _ = try holdPrompt(&app, "held");

    const admission = try Runtime.enqueuePromptForSubmit(&app, (&app).agent(), "one too many", &.{}, false);
    try std.testing.expectEqual(Runtime.PromptAdmission.held_list_full, admission);
    try std.testing.expectEqual(submission_state.held_prompt_cap, app.agent().submission.held.items.len);
    // Enter keeps the text in the composer and says why.
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expect(try Runtime.composerKeepsPrompt(&app, admission));
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("64 prompts already wait behind one that has not started, so this one stays in the composer.", app.lastNotice());
}

test "a held prompt's image snapshots go to the worker with it, and are deleted when it is dropped" {
    const alloc = std.testing.allocator;
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const sent_path = try writePendingSnapshotFixture(&tmp, "held-sent.bin");
    defer alloc.free(sent_path);
    var sent = try pendingLifecycleFake(alloc, 641);
    defer sent.deinit();
    try sent.agent().pending_images.append(alloc, .{ .id = 2, .path = @constCast("/tmp/held.png"), .media_type = @constCast("image/png"), .snapshot_path = sent_path });
    _ = try holdPrompt(&sent, "[Image #2]");
    sent.agent().pending_images.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 1), sent.agent().submission.held.items[0].images.len);
    Runtime.noteCommittedFrame(&sent, (&sent).agent());
    Runtime.collectPendingSubmissionFacts(&sent, (&sent).agent());
    try std.testing.expectEqual(@as(usize, 1), sent.held_admission_count);
    var kept = try std.Io.Dir.openFileAbsolute(std.testing.io, sent_path, .{});
    kept.close(std.testing.io);

    const dropped_path = try writePendingSnapshotFixture(&tmp, "held-dropped.bin");
    defer alloc.free(dropped_path);
    var dropped = try pendingLifecycleFake(alloc, 642);
    defer dropped.deinit();
    try dropped.agent().pending_images.append(alloc, .{ .id = 2, .path = @constCast("/tmp/held.png"), .media_type = @constCast("image/png"), .snapshot_path = dropped_path });
    _ = try holdPrompt(&dropped, "[Image #2]");
    dropped.agent().pending_images.clearRetainingCapacity();
    try std.testing.expectEqual(@as(usize, 2), Runtime.clearPendingSubmissionForSessionTransition(&dropped, (&dropped).agent()));
    try expectPendingSnapshotMissing(dropped_path);
}

test "a prompt that waited for a sign-in records that it went on" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    sign_in_trace.reset();
    defer sign_in_trace.reset();
    var app = try pendingLifecycleFake(std.testing.allocator, 807);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    app.agent().submission.pending.?.phase = .awaiting_auth;

    try std.testing.expect(Runtime.resumePendingPromptAfterAuth(&app, (&app).agent(), "auth_completion"));
    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    var events: [1]sign_in_trace.Event = undefined;
    try std.testing.expectEqual(@as(usize, 1), sign_in_trace.snapshot(&events));
    try std.testing.expectEqualStrings("prompt", events[0].name());
    try std.testing.expect(!events[0].failed);
    try std.testing.expectEqualStrings("outcome=resumed screen=main turn_id=807 trigger=auth_completion", events[0].detail());
    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
}

/// A fake whose prompt has its frame and passed its credential check, and waits for its skill refresh.
fn promptWaitingForSkillRefresh(turn_id: u64) !PendingLifecycleFake {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, turn_id);
    app.skill_refresh = .pending;
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expect(app.agent().submission.pending.?.credential_admitted);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
    app.skill_refresh = .current;
    return app;
}

test "a configured prompt waiting on screen checks its credential again when a change on that screen replaced it" {
    // A source choice, `/auth` Automatic, or an adoption replaced the credential while the prompt waited on its own
    // screen: it must not be queued with that credential, nor fail for want of its own (RULES S3).
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(702);
    defer app.deinit();
    app.configured = true;
    app.credential_holds = false;
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expect(app.credential_holds);
}

test "a waiting prompt whose credential another agent's check replaced checks it again before it is queued" {
    // The person showed another agent, whose check chose a credential for another provider, and came back: the
    // prompt must not go out with that credential (RULES S3).
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(701);
    defer app.deinit();
    app.credential_holds = false;

    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
}

test "off screen, a waiting prompt past its credential check goes on to the worker" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(702);
    defer app.deinit();
    _ = try holdPrompt(&app, "held behind it");

    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(?u64, 702), app.agent().worker.queued_turn_id);
    try std.testing.expectEqual(@as(usize, 1), app.held_admission_count);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
}

test "off screen, a waiting prompt whose credential no longer serves its provider waits for its screen" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(703);
    defer app.deinit();
    app.credential_holds = false;

    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());

    try std.testing.expectEqual(PendingPhase.adopted, app.agent().submission.pending.?.phase);
    try std.testing.expect(!app.agent().submission.pending.?.credential_admitted);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);
    try std.testing.expectEqual(@as(?u64, null), app.agent().worker.queued_turn_id);

    // Shown again, the prompt checks its credential, which chooses one for its own provider, and goes on.
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
}

test "off screen, a waiting prompt checks no credential and is adopted only on its screen" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);

    var adopted = try pendingLifecycleFake(std.testing.allocator, 704);
    defer adopted.deinit();
    Runtime.noteCommittedFrame(&adopted, (&adopted).agent());
    Runtime.collectHiddenPendingSubmissionFacts(&adopted, (&adopted).agent());
    try std.testing.expectEqual(PendingPhase.adopted, adopted.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), adopted.credential_checks);

    var awaiting_adoption = try pendingLifecycleFake(std.testing.allocator, 705);
    defer awaiting_adoption.deinit();
    awaiting_adoption.adoption_failures_remaining = 1;
    Runtime.noteCommittedFrame(&awaiting_adoption, (&awaiting_adoption).agent());
    Runtime.collectHiddenPendingSubmissionFacts(&awaiting_adoption, (&awaiting_adoption).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_adoption, awaiting_adoption.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 0), awaiting_adoption.adoption_count);

    var awaiting_frame = try pendingLifecycleFake(std.testing.allocator, 706);
    defer awaiting_frame.deinit();
    Runtime.collectHiddenPendingSubmissionFacts(&awaiting_frame, (&awaiting_frame).agent());
    try std.testing.expectEqual(PendingPhase.awaiting_frame, awaiting_frame.agent().submission.pending.?.phase);
}

test "a prompt hidden while it waits for a hook check checks its credential again when shown" {
    // Another agent's check chose a credential for another provider, or for another configured connection,
    // while this prompt waited hidden; it must not go out with that credential (RULES S3).
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    for ([_]bool{ false, true }) |configured| {
        var app = try pendingLifecycleFake(std.testing.allocator, 790);
        defer app.deinit();
        app.configured = configured;
        app.hook_gate.pending = true;
        Runtime.noteCommittedFrame(&app, (&app).agent());
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expectEqual(PendingPhase.awaiting_hook_check, app.agent().submission.pending.?.phase);
        try std.testing.expectEqual(@as(usize, 1), app.credential_checks);

        app.credential_holds = false;
        Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expect(!app.agent().submission.pending.?.credential_admitted);

        app.hook_gate.pending = false;
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
        try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    }
}

test "a hidden prompt held for a sign-in clears its stale check, and a cancelled sign-in drops it with the prompts behind it" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(793);
    defer app.deinit();
    _ = try holdPrompt(&app, "held behind it");
    // A failed provider preparation holds an admitted prompt for a sign-in (`holdPromptAfterPreparationFailure`).
    app.agent().submission.pending.?.phase = .awaiting_auth;
    Runtime.requestPromptRetryAfterAuth(app.agent());
    app.credential_holds = false;

    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expect(!app.agent().submission.pending.?.credential_admitted);
    try std.testing.expectEqual(PendingPhase.awaiting_auth, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.credential_checks);

    Runtime.cancelPromptRetryAfterAuth(&app, (&app).agent());
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 0), app.agent().submission.held.items.len);
    try std.testing.expect(!app.agent().submission.retry_after_auth);
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqualStrings("Your last 2 prompts had not started, so they were not sent.", app.lastNotice());

    Runtime.collectHiddenPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(?u64, null), app.agent().worker.queued_turn_id);
}

test "a configured prompt's passed check is cleared when its agent leaves the screen, before any hidden tick" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(791);
    defer app.deinit();
    app.configured = true;

    Runtime.noteLeftScreen(&app, (&app).agent());

    try std.testing.expect(!app.agent().submission.pending.?.credential_admitted);
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 2), app.credential_checks);
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
}

test "a built-in provider's passed check stays when its agent leaves the screen while the credential serves it" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try promptWaitingForSkillRefresh(792);
    defer app.deinit();

    Runtime.noteLeftScreen(&app, (&app).agent());

    try std.testing.expect(app.agent().submission.pending.?.credential_admitted);
}

test "Ctrl+C on a queued prompt gives back the stale shell handles note it carried (D93)" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    for ([_]bool{ true, false }) |carried| {
        var app = try pendingLifecycleFake(std.testing.allocator, 806);
        defer app.deinit();
        Runtime.noteCommittedFrame(&app, (&app).agent());
        Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
        app.agent().worker.queued_stale_shell_handles = carried;
        try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
        try std.testing.expectEqual(@as(?u64, null), app.agent().worker.queued_turn_id);
        try std.testing.expectEqual(if (carried) @as(?u64, 806) else null, app.agent().session.returned_stale_note_turn);
    }
}

test "Ctrl+C requests cancellation after the pending turn leaves the queue" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try pendingLifecycleFake(std.testing.allocator, 805);
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    app.agent().worker.queued_turn_id = null;
    app.agent().worker.active_turn_id = 805;

    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.cancel_count);
    try std.testing.expect(app.agent().submission.pending != null);
    try Runtime.acceptPresentedPrompt(&app, (&app).agent(), 805);
    try std.testing.expect(app.agent().submission.pending == null);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.release_count);
}

test "pending terminal cleanup deletes snapshots until a worker claims the turn" {
    const alloc = std.testing.allocator;
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();

    const awaiting_path = try writePendingSnapshotFixture(&tmp, "awaiting.bin");
    defer alloc.free(awaiting_path);
    var awaiting = try pendingLifecycleFakeWithSnapshot(alloc, 901, awaiting_path);
    defer awaiting.deinit();
    try std.testing.expect(Runtime.cancelPendingSubmission(&awaiting, (&awaiting).agent()));
    try expectPendingSnapshotMissing(awaiting_path);

    const failed_path = try writePendingSnapshotFixture(&tmp, "failed.bin");
    defer alloc.free(failed_path);
    var failed = try pendingLifecycleFakeWithSnapshot(alloc, 902, failed_path);
    defer failed.deinit();
    failed.finalization_error = true;
    Runtime.noteCommittedFrame(&failed, (&failed).agent());
    Runtime.collectPendingSubmissionFacts(&failed, (&failed).agent());
    try std.testing.expect(failed.agent().submission.pending == null);
    try expectPendingSnapshotMissing(failed_path);

    const queued_path = try writePendingSnapshotFixture(&tmp, "queued.bin");
    defer alloc.free(queued_path);
    var queued = try pendingLifecycleFakeWithSnapshot(alloc, 903, queued_path);
    defer queued.deinit();
    Runtime.noteCommittedFrame(&queued, (&queued).agent());
    Runtime.collectPendingSubmissionFacts(&queued, (&queued).agent());
    try std.testing.expect(Runtime.cancelPendingSubmission(&queued, (&queued).agent()));
    try expectPendingSnapshotMissing(queued_path);

    const claimed_path = try writePendingSnapshotFixture(&tmp, "claimed.bin");
    defer alloc.free(claimed_path);
    var claimed = try pendingLifecycleFakeWithSnapshot(alloc, 904, claimed_path);
    defer claimed.deinit();
    Runtime.noteCommittedFrame(&claimed, (&claimed).agent());
    Runtime.collectPendingSubmissionFacts(&claimed, (&claimed).agent());
    claimed.agent().worker.queued_turn_id = null;
    claimed.agent().worker.active_turn_id = 904;
    try std.testing.expect(Runtime.cancelPendingSubmission(&claimed, (&claimed).agent()));
    try Runtime.acceptPresentedPrompt(&claimed, (&claimed).agent(), 904);
    var retained = try std.Io.Dir.openFileAbsolute(std.testing.io, claimed_path, .{});
    retained.close(std.testing.io);
}

/// An idle fake whose prompt `text` was just sent, so it waits as the pending prompt with its record.
fn recordedPendingFake(alloc: std.mem.Allocator, text: []const u8) !PendingLifecycleFake {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = alloc };
    app.agent().worker.held = false;
    try std.testing.expectEqual(Runtime.PromptAdmission.pending, try Runtime.enqueuePromptForSubmit(&app, app.agent(), text, &.{}, false));
    return app;
}

test "a waiting prompt and the prompts held behind it are recorded when they leave the composer, and the worker takes each with its one record" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try recordedPendingFake(std.testing.allocator, "first");
    defer app.deinit();
    const second = try holdPrompt(&app, "second");
    const third = try holdPrompt(&app, "third");
    const first = app.agent().submission.pending.?.draft.turn_id;

    // `tests/tla/submit_gate/SubmitRecord.tla` KeptAcrossCrash: before the worker has any, a resume would give
    // back all three, in the order they were sent.
    var buf: [8]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{ first, second, third }, app.agent().worker.log.open(&buf));

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    // OneRecord: three records, each handed to the worker once and never withdrawn.
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.log.len);
    for (app.agent().worker.log.all()) |record| {
        try std.testing.expectEqual(@as(usize, 1), record.handed);
        try std.testing.expectEqual(@as(usize, 0), record.withdrawn);
    }

    // The worker owns the queued prompt and its record now: a cancel there is the worker's to withdraw.
    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.log.records[0].withdrawn);
}

test "Ctrl+C on a waiting prompt withdraws its record, and the prompt held behind it keeps its own" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try recordedPendingFake(std.testing.allocator, "first");
    defer app.deinit();
    Runtime.noteCommittedFrame(&app, (&app).agent());
    const second = try holdPrompt(&app, "second");

    try std.testing.expect(Runtime.cancelPendingSubmission(&app, (&app).agent()));
    const log = &app.agent().worker.log;
    try std.testing.expectEqual(@as(usize, 1), log.records[0].withdrawn);
    try std.testing.expectEqual(@as(usize, 0), log.records[1].withdrawn);
    try std.testing.expectEqual(second, app.agent().submission.pending.?.draft.turn_id);
    try std.testing.expectEqual(@as(?u64, 2), app.agent().submission.pending.?.draft.input_id);
    var buf: [8]u64 = undefined;
    try std.testing.expectEqualSlices(u64, &.{second}, log.open(&buf));

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), log.records[1].handed);
    try std.testing.expectEqual(@as(usize, 2), log.len);
}

test "every drop of prompts the worker never had withdraws each record once, so no resume gives them back" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    const Drop = enum { session_change, exit, close, sign_in_cancelled, queue_failed };
    for (std.enums.values(Drop)) |drop| {
        var app = try recordedPendingFake(std.testing.allocator, "first");
        defer app.deinit();
        Runtime.noteCommittedFrame(&app, (&app).agent());
        _ = try holdPrompt(&app, "second");
        _ = try holdPrompt(&app, "third");
        switch (drop) {
            .session_change => try std.testing.expectEqual(@as(usize, 3), Runtime.clearPendingSubmissionForSessionTransition(&app, (&app).agent())),
            .exit => try std.testing.expectEqual(@as(usize, 3), Runtime.discardSubmissions(&app, (&app).agent(), "shutdown")),
            .close => try std.testing.expectEqual(@as(usize, 3), Runtime.discardSubmissions(&app, (&app).agent(), "agent_closed")),
            .sign_in_cancelled => {
                app.agent().submission.pending.?.phase = .awaiting_auth;
                Runtime.cancelPromptRetryAfterAuth(&app, (&app).agent());
            },
            .queue_failed => {
                // The worker refused the waiting prompt, so its record is still the gate's; the held prompts
                // then go on, each with its own.
                app.finalization_error = true;
                Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
                app.finalization_error = false;
                try std.testing.expectEqual(@as(usize, 1), app.agent().worker.log.records[0].withdrawn);
                _ = Runtime.discardSubmissions(&app, (&app).agent(), "shutdown");
            },
        }
        for (app.agent().worker.log.all()) |record| {
            try std.testing.expectEqual(@as(usize, 1), record.withdrawn);
            try std.testing.expectEqual(@as(usize, 0), record.handed);
        }
        try std.testing.expectEqual(@as(usize, 3), app.agent().worker.log.len);
    }
}

test "held prompts the worker refuses withdraw their records, and the ones it took keep theirs" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try recordedPendingFake(std.testing.allocator, "first");
    defer app.deinit();
    _ = try holdPrompt(&app, "second");
    _ = try holdPrompt(&app, "third");
    _ = try holdPrompt(&app, "fourth");
    app.held_admission_fails_at = 1;

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    const records = app.agent().worker.log.all();
    try std.testing.expectEqual(@as(usize, 4), records.len);
    for (records[0..2]) |record| {
        try std.testing.expectEqual(@as(usize, 1), record.handed);
        try std.testing.expectEqual(@as(usize, 0), record.withdrawn);
    }
    for (records[2..]) |record| {
        try std.testing.expectEqual(@as(usize, 0), record.handed);
        try std.testing.expectEqual(@as(usize, 1), record.withdrawn);
    }
}

test "past the held prompt cap the prompt that stays in the composer gets no record" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app = try recordedPendingFake(std.testing.allocator, "first");
    defer app.deinit();
    for (0..submission_state.held_prompt_cap) |_| _ = try holdPrompt(&app, "held");
    try std.testing.expectEqual(Runtime.PromptAdmission.held_list_full, try Runtime.enqueuePromptForSubmit(&app, app.agent(), "one too many", &.{}, false));
    try std.testing.expectEqual(1 + submission_state.held_prompt_cap, app.agent().worker.log.len);
}

test "a held prompt's record keeps its whole text, however long, and names its images" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const snapshot_path = try writePendingSnapshotFixture(&tmp, "held-record.bin");
    defer alloc.free(snapshot_path);

    var app = try recordedPendingFake(alloc, "first");
    defer app.deinit();
    const paste: [200 * 1024]u8 = @splat('p');
    _ = try holdPrompt(&app, &paste);
    try app.agent().pending_images.append(alloc, .{ .id = 2, .path = @constCast("/tmp/held.png"), .media_type = @constCast("image/png"), .snapshot_path = snapshot_path });
    _ = try holdPrompt(&app, "[Image #2]");
    app.agent().pending_images.clearRetainingCapacity();

    const records = app.agent().worker.log.all();
    try std.testing.expectEqual(@as(usize, 3), records.len);
    try std.testing.expectEqual(paste.len, records[1].text_bytes);
    try std.testing.expectEqual(@as(usize, 0), records[1].images);
    try std.testing.expectEqual(@as(usize, 1), records[2].images);
}

test "a session that saves no log records nothing, and its waiting prompts still reach the worker" {
    const Runtime = SubmitRuntime(PendingLifecycleFake);
    var app: PendingLifecycleFake = .{ .alloc = std.testing.allocator };
    defer app.deinit();
    app.agent().worker.held = false;
    app.agent().worker.log.saves = false;
    try std.testing.expectEqual(Runtime.PromptAdmission.pending, try Runtime.enqueuePromptForSubmit(&app, app.agent(), "first", &.{}, false));
    _ = try holdPrompt(&app, "second");
    try std.testing.expectEqual(@as(?u64, null), app.agent().submission.pending.?.draft.input_id);
    try std.testing.expectEqual(@as(?u64, null), app.agent().submission.held.items[0].input_id);

    Runtime.noteCommittedFrame(&app, (&app).agent());
    Runtime.collectPendingSubmissionFacts(&app, (&app).agent());
    try std.testing.expectEqual(PendingPhase.queued, app.agent().submission.pending.?.phase);
    try std.testing.expectEqual(@as(usize, 1), app.held_admission_count);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.log.len);
}

test "classifyCollapsedPasteSubmit classifies collapsed pastes from unexpanded input only" {
    const builtin_commands = @import("../../builtins/commands.zig");
    const registry = builtin_commands.slash_registry;
    const p1 = "[Pasted text #1, 1 line]";
    const img1 = "[Image #1]";
    const image = types.ImageAttachment{
        .id = 1,
        .path = @constCast("/tmp/image.png"),
        .media_type = @constCast("image/png"),
    };
    const img_tokens = [_]entity_spans.ImageTokenSpan{
        .{ .id = 1, .span = .{ .raw_start = 0, .raw_end = img1.len } },
    };
    const images = [_]types.ImageAttachment{image};

    const Case = struct {
        raw: []const u8,
        owned: bool = true,
        with_image: bool = false,
        expected: CollapsedPasteSubmit,
    };
    const cases = [_]Case{
        .{ .raw = "/version", .owned = false, .expected = .allow_commands },
        .{ .raw = "/permissions " ++ p1, .owned = false, .expected = .allow_commands },
        .{ .raw = "/permissions " ++ p1, .expected = .refuse_known_command },
        .{ .raw = "/permissions\t" ++ p1, .expected = .refuse_known_command },
        .{ .raw = "/permissions\n" ++ p1, .expected = .refuse_known_command },
        .{ .raw = "/mcp approve " ++ p1, .expected = .refuse_known_command },
        .{ .raw = "/model " ++ p1, .expected = .refuse_known_command },
        .{ .raw = "/exit " ++ p1, .expected = .refuse_known_command },
        .{ .raw = "\n/permissions " ++ p1, .expected = .refuse_known_command },
        .{ .raw = img1 ++ " /permissions " ++ p1, .with_image = true, .expected = .refuse_known_command },
        .{ .raw = img1 ++ "\x0b/permissions " ++ p1, .with_image = true, .expected = .refuse_known_command },
        .{ .raw = img1 ++ " /permissions " ++ p1, .with_image = false, .expected = .prompt },
        .{ .raw = "/per" ++ p1, .expected = .prompt },
        .{ .raw = "/version" ++ p1, .expected = .prompt },
        .{ .raw = "/path/to/file " ++ p1, .expected = .prompt },
        .{ .raw = p1, .expected = .prompt },
        .{ .raw = "   " ++ p1, .expected = .prompt },
        .{ .raw = img1 ++ " " ++ p1, .with_image = true, .expected = .prompt },
        .{ .raw = "\x0b/permissions " ++ p1, .expected = .prompt },
        .{ .raw = p1 ++ " " ++ img1 ++ " /permissions", .with_image = false, .expected = .prompt },
    };
    for (cases) |case| {
        const got = classifyCollapsedPasteSubmit(
            registry,
            case.raw,
            case.owned,
            if (case.with_image) &img_tokens else &.{},
            if (case.with_image) &images else &.{},
        );
        try std.testing.expectEqual(case.expected, got);
    }
}

const collapsed_paste_slash_command_buffer_bytes = 512;

fn oracleCollapsedPasteSubmit(
    registry: command_specs.SlashRegistry,
    raw_input: []const u8,
    expanded_owned: bool,
    image_tokens: []const entity_spans.ImageTokenSpan,
    images: []const types.ImageAttachment,
) CollapsedPasteSubmit {
    if (!expanded_owned) return .allow_commands;
    const trimmed = std.mem.trimStart(u8, raw_input, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '/') {
        var end: usize = 1;
        while (end < trimmed.len and !std.ascii.isWhitespace(trimmed[end])) : (end += 1) {}
        if (registry.lookup(trimmed[0..end]) != null) return .refuse_known_command;
    }
    var idx: usize = 0;
    while (idx < raw_input.len and std.ascii.isWhitespace(raw_input[idx])) : (idx += 1) {}
    var saw_image = false;
    while (true) {
        var matched: ?entity_spans.Span = null;
        for (image_tokens) |token| {
            if (!token.span.isValid(raw_input.len)) continue;
            const m = image_attachments.matchImagePlaceholder(raw_input, token.span.raw_start) orelse continue;
            if (m.id != token.id or token.span.raw_start + m.length != token.span.raw_end) continue;
            if (image_attachments.findImageIndexById(images, token.id) == null) continue;
            if (token.span.raw_start < idx) continue;
            if (token.span.raw_start > idx) break;
            matched = token.span;
            break;
        }
        const span = matched orelse break;
        saw_image = true;
        idx = span.raw_end;
        while (idx < raw_input.len and std.ascii.isWhitespace(raw_input[idx])) : (idx += 1) {}
    }
    if (saw_image and idx < raw_input.len and raw_input[idx] == '/') {
        var end: usize = idx + 1;
        while (end < raw_input.len and !std.ascii.isWhitespace(raw_input[end])) : (end += 1) {}
        if (registry.lookup(raw_input[idx..end]) != null) return .refuse_known_command;
    }
    return .prompt;
}

fn fuzzCollapsedPasteSlashCommand(registry: command_specs.SlashRegistry, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var buffer: [collapsed_paste_slash_command_buffer_bytes]u8 = undefined;
    const input = buffer[0..smith.slice(&buffer)];

    const b0: u8 = if (input.len > 0) input[0] else 0;
    const b1: u8 = if (input.len > 1) input[1] else 0;
    const b2: u8 = if (input.len > 2) input[2] else 0;
    const b3: u8 = if (input.len > 3) input[3] else 0;
    const b4: u8 = if (input.len > 4) input[4] else 0;
    const tail = if (input.len > 5) input[5..] else &[_]u8{};

    // Arbitrary raw bytes with no registered blocks must never trigger collapsed-paste mode.
    try std.testing.expect(!paste_blocks.hasRegisteredBlock(input, &.{}));
    try std.testing.expectEqual(
        CollapsedPasteSubmit.allow_commands,
        classifyCollapsedPasteSubmit(registry, input, false, &.{}, &.{}),
    );

    const ws_table = [_][]const u8{ "", " ", "   ", "\t", "\r\n", "\n", "\x0b", "\x0c" };
    const prefix_table = [_][]const u8{
        "",
        "/",
        "/permissions",
        "/permissions ",
        "/permissions\t",
        "/permissions\n",
        "/mcp approve ",
        "/model ",
        "/version",
        "/version ",
        "/exit ",
        "/monitor ",
        "/img ",
        "/per",
        "/path/to/file ",
        "/unknown ",
        "hello ",
    };
    const payloads = [_][]const u8{
        "/permissions full-access",
        "/mcp approve --all",
        "/quit",
        "   ",
        "",
    };
    const known_cmds = [_][]const u8{ "/permissions", "/mcp", "/model", "/version", "/exit", "/monitor" };

    var raw: std.ArrayList(u8) = .empty;
    defer raw.deinit(alloc);
    var img_tokens: std.ArrayList(entity_spans.ImageTokenSpan) = .empty;
    defer img_tokens.deinit(alloc);
    var images: std.ArrayList(types.ImageAttachment) = .empty;
    defer images.deinit(alloc);
    var blocks: std.ArrayList(paste_blocks.PastedBlock) = .empty;
    defer blocks.deinit(alloc);

    try raw.appendSlice(alloc, ws_table[b0 & 7]);
    const img_count: usize = (b0 >> 3) % 3;
    const img_labels = [_][]const u8{ "[Image #1]", "[Image #2]" };
    for (0..img_count) |i| {
        const start = raw.items.len;
        const label = img_labels[i];
        try raw.appendSlice(alloc, label);
        const mode = (b1 >> @intCast(i * 2)) & 3;
        if (mode == 1 or mode == 3) {
            try img_tokens.append(alloc, .{ .id = i + 1, .span = .{ .raw_start = start, .raw_end = start + label.len } });
        } else if (mode == 2) {
            try img_tokens.append(alloc, .{ .id = i + 1, .span = .{ .raw_start = start, .raw_end = start + label.len - 1 } });
        }
        if (mode == 1) {
            try images.append(alloc, .{
                .id = i + 1,
                .path = @constCast("/tmp/image.png"),
                .media_type = @constCast("image/png"),
            });
        }
        try raw.appendSlice(alloc, ws_table[(b2 >> @intCast(i * 3)) & 7]);
    }

    try raw.appendSlice(alloc, prefix_table[b2 % prefix_table.len]);

    const paste_count: usize = b3 % 3;
    const paste_labels = [_][]const u8{ "[Pasted text #1, 1 line]", "[Pasted text #2, 2 lines]" };
    const paste_lines = [_]usize{ 1, 2 };
    for (0..paste_count) |i| {
        if (i > 0) try raw.appendSlice(alloc, ws_table[(b3 >> 5) & 7]);
        const start = raw.items.len;
        const label = paste_labels[i];
        try raw.appendSlice(alloc, label);
        const mode = (b4 >> @intCast(i * 2)) & 3;
        if (mode == 1) {
            try blocks.append(alloc, .{
                .id = i + 1,
                .text = @constCast(payloads[b4 % payloads.len]),
                .line_count = paste_lines[i],
                .span = .{ .raw_start = start, .raw_end = start + label.len },
            });
        } else if (mode == 2) {
            // Stale line count must not match as a registered block.
            try blocks.append(alloc, .{
                .id = i + 1,
                .text = @constCast(payloads[0]),
                .line_count = paste_lines[i] + 5,
                .span = .{ .raw_start = start, .raw_end = start + label.len },
            });
        }
    }
    try raw.appendSlice(alloc, tail);

    const expanded = try paste_blocks.expand(alloc, raw.items, blocks.items);
    defer if (expanded.owned) alloc.free(expanded.text);
    const has_block = paste_blocks.hasRegisteredBlock(raw.items, blocks.items);
    try std.testing.expectEqual(expanded.owned, has_block);

    const decision = classifyCollapsedPasteSubmit(registry, raw.items, expanded.owned, img_tokens.items, images.items);
    const oracle = oracleCollapsedPasteSubmit(registry, raw.items, expanded.owned, img_tokens.items, images.items);
    try std.testing.expectEqual(oracle, decision);
    if (!expanded.owned) {
        try std.testing.expectEqual(CollapsedPasteSubmit.allow_commands, decision);
    } else {
        try std.testing.expect(decision != .allow_commands);
        // Payload invariance: replacing registered block bodies never changes classification.
        for (payloads) |payload| {
            for (blocks.items) |*block| block.text = @constCast(payload);
            const again = classifyCollapsedPasteSubmit(registry, raw.items, true, img_tokens.items, images.items);
            try std.testing.expectEqual(decision, again);
        }
    }

    // Adjacency: a placeholder glued directly to a known command is not separated by whitespace.
    const cmd = known_cmds[(b0 ^ b3) % known_cmds.len];
    if (registry.lookup(cmd) != null) {
        var glued_buf: [64]u8 = undefined;
        @memcpy(glued_buf[0..cmd.len], cmd);
        @memcpy(glued_buf[cmd.len .. cmd.len + paste_labels[0].len], paste_labels[0]);
        const glued = glued_buf[0 .. cmd.len + paste_labels[0].len];
        try std.testing.expectEqual(
            CollapsedPasteSubmit.prompt,
            classifyCollapsedPasteSubmit(registry, glued, true, &.{}, &.{}),
        );

        var spaced_buf: [64]u8 = undefined;
        @memcpy(spaced_buf[0..cmd.len], cmd);
        spaced_buf[cmd.len] = ' ';
        @memcpy(spaced_buf[cmd.len + 1 .. cmd.len + 1 + paste_labels[0].len], paste_labels[0]);
        const spaced = spaced_buf[0 .. cmd.len + 1 + paste_labels[0].len];
        try std.testing.expectEqual(
            CollapsedPasteSubmit.refuse_known_command,
            classifyCollapsedPasteSubmit(registry, spaced, true, &.{}, &.{}),
        );
    }
}

test "collapsed paste submit never routes expanded text as a slash command on fuzzed inputs" {
    const builtin_commands = @import("../../builtins/commands.zig");
    try std.testing.fuzz(builtin_commands.slash_registry, fuzzCollapsedPasteSlashCommand, .{
        .corpus = &(@import("fuzz_seed").slices(.{
            "",
            "\x02\x00\x00\x01\x01/permissions full-access",
            "\x00\x00\x03\x01\x01hidden",
            "\x09\x01\x03\x01\x01\x0b/mcp",
        }) ++ @import("fuzz_corpus").collapsed_paste_slash_command.*),
    });
}

test "every saved input of the collapsed_paste_slash_command fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").collapsed_paste_slash_command, collapsed_paste_slash_command_buffer_bytes);
}

const SlashCloseFakeAgent = struct {
    screen_id: u64 = 0,
    pending_images: std.ArrayList(types.ImageAttachment) = .empty,

    fn deinit(self: *SlashCloseFakeAgent, alloc: std.mem.Allocator) void {
        for (self.pending_images.items) |image| types.freeImageAttachment(alloc, image);
        self.pending_images.deinit(alloc);
        self.* = .{};
    }
};

const slash_close_specs = [_]command_specs.SlashSpec{
    .{ .kind = .close_instance, .command = "/close", .help_entry = "/close", .completion_description = "close instance", .presentation_category = .general },
    .{ .kind = .launch_instance, .command = "/launch", .help_entry = "/launch", .completion_description = "launch instance", .presentation_category = .general },
    .{ .kind = .images, .command = "/images", .help_entry = "/images [clear]", .completion_description = "manage images", .presentation_category = .media, .has_args = true, .accepts_payload = true },
    .{ .kind = .clear_screen, .command = "/clear", .help_entry = "/clear", .completion_description = "clear screen", .presentation_category = .general },
};
const slash_close_registry = command_specs.SlashRegistry.fromSpecs(slash_close_specs[0..]);

const SlashCloseFakeApp = struct {
    const Mode = enum {
        close_first,
        close_child_zeroed,
        close_child_freed,
        close_child_aba,
        close_last,
        launch,
        launch_clear_origin,
        images_clear,
        images_clear_fail,
        clear_screen,
    };

    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    input_runtime: @import("../input/runtime.zig").Runtime = .{},
    main_agent: SlashCloseFakeAgent = .{},
    screen_owner: ?*SlashCloseFakeAgent = null,
    next_screen_id: u64 = 1,
    next_image_id_counter: usize = 1,
    shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},
    child_owned: ?*SlashCloseFakeAgent = null,
    survivor: ?*SlashCloseFakeAgent = null,
    survivor_with_image: bool = false,
    survivor_text: []const u8 = "KEEP",
    should_exit: bool = false,
    last_command: ?[]u8 = null,
    aba_old_addr: usize = 0,
    aba_new_addr: usize = 0,
    mode: Mode,

    fn deinit(self: *SlashCloseFakeApp) void {
        self.screen_owner = null;
        if (self.child_owned) |child| {
            child.deinit(self.alloc);
            self.alloc.destroy(child);
        }
        self.main_agent.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        if (self.last_command) |cmd| self.alloc.free(cmd);
    }

    fn takeScreenId(self: *SlashCloseFakeApp) u64 {
        const id = self.next_screen_id;
        self.next_screen_id += 1;
        return id;
    }

    fn appendImage(self: *SlashCloseFakeApp, target: *SlashCloseFakeAgent, id: usize, path_src: []const u8) !void {
        const path = try self.alloc.dupe(u8, path_src);
        errdefer self.alloc.free(path);
        const media = try self.alloc.dupe(u8, "image/png");
        errdefer self.alloc.free(media);
        try target.pending_images.append(self.alloc, .{ .id = id, .path = path, .media_type = media });
    }

    fn setPrefixedInput(self: *SlashCloseFakeApp, target: *SlashCloseFakeAgent, input: []const u8) !void {
        self.input_runtime.inputResetState().clearCurrent(self.alloc);
        paste_blocks.clearBlocks(self.alloc, &self.input_runtime.entities.pasted_blocks);
        try self.input_runtime.edit_state.input.appendSlice(self.alloc, input);
        self.input_runtime.edit_state.cursor = input.len;
        for ([_]struct { id: usize, tag: []const u8, path: []const u8 }{
            .{ .id = 1, .tag = "[Image #1]", .path = "/tmp/one.png" },
            .{ .id = 2, .tag = "[Image #2]", .path = "/tmp/two.png" },
        }) |spec| {
            if (std.mem.find(u8, input, spec.tag)) |pos| {
                try self.appendImage(target, spec.id, spec.path);
                try self.input_runtime.entities.image_tokens.append(self.alloc, .{
                    .id = spec.id,
                    .span = .{ .raw_start = pos, .raw_end = pos + spec.tag.len },
                });
            }
        }
    }

    fn loadSurvivorDraft(self: *SlashCloseFakeApp) !void {
        const paste_label = "[Pasted text #1, 2 lines]";
        const edit = &self.input_runtime.edit_state;
        self.input_runtime.inputResetState().clearCurrent(self.alloc);
        paste_blocks.clearBlocks(self.alloc, &self.input_runtime.entities.pasted_blocks);
        if (self.survivor_with_image) {
            try edit.input.appendSlice(self.alloc, "[Image #9] ");
            try self.input_runtime.entities.image_tokens.append(self.alloc, .{ .id = 9, .span = .{ .raw_start = 0, .raw_end = "[Image #9]".len } });
        }
        const skill_start = edit.input.items.len;
        try edit.input.appendSlice(self.alloc, "$demo ");
        const skill_name = try self.alloc.dupe(u8, "demo");
        errdefer self.alloc.free(skill_name);
        const skill_path = try self.alloc.dupe(u8, "/tmp/demo/SKILL.md");
        errdefer self.alloc.free(skill_path);
        try self.input_runtime.entities.skill_tokens.append(self.alloc, .{ .raw_start = skill_start, .raw_end = skill_start + "$demo".len, .name = skill_name, .path = skill_path });
        const paste_start = edit.input.items.len;
        try edit.input.appendSlice(self.alloc, paste_label);
        const paste_text = try self.alloc.dupe(u8, "line1\nline2");
        errdefer self.alloc.free(paste_text);
        try self.input_runtime.entities.pasted_blocks.append(self.alloc, .{ .id = 1, .text = paste_text, .line_count = 2, .span = .{ .raw_start = paste_start, .raw_end = paste_start + paste_label.len } });
        try edit.input.append(self.alloc, ' ');
        try edit.input.appendSlice(self.alloc, self.survivor_text);
        edit.cursor = edit.input.items.len;
    }

    pub fn slashRegistry(_: *const SlashCloseFakeApp) command_specs.SlashRegistry {
        return slash_close_registry;
    }

    pub fn clearPendingImages(self: *SlashCloseFakeApp, target: *SlashCloseFakeAgent) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }

    pub fn handleCommand(self: *SlashCloseFakeApp, text: []const u8) !void {
        if (self.last_command) |old| self.alloc.free(old);
        self.last_command = try self.alloc.dupe(u8, text);
        switch (self.mode) {
            .close_first => {
                self.screen_owner = self.survivor.?;
                try self.loadSurvivorDraft();
                self.main_agent.deinit(self.alloc);
            },
            .close_child_zeroed, .close_child_freed => {
                const child = self.screen_owner.?;
                self.screen_owner = null;
                try self.loadSurvivorDraft();
                child.deinit(self.alloc);
                if (self.mode == .close_child_freed) {
                    self.alloc.destroy(child);
                    self.child_owned = null;
                } else {
                    @memset(std.mem.asBytes(child), 0);
                }
            },
            .close_child_aba => {
                const child = self.screen_owner.?;
                self.aba_old_addr = @intFromPtr(child);
                child.deinit(self.alloc);
                @memset(std.mem.asBytes(child), 0);
                child.* = .{ .screen_id = self.takeScreenId() };
                self.aba_new_addr = @intFromPtr(child);
                self.survivor = child;
                try self.loadSurvivorDraft();
            },
            .close_last => {
                self.should_exit = true;
                return;
            },
            .launch, .launch_clear_origin => {
                if (self.mode == .launch_clear_origin) self.clearPendingImages(&self.main_agent);
                self.screen_owner = self.survivor.?;
                try self.loadSurvivorDraft();
            },
            .images_clear, .images_clear_fail => {
                self.clearPendingImages(&self.main_agent);
                self.shell.render_requests = .{};
                if (self.mode == .images_clear_fail) return error.InjectedCommandFailure;
                return;
            },
            .clear_screen => {
                self.input_runtime.inputResetState().clearCurrent(self.alloc);
                self.clearPendingImages(&self.main_agent);
            },
        }
        self.shell.render_requests = .{};
    }

    pub fn writeDomainNotice(_: *SlashCloseFakeApp, _: types.SemanticNotice, _: bool) !void {}
    pub fn enqueuePrompt(_: *SlashCloseFakeApp, _: []const u8) !bool {
        return true;
    }
    pub fn nextImageId(self: *SlashCloseFakeApp, _: anytype) usize {
        return image_attachments.allocateImageId(&self.next_image_id_counter);
    }
    pub fn peekNextImageId(self: *const SlashCloseFakeApp, _: anytype) usize {
        return self.next_image_id_counter;
    }
    pub fn captureImageAttachment(_: *SlashCloseFakeApp, _: anytype, _: *types.ImageAttachment) !void {
        return error.MissingImageSnapshot;
    }
};

fn runSlashCloseCase(alloc: std.mem.Allocator, mode: SlashCloseFakeApp.Mode, input: []const u8, with_image: bool, tag: []const u8) !void {
    const Runtime = SubmitRuntime(SlashCloseFakeApp);
    const expect_img = with_image and mode != .close_child_aba;
    var app: SlashCloseFakeApp = .{ .alloc = alloc, .mode = mode, .survivor_with_image = expect_img, .survivor_text = tag };
    defer app.deinit();

    const origin: *SlashCloseFakeAgent = switch (mode) {
        .close_child_zeroed, .close_child_freed, .close_child_aba => blk: {
            const child = try alloc.create(SlashCloseFakeAgent);
            child.* = .{ .screen_id = app.takeScreenId() };
            app.child_owned = child;
            app.screen_owner = child;
            if (with_image and mode != .close_child_aba) try app.appendImage(&app.main_agent, 9, "/tmp/main.png");
            break :blk child;
        },
        .close_first, .launch, .launch_clear_origin => blk: {
            const surv = try alloc.create(SlashCloseFakeAgent);
            surv.* = .{ .screen_id = app.takeScreenId() };
            app.child_owned = surv;
            app.survivor = surv;
            if (with_image) try app.appendImage(surv, 9, "/tmp/surv.png");
            break :blk &app.main_agent;
        },
        .close_last, .images_clear, .images_clear_fail, .clear_screen => &app.main_agent,
    };
    try app.setPrefixedInput(origin, input);

    if (mode == .images_clear_fail) {
        try std.testing.expectError(error.InjectedCommandFailure, Runtime.submit(&app, 100));
    } else {
        try Runtime.submit(&app, 100);
    }
    try std.testing.expect(app.last_command != null);

    switch (mode) {
        .close_first, .close_child_zeroed, .close_child_freed, .close_child_aba, .launch, .launch_clear_origin => {
            const expected_owner: *SlashCloseFakeAgent = if (mode == .close_child_zeroed or mode == .close_child_freed) &app.main_agent else app.survivor.?;
            var buf: [128]u8 = undefined;
            const expected_text = try std.mem.print(&buf, "{s}$demo [Pasted text #1, 2 lines] {s}", .{ if (expect_img) "[Image #9] " else "", tag });
            try std.testing.expectEqual(expected_owner, agents.screenAgentOf(&app));
            try std.testing.expectEqualStrings(expected_text, app.input_runtime.edit_state.input.items);
            try std.testing.expectEqual(@as(usize, if (expect_img) 1 else 0), app.input_runtime.entities.image_tokens.items.len);
            try std.testing.expectEqual(@as(usize, if (expect_img) 1 else 0), expected_owner.pending_images.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
            try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
            try std.testing.expect(!app.shell.render_requests.hasReason(.footer));
            if (mode == .close_child_aba) {
                try std.testing.expectEqual(app.aba_old_addr, app.aba_new_addr);
                try std.testing.expectEqual(@as(u64, 2), expected_owner.screen_id);
            }
        },
        .close_last => {
            try std.testing.expect(app.should_exit);
            try std.testing.expect(app.main_agent.pending_images.items.len >= 1);
            try std.testing.expect(std.mem.startsWith(u8, app.input_runtime.edit_state.input.items, "[Image #1]"));
        },
        .images_clear, .images_clear_fail, .clear_screen => {
            try std.testing.expectEqual(@as(usize, 0), app.input_runtime.edit_state.input.items.len);
            try std.testing.expectEqual(@as(usize, 0), app.main_agent.pending_images.items.len);
            try std.testing.expect(app.shell.render_requests.hasReason(.footer));
        },
    }
}

test "stale screen agent image-prefixed commands keep survivor draft and clean same screen" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "[Image #1] /close", "[Image #1]/close", "[Image #1] [Image #2] /close" }) |input| {
        for ([_]bool{ false, true }) |img| try runSlashCloseCase(alloc, .close_first, input, img, "FIRST");
    }
    try runSlashCloseCase(alloc, .close_child_zeroed, "[Image #1]/close", true, "ZEROED");
    try runSlashCloseCase(alloc, .close_child_aba, "[Image #1] /close", false, "ABA");
    try runSlashCloseCase(alloc, .close_last, "[Image #1] /close", false, "LAST");
    try runSlashCloseCase(alloc, .launch, "[Image #1] /launch", false, "LAUNCH");
    try runSlashCloseCase(alloc, .launch_clear_origin, "[Image #1] /launch", true, "LAUNCH_CLR");
    try runSlashCloseCase(alloc, .images_clear, "[Image #1]/images clear", false, "IMG");
    try runSlashCloseCase(alloc, .images_clear_fail, "[Image #1]/images clear", false, "IMG_ERR");
    try runSlashCloseCase(alloc, .clear_screen, "[Image #1] /clear", false, "CLR");
}

test "stale screen agent child-instance close skips heap-freed agent" {
    try runSlashCloseCase(std.testing.allocator, .close_child_freed, "[Image #1]/close", true, "FREED");
}

test "stale screen agent image-prefixed submit matches model across fixed-seed fuzz" {
    const alloc = std.testing.allocator;
    const modes = [_]SlashCloseFakeApp.Mode{
        .close_first,  .close_child_zeroed,  .close_child_aba, .close_last,
        .launch,       .launch_clear_origin, .images_clear,    .images_clear_fail,
        .clear_screen,
    };
    const prefixes = [_][]const u8{ "[Image #1] ", "[Image #1]", "[Image #1] [Image #2] " };
    var prng = std.Random.DefaultPrng.init(0x7398_5ab1);
    const rng = prng.random();
    for (0..500) |step| {
        const mode = modes[rng.uintLessThan(usize, modes.len)];
        const cmd: []const u8 = switch (mode) {
            .close_first, .close_child_zeroed, .close_child_freed, .close_child_aba, .close_last => "/close",
            .launch, .launch_clear_origin => "/launch",
            .images_clear, .images_clear_fail => "/images clear",
            .clear_screen => "/clear",
        };
        var input_buf: [64]u8 = undefined;
        var tag_buf: [24]u8 = undefined;
        const input = try std.mem.print(&input_buf, "{s}{s}", .{ prefixes[rng.uintLessThan(usize, prefixes.len)], cmd });
        const tag = try std.mem.print(&tag_buf, "K{d}", .{step});
        try runSlashCloseCase(alloc, mode, input, rng.boolean(), tag);
    }
}

const restore_test_png = [_]u8{
    0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a, 0x00, 0x00, 0x00, 0x0d, 0x49, 0x48, 0x44, 0x52,
    0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01, 0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53,
    0xde, 0x00, 0x00, 0x00, 0x0c, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9c, 0x63, 0xf8, 0xcf, 0xc0, 0x00,
    0x00, 0x03, 0x01, 0x01, 0x00, 0xc9, 0xfe, 0x92, 0xef, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4e,
    0x44, 0xae, 0x42, 0x60, 0x82,
};

fn RestoreComposerFakeApp(comptime composer_bytes: usize) type {
    return struct {
        pub const input_limits = .{ .composer_bytes = composer_bytes };
        alloc: std.mem.Allocator,
        input_runtime: @import("../input/runtime.zig").Runtime = .{},
        main_agent: struct {
            submission: State = .{},
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
            next_image_id: usize = 1,
            worker: struct {
                release_count: usize = 0,
                withdrawn: [4]u64 = undefined,
                withdrawn_len: usize = 0,
                pub fn releaseTurnStartHold(self: *@This()) void {
                    self.release_count += 1;
                }
                pub fn withdrawAcceptedInput(self: *@This(), input_id: u64) void {
                    self.withdrawn[self.withdrawn_len] = input_id;
                    self.withdrawn_len += 1;
                }
            } = .{},
        } = .{},
        shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},
        notice_body: std.ArrayList(u8) = .empty,

        fn deinit(self: *@This()) void {
            if (self.main_agent.submission.pending) |*pending| pending.deinit(self.alloc);
            for (self.main_agent.submission.held.items) |draft| draft.deinit(self.alloc);
            self.main_agent.submission.held.deinit(self.alloc);
            for (self.main_agent.pending_images.items) |image| image_attachments.discardImageAttachment(self.alloc, image);
            self.main_agent.pending_images.deinit(self.alloc);
            self.input_runtime.deinit(self.alloc);
            self.notice_body.deinit(self.alloc);
        }
        pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, _: bool) !void {
            self.notice_body.clearRetainingCapacity();
            try self.notice_body.appendSlice(self.alloc, notice.body);
        }
        pub fn peekNextImageId(_: *const @This(), target: anytype) usize {
            return target.next_image_id;
        }
        pub fn nextImageId(_: *@This(), target: anytype) usize {
            return image_attachments.allocateImageId(&target.next_image_id);
        }
        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
}

fn countSnapshotDirEntries(path: []const u8) !usize {
    var dir = try std.Io.Dir.openDirAbsolute(std.testing.io, path, .{ .iterate = true });
    defer dir.close(std.testing.io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(std.testing.io)) |_| count += 1;
    return count;
}

test "cancelPromptRetryAfterAuthToComposer restores text, cloned images, skill spans, and held order" {
    const alloc = std.testing.allocator;
    const App256 = RestoreComposerFakeApp(256);
    const Rt256 = SubmitRuntime(App256);

    // 1. Empty composer restores text + cloned image snapshot after original snapshot is discarded.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        const img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, img);
        var draft = try buildPendingPromptDraft(alloc, 1, "[Image #1] restore me", &.{img}, &.{});
        draft.input_id = 11;
        app.main_agent.next_image_id = 2;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expect(app.main_agent.submission.pending == null);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.release_count);
        try std.testing.expectEqualSlices(u64, &.{11}, app.main_agent.worker.withdrawn[0..app.main_agent.worker.withdrawn_len]);
        try std.testing.expectEqualStrings("[Image #2] restore me", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 2), app.main_agent.pending_images.items[0].id);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.image_tokens.items[0].id);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items[0].span.raw_start);
        try std.testing.expectEqual(@as(usize, 10), app.input_runtime.entities.image_tokens.items[0].span.raw_end);
        try std.testing.expectEqual(@as(usize, 3), app.main_agent.next_image_id);
        try std.testing.expectEqualStrings("Your last prompt had not started, so it was not sent.", app.notice_body.items);
        try expectPendingSnapshotMissing(img.snapshot_path.?);
        var cloned = try std.Io.Dir.openFileAbsolute(std.testing.io, app.main_agent.pending_images.items[0].snapshot_path.?, .{});
        cloned.close(std.testing.io);
    }

    // 2. Non-empty composer appends with blank line, distinct image IDs, and projected skill token offset.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        const staged = try image_attachments.captureInlineImageBytes(alloc, 2, "image/png", &restore_test_png, snap_dir);
        try app.main_agent.pending_images.append(alloc, staged);
        try app.input_runtime.edit_state.input.appendSlice(alloc, "[Image #2] ");
        app.input_runtime.edit_state.cursor = "[Image #2] ".len;
        try app.input_runtime.entities.image_tokens.append(alloc, .{ .id = 2, .span = .{ .raw_start = 0, .raw_end = 10 } });
        app.main_agent.next_image_id = 10;

        const parked_img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, parked_img);
        const draft = try buildPendingPromptDraft(
            alloc,
            2,
            "[Image #1] $demo",
            &.{parked_img},
            &.{.{ .raw_start = 11, .raw_end = 16, .name = "demo", .path = "/tmp/demo/SKILL.md" }},
        );
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("[Image #2] \n\n[Image #10] $demo", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 2), app.main_agent.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 2), app.main_agent.pending_images.items[0].id);
        try std.testing.expectEqual(@as(usize, 10), app.main_agent.pending_images.items[1].id);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 13), app.input_runtime.entities.image_tokens.items[1].span.raw_start);
        try std.testing.expectEqual(@as(usize, 24), app.input_runtime.entities.image_tokens.items[1].span.raw_end);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.skill_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 25), app.input_runtime.entities.skill_tokens.items[0].raw_start);
        try std.testing.expectEqual(@as(usize, 30), app.input_runtime.entities.skill_tokens.items[0].raw_end);
        try std.testing.expectEqualStrings("demo", app.input_runtime.entities.skill_tokens.items[0].name);
        try std.testing.expectEqual(@as(usize, 11), app.main_agent.next_image_id);
    }

    // 3. Overflow leaves existing draft untouched and discards cloned snapshot files without advancing next_image_id.
    {
        const App20 = RestoreComposerFakeApp(20);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App20 = .{ .alloc = alloc };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "keep");
        app.input_runtime.edit_state.cursor = 4;
        app.main_agent.next_image_id = 2;
        const img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, img);
        const draft = try buildPendingPromptDraft(alloc, 3, "[Image #1] 12345", &.{img}, &.{});
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        SubmitRuntime(App20).cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expect(app.main_agent.submission.pending == null);
        try std.testing.expectEqualStrings("keep", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.image_tokens.items.len);
        try std.testing.expectEqual(@as(usize, 2), app.main_agent.next_image_id);
        try std.testing.expectEqualStrings("Your last prompt had not started, so it was not sent.", app.notice_body.items);
        try std.testing.expectEqual(@as(usize, 0), try countSnapshotDirEntries(snap_dir));
    }

    // 4. Pending plus held prompts restore in order separated by a blank line.
    {
        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        var first = try buildPendingPromptDraft(alloc, 4, "first parked", &.{}, &.{});
        first.input_id = 21;
        app.main_agent.submission.pending = .{ .draft = first, .phase = .awaiting_auth };
        var second = try buildPendingPromptDraft(alloc, 5, "second held", &.{}, &.{});
        second.input_id = 22;
        try app.main_agent.submission.held.append(alloc, second);

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expect(app.main_agent.submission.pending == null);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.submission.held.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.release_count);
        try std.testing.expectEqualSlices(u64, &.{ 22, 21 }, app.main_agent.worker.withdrawn[0..app.main_agent.worker.withdrawn_len]);
        try std.testing.expectEqualStrings("first parked\n\nsecond held", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("Your last 2 prompts had not started, so they were not sent.", app.notice_body.items);
    }
}

const PromptOnlySubmitFakeApp = struct {
    alloc: std.mem.Allocator,
    workspace_root: []const u8 = "/tmp/workspace",
    input_runtime: @import("../input/runtime.zig").Runtime = .{},
    prompt_history: struct {
        enabled: bool = false,
        fn recordAccepted(_: *@This(), _: std.mem.Allocator, _: i64, _: []const u8, _: []const u8) enum { appended, warning } {
            return .appended;
        }
        fn lastAppendError(_: *const @This()) ?anyerror {
            return null;
        }
        fn noteAppendWarningShown(_: *@This()) void {}
    } = .{},
    main_agent: struct {
        submission: State = .{},
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        next_image_id: usize = 1,
        worker: struct {
            held: bool = false,
            release_count: usize = 0,
            pub fn tryHoldTurnStart(self: *@This()) bool {
                if (self.held) return false;
                self.held = true;
                return true;
            }
            pub fn releaseTurnStartHold(self: *@This()) void {
                if (!self.held) return;
                self.held = false;
                self.release_count += 1;
            }
        } = .{},
    } = .{},
    shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},
    command_count: usize = 0,

    fn deinit(self: *PromptOnlySubmitFakeApp) void {
        if (self.main_agent.submission.pending) |*pending| pending.deinit(self.alloc);
        self.main_agent.submission.freeHeld(self.alloc);
        for (self.main_agent.pending_images.items) |image| image_attachments.discardImageAttachment(self.alloc, image);
        self.main_agent.pending_images.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
    }

    fn loadCollapsedPaste(self: *PromptOnlySubmitFakeApp, body: []const u8) !void {
        const label = "[Pasted text #1, 1 line]";
        self.input_runtime.inputResetState().clearCurrent(self.alloc);
        paste_blocks.clearBlocks(self.alloc, &self.input_runtime.entities.pasted_blocks);
        try self.input_runtime.edit_state.input.appendSlice(self.alloc, label);
        self.input_runtime.edit_state.cursor = label.len;
        const owned = try self.alloc.dupe(u8, body);
        errdefer self.alloc.free(owned);
        try self.input_runtime.entities.pasted_blocks.append(self.alloc, .{
            .id = 1,
            .text = owned,
            .line_count = 1,
            .span = .{ .raw_start = 0, .raw_end = label.len },
        });
        self.input_runtime.entities.next_paste_id = 2;
    }

    pub fn slashRegistry(_: *const PromptOnlySubmitFakeApp) command_specs.SlashRegistry {
        return @import("../../builtins/commands.zig").slash_registry;
    }
    pub fn handleCommand(self: *PromptOnlySubmitFakeApp, _: []const u8) !void {
        self.command_count += 1;
    }
    pub fn clearPendingImages(self: *PromptOnlySubmitFakeApp, target: anytype) void {
        self.input_runtime.entities.image_tokens.clearRetainingCapacity();
        for (target.pending_images.items) |image| types.freeImageAttachment(self.alloc, image);
        target.pending_images.clearRetainingCapacity();
    }
    pub fn writeDomainNotice(_: *PromptOnlySubmitFakeApp, _: types.SemanticNotice, _: bool) !void {}
    pub fn enqueuePrompt(_: *PromptOnlySubmitFakeApp, _: []const u8) !bool {
        return true;
    }
    pub fn subagentOnScreen(_: *const PromptOnlySubmitFakeApp) bool {
        return false;
    }
    pub fn captureImageAttachment(_: *PromptOnlySubmitFakeApp, _: anytype, _: *types.ImageAttachment) !void {
        return error.MissingImageSnapshot;
    }
    pub fn peekNextImageId(_: *const PromptOnlySubmitFakeApp, target: anytype) usize {
        return target.next_image_id;
    }
    pub fn nextImageId(_: *PromptOnlySubmitFakeApp, target: anytype) usize {
        return image_attachments.allocateImageId(&target.next_image_id);
    }
    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "restoring a prompt-only draft re-wraps slash-like text as a collapsed paste block" {
    const alloc = std.testing.allocator;
    const Rt = SubmitRuntime(PromptOnlySubmitFakeApp);
    const registry = @import("../../builtins/commands.zig").slash_registry;

    for ([_][]const u8{ "/model claude", "/clear", "/help" }) |cmd| {
        var app: PromptOnlySubmitFakeApp = .{ .alloc = alloc };
        defer app.deinit();
        var draft = try buildPendingPromptDraft(alloc, 1, cmd, &.{}, &.{});
        draft.prompt_only = true;
        app.main_agent.worker.held = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        const raw = app.input_runtime.edit_state.input.items;
        const blocks = app.input_runtime.entities.pasted_blocks.items;
        try std.testing.expectEqualStrings("[Pasted text #1, 1 line]", raw);
        try std.testing.expectEqual(@as(usize, 1), blocks.len);
        try std.testing.expectEqual(@as(usize, 1), blocks[0].id);
        try std.testing.expectEqualStrings(cmd, blocks[0].text);
        try std.testing.expectEqual(entity_spans.Span{ .raw_start = 0, .raw_end = 24 }, blocks[0].span);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.next_paste_id);
        try std.testing.expect(paste_blocks.hasRegisteredBlock(raw, blocks));
        try std.testing.expectEqual(CollapsedPasteSubmit.prompt, classifyCollapsedPasteSubmit(registry, raw, true, &.{}, &.{}));

        try Rt.submit(&app, 100);
        try std.testing.expectEqual(@as(usize, 0), app.command_count);
        const resubmitted = app.main_agent.submission.pending.?.draft;
        try std.testing.expect(resubmitted.prompt_only);
        try std.testing.expectEqualStrings(cmd, resubmitted.prompt);
    }
}

test "restoring a prompt-only draft preserves image and skill tokens while collapsing text gaps" {
    const alloc = std.testing.allocator;
    const App256 = RestoreComposerFakeApp(256);
    const Rt256 = SubmitRuntime(App256);

    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        app.main_agent.next_image_id = 4;
        const img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, img);
        var draft = try buildPendingPromptDraft(
            alloc,
            1,
            "/model claude [Image #1] $demo",
            &.{img},
            &.{.{ .raw_start = 25, .raw_end = 30, .name = "demo", .path = "/tmp/demo/SKILL.md" }},
        );
        draft.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("[Pasted text #1, 1 line] [Image #4] $demo", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqualStrings("/model claude", app.input_runtime.entities.pasted_blocks.items[0].text);
        try std.testing.expectEqual(entity_spans.Span{ .raw_start = 0, .raw_end = 24 }, app.input_runtime.entities.pasted_blocks.items[0].span);
        try std.testing.expectEqual(@as(usize, 1), app.main_agent.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 4), app.main_agent.pending_images.items[0].id);
        try std.testing.expectEqual(entity_spans.Span{ .raw_start = 25, .raw_end = 35 }, app.input_runtime.entities.image_tokens.items[0].span);
        try std.testing.expectEqual(@as(usize, 36), app.input_runtime.entities.skill_tokens.items[0].raw_start);
        try std.testing.expectEqual(@as(usize, 41), app.input_runtime.entities.skill_tokens.items[0].raw_end);
        try std.testing.expectEqual(@as(usize, 2), app.input_runtime.entities.next_paste_id);
        try std.testing.expectEqual(@as(usize, 5), app.main_agent.next_image_id);
        try expectPendingSnapshotMissing(img.snapshot_path.?);
        var cloned = try std.Io.Dir.openFileAbsolute(std.testing.io, app.main_agent.pending_images.items[0].snapshot_path.?, .{});
        cloned.close(std.testing.io);
    }

    // Adjacent image token without separating whitespace projects without underflow, and \x0b/\x0c stay collapsed.
    {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        app.main_agent.next_image_id = 2;
        const img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, img);
        var draft = try buildPendingPromptDraft(alloc, 2, "[Image #1]/model", &.{img}, &.{});
        draft.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("[Image #2][Pasted text #1, 1 line]", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(entity_spans.Span{ .raw_start = 0, .raw_end = 10 }, app.input_runtime.entities.image_tokens.items[0].span);
        try std.testing.expectEqual(entity_spans.Span{ .raw_start = 10, .raw_end = 34 }, app.input_runtime.entities.pasted_blocks.items[0].span);
        try std.testing.expectEqualStrings("/model", app.input_runtime.entities.pasted_blocks.items[0].text);
    }

    {
        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        var draft = try buildPendingPromptDraft(alloc, 3, "\x0b/model\x0c", &.{}, &.{});
        draft.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("[Pasted text #1, 1 line]", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("\x0b/model\x0c", app.input_runtime.entities.pasted_blocks.items[0].text);
    }
}

test "restoring a prompt-only draft appends with a distinct paste id when the composer already holds a paste" {
    const alloc = std.testing.allocator;
    const App256 = RestoreComposerFakeApp(256);
    var app: App256 = .{ .alloc = alloc };
    defer app.deinit();

    const first_label = "[Pasted text #1, 1 line]";
    try app.input_runtime.edit_state.input.appendSlice(alloc, first_label);
    app.input_runtime.edit_state.cursor = first_label.len;
    try app.input_runtime.entities.pasted_blocks.ensureUnusedCapacity(alloc, 1);
    app.input_runtime.entities.pasted_blocks.appendAssumeCapacity(.{
        .id = 1,
        .text = try alloc.dupe(u8, "earlier"),
        .line_count = 1,
        .span = .{ .raw_start = 0, .raw_end = first_label.len },
    });
    app.input_runtime.entities.next_paste_id = 2;

    var draft = try buildPendingPromptDraft(alloc, 1, "/model claude", &.{}, &.{});
    draft.prompt_only = true;
    app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

    SubmitRuntime(App256).cancelPromptRetryAfterAuthToComposer(&app, app.agent());

    try std.testing.expectEqualStrings("[Pasted text #1, 1 line]\n\n[Pasted text #2, 1 line]", app.input_runtime.edit_state.input.items);
    const blocks = app.input_runtime.entities.pasted_blocks.items;
    try std.testing.expectEqual(@as(usize, 2), blocks.len);
    try std.testing.expectEqual(@as(usize, 1), blocks[0].id);
    try std.testing.expectEqualStrings("earlier", blocks[0].text);
    try std.testing.expectEqual(entity_spans.Span{ .raw_start = 0, .raw_end = 24 }, blocks[0].span);
    try std.testing.expectEqual(@as(usize, 2), blocks[1].id);
    try std.testing.expectEqualStrings("/model claude", blocks[1].text);
    try std.testing.expectEqual(entity_spans.Span{ .raw_start = 26, .raw_end = 50 }, blocks[1].span);
    try std.testing.expectEqual(@as(usize, 3), app.input_runtime.entities.next_paste_id);
}

test "prompt-only restore skips overflow on raw or expanded length and rejects invalid collapse inputs" {
    const alloc = std.testing.allocator;

    // Short text whose 24-byte placeholder exceeds composer_bytes = 20.
    {
        const App20 = RestoreComposerFakeApp(20);
        var app: App20 = .{ .alloc = alloc };
        defer app.deinit();
        var draft = try buildPendingPromptDraft(alloc, 1, "/model", &.{}, &.{});
        draft.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        SubmitRuntime(App20).cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
    }

    // Expanded length exceeds composer_bytes = 42 even when the collapsed raw form (4 + 2 + 35 = 41) fits.
    {
        const App42 = RestoreComposerFakeApp(42);
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(root);
        const snap_dir = try std.Io.Dir.path.join(alloc, &.{ root, "snapshots" });
        defer alloc.free(snap_dir);

        var app: App42 = .{ .alloc = alloc };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "keep");
        app.input_runtime.edit_state.cursor = 4;
        app.main_agent.next_image_id = 2;
        const img = try image_attachments.captureInlineImageBytes(alloc, 1, "image/png", &restore_test_png, snap_dir);
        defer types.freeImageAttachment(alloc, img);
        var draft = try buildPendingPromptDraft(alloc, 2, "[Image #1] /model xxxxxxxxxxxxxxxxxxxx", &.{img}, &.{});
        draft.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = draft, .phase = .awaiting_auth };

        SubmitRuntime(App42).cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("keep", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.pending_images.items.len);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);
        try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.next_paste_id);
        try std.testing.expectEqual(@as(usize, 2), app.main_agent.next_image_id);
        try std.testing.expectEqual(@as(usize, 0), try countSnapshotDirEntries(snap_dir));
    }

    // Whitespace-only draft and invalid/unsorted/overlapping spans fail closed.
    {
        const App256 = RestoreComposerFakeApp(256);
        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        var blank = try buildPendingPromptDraft(alloc, 3, " \t\r\n", &.{}, &.{});
        blank.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = blank, .phase = .awaiting_auth };
        SubmitRuntime(App256).cancelPromptRetryAfterAuthToComposer(&app, app.agent());
        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);

        const bad_cases = [_][]const registered_entities.SkillTokenSpan{
            &.{ .{ .raw_start = 3, .raw_end = 5, .name = "b", .path = "/tmp/b" }, .{ .raw_start = 0, .raw_end = 2, .name = "a", .path = "/tmp/a" } },
            &.{ .{ .raw_start = 0, .raw_end = 3, .name = "a", .path = "/tmp/a" }, .{ .raw_start = 2, .raw_end = 5, .name = "b", .path = "/tmp/b" } },
            &.{.{ .raw_start = 0, .raw_end = 9, .name = "a", .path = "/tmp/a" }},
        };
        for (bad_cases) |skills| {
            var snap: composer_history.Snapshot = .{};
            try snap.text.appendSlice(alloc, "$a $b");
            defer snap.text.deinit(alloc);
            try snap.skill_tokens.appendSlice(alloc, skills);
            defer snap.skill_tokens.deinit(alloc);
            try std.testing.expectError(error.InvalidPasteRange, collapsePreparedText(alloc, &snap, 1));
            try std.testing.expectEqual(@as(usize, 0), snap.pasted_blocks.items.len);
        }
    }
}

test "prompt-only restore fails closed when model_picker_draft is set aside or the agent is off screen" {
    const alloc = std.testing.allocator;

    {
        const App256 = RestoreComposerFakeApp(256);
        const Rt256 = SubmitRuntime(App256);
        var app: App256 = .{ .alloc = alloc };
        defer app.deinit();
        try app.input_runtime.edit_state.input.appendSlice(alloc, "keep");
        app.input_runtime.edit_state.cursor = 4;
        app.input_runtime.setDraftAsideForModelPicker(.google_api_key);

        var blocked = try buildPendingPromptDraft(alloc, 1, "/model claude", &.{}, &.{});
        blocked.prompt_only = true;
        app.main_agent.submission.pending = .{ .draft = blocked, .phase = .awaiting_auth };
        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());

        try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("keep", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.pasted_blocks.items.len);

        const plain = try buildPendingPromptDraft(alloc, 2, "plain", &.{}, &.{});
        app.main_agent.submission.pending = .{ .draft = plain, .phase = .awaiting_auth };
        Rt256.cancelPromptRetryAfterAuthToComposer(&app, app.agent());
        try std.testing.expectEqualStrings("keep\n\nplain", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }

    {
        const composer_stash = @import("../input/composer_stash.zig");
        const InputRuntime = @import("../input/runtime.zig").Runtime;
        const Child = struct {
            agent: agents.Agent = .{},
            screen: struct { draft: composer_stash.State = .{} } = .{},
        };
        const OffScreenInput = struct {
            edit_state: @FieldType(InputRuntime, "edit_state") = .{},
            entities: registered_entities.State = .{},
            picker: @FieldType(InputRuntime, "picker") = .{},
            vertical_navigation: @FieldType(InputRuntime, "vertical_navigation") = .{},
            composer_history: composer_history.State = .{},
            input_limit_rejection: @FieldType(InputRuntime, "input_limit_rejection") = .{},

            pub fn composerHoldsInput(_: *const @This()) bool {
                return false;
            }
            pub fn textReplacementState(_: *@This()) struct {
                pub fn replace(_: @This(), _: std.mem.Allocator, _: []const u8) std.mem.Allocator.Error!void {}
            } {
                return .{};
            }
            pub fn insertionState(_: *@This()) struct {
                pub fn canInsert(_: @This(), _: usize, _: usize) bool {
                    return false;
                }
                pub fn insertSliceBounded(_: @This(), _: std.mem.Allocator, _: []const u8, _: usize) std.mem.Allocator.Error!enum { inserted, limit_exceeded } {
                    return .limit_exceeded;
                }
            } {
                return .{};
            }
        };
        const OffScreenApp = struct {
            alloc: std.mem.Allocator,
            main_agent: agents.Agent = .{},
            main_screen: struct { draft: composer_stash.State = .{} } = .{},
            child_agents: std.ArrayList(*Child) = .empty,
            agent_on_screen: ?*Child = null,
            input_runtime: OffScreenInput = .{},
            shell: struct { render_requests: @import("../../ui/render_request.zig").RenderRequestState = .{} } = .{},
        };
        const OffRt = SubmitRuntime(OffScreenApp);
        var child: Child = .{};
        defer child.screen.draft.deinit(alloc);
        var app: OffScreenApp = .{ .alloc = alloc, .agent_on_screen = &child };
        defer app.main_screen.draft.deinit(alloc);
        try app.main_screen.draft.fillEmpty(alloc, "hidden");

        var blocked = try buildPendingPromptDraft(alloc, 1, "/model claude", &.{}, &.{});
        defer blocked.deinit(alloc);
        blocked.prompt_only = true;
        try OffRt.restorePendingDraftToComposer(&app, &app.main_agent, &blocked);
        try std.testing.expectEqualStrings("hidden", app.main_screen.draft.edit.input.items);

        const plain = try buildPendingPromptDraft(alloc, 2, "plain", &.{}, &.{});
        defer plain.deinit(alloc);
        try OffRt.restorePendingDraftToComposer(&app, &app.main_agent, &plain);
        try std.testing.expectEqualStrings("hidden\n\nplain", app.main_screen.draft.edit.input.items);
    }
}

test "submit, submitExternalPrompt, and submitUserPrompt record prompt_only on pending and held drafts" {
    const alloc = std.testing.allocator;
    const Rt = SubmitRuntime(PromptOnlySubmitFakeApp);

    var app: PromptOnlySubmitFakeApp = .{ .alloc = alloc };
    defer app.deinit();

    try app.loadCollapsedPaste("/model claude");
    try Rt.submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 0), app.command_count);
    try std.testing.expect(app.main_agent.submission.pending.?.draft.prompt_only);

    try app.loadCollapsedPaste("/clear");
    try Rt.submit(&app, 100);
    try std.testing.expectEqual(@as(usize, 0), app.command_count);
    try std.testing.expect(app.main_agent.submission.held.items[0].prompt_only);

    try std.testing.expectEqual(Rt.ExternalPromptResult.applied, try Rt.submitExternalPrompt(&app, app.agent(), "/model claude"));
    try std.testing.expect(app.main_agent.submission.held.items[1].prompt_only);

    try Rt.submitUserPrompt(&app, "Help me choose a setup.");
    try std.testing.expect(!app.main_agent.submission.held.items[2].prompt_only);

    var plain_app: PromptOnlySubmitFakeApp = .{ .alloc = alloc };
    defer plain_app.deinit();
    try plain_app.input_runtime.edit_state.input.appendSlice(alloc, "hello world");
    plain_app.input_runtime.edit_state.cursor = "hello world".len;
    try Rt.submit(&plain_app, 100);
    try std.testing.expect(!plain_app.main_agent.submission.pending.?.draft.prompt_only);
}
