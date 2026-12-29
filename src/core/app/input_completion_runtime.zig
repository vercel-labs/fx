const std = @import("std");
const agents = @import("../agents/agents.zig");
const agent_mentions = @import("../agent_mentions/agent_mentions.zig");
const intercom = @import("../intercom/intercom.zig");
const experiment_build = @import("../config/experiment_build.zig");
const experiments = @import("../config/experiments.zig");
const host_target = @import("../hosts/target.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const edit_contract = @import("../input/editor_state.zig");
const file_picker_path = @import("../input/file_picker_path.zig");
const file_completion_state = @import("../input/file_completion_state.zig");
const horizontal_navigation = @import("../input/horizontal_navigation.zig");
const picker_state = @import("../input/picker_state.zig");
const mention_picker = @import("../input/mention_picker.zig");
const composer_text_replacement = @import("../input/composer_text_replacement.zig");
const recent_files = @import("../input/recent_files.zig");
const change_tracker = @import("../workspace/change_tracker.zig");
const picker_columns = @import("../input/picker_columns.zig");
const core_input_runtime = @import("../input/runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const display_width = @import("../shared/display_width.zig");
const list_window = @import("../shared/list_window.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const command_specs = @import("../slash_commands/command_specs.zig");
const themes = @import("../themes/themes.zig");
const app_monitor_runtime = @import("app_monitor_runtime.zig");
const session_codec = @import("../session/session_codec.zig");
const session_commands = @import("../session/session_commands.zig");
const skill_runtime = @import("../skills/skill_runtime.zig");
const file_index = @import("../workspace/file_index.zig");
const app_workspace_runtime = @import("app_workspace_runtime.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const app_intercom_runtime = @import("app_intercom_runtime.zig");
const app_commands = @import("app_commands.zig");
const composer_menu = @import("composer_menu.zig");
const ComposerMenu = composer_menu.ComposerMenu;
const copy_targets = @import("copy_targets.zig");
const provider_runtime = @import("provider_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const input_limit_feedback = @import("input_limit_feedback.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const ui_input = @import("../../ui/input/runtime.zig");
const visual_layout = @import("../../ui/input/visual_layout.zig");
const input_presentation = @import("../../ui/footer/input_presentation.zig");
const picker_presentation = @import("../../ui/footer/picker_presentation.zig");
const render_input = @import("../../ui/footer/render_input.zig");
const skills_menu_presentation = @import("../../ui/footer/skills_menu_presentation.zig");
const model_menu_presentation = @import("../../ui/footer/model_menu_presentation.zig");
const resume_menu_presentation = @import("../../ui/footer/resume_menu_presentation.zig");
const effort_menu = @import("../input/effort_menu.zig");
const effort_menu_presentation = @import("../../ui/footer/effort_menu_presentation.zig");
const fork_menu_presentation = @import("../../ui/footer/fork_menu_presentation.zig");
const agents_menu_presentation = @import("../../ui/footer/agents_menu_presentation.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const help_menu_presentation = @import("../../ui/footer/help_menu_presentation.zig");
const mcp_host_menu_presentation = @import("../../ui/footer/mcp_host_menu_presentation.zig");
const settings_menu_presentation = @import("../../ui/footer/settings_menu_presentation.zig");
const usage_presentation = @import("../../ui/footer/usage_presentation.zig");
const surface_frame = @import("../../ui/footer/surface_frame.zig");
const footer_paint_plan = @import("../../ui/footer/paint_plan.zig");
const render_request = @import("../../ui/render_request.zig");

pub const FilePickerReceipt = file_completion_state.Receipt;
pub const file_picker_completion_cap: usize = file_completion_state.capacity;
const file_picker_match_span_cap = file_picker_completion_cap * file_index.max_path_len;
const file_picker_path_storage_cap = file_picker_completion_cap * file_index.max_path_len;

const InlineSkillCompletion = struct {
    skill: skill_runtime.Skill,
    suffix: []const u8,
    replace_start: usize,
    replace_end: usize,
};

const InlineSlashCompletion = struct {
    suffix: []const u8,
};

const InlineCompletion = union(enum) {
    skill: InlineSkillCompletion,
    slash: InlineSlashCompletion,

    pub fn suffix(self: InlineCompletion) []const u8 {
        return switch (self) {
            .skill => |completion| completion.suffix,
            .slash => |completion| completion.suffix,
        };
    }
};

pub fn CompletionRuntime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        const FilePickerSelection = struct {
            query: picker_state.FilePickerQuery,
            choice: file_index.SearchResult,
        };

        /// What accepting a folder row does: Tab opens it to list its
        /// contents, Enter selects the folder itself.
        const FolderAction = enum { open, select };

        pub fn slashCompletionCandidateCount(app: *App) usize {
            const prefix = command_specs.slashCompletionPrefix(
                app.slashRegistry(),
                app.input_runtime.edit_state.input.items,
            ) orelse return 0;
            if (comptime @hasField(App, "skills")) {
                return picker_presentation.mixedSlashCompletionCount(
                    app.slashRegistry(),
                    prefix,
                    app.skills.items,
                );
            }
            return command_specs.slashCompletionCount(app.slashRegistry(), prefix);
        }

        fn slashCompletionQueryActive(app: *App, agent: *AppAgent) bool {
            if (app.input_runtime.picker.isInlinePickerHidden(&app.input_runtime.edit_state)) return false;
            if (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) != .slash) return false;
            // Model query always owns this slot. Mid-turn bare `/model` does too;
            // idle bare `/model` still surfaces slash rows.
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active and picker_state.isBareModelCommandAtCursor(&app.input_runtime.edit_state)) return false;
            }
            return command_specs.slashCompletionPrefix(
                app.slashRegistry(),
                app.input_runtime.edit_state.input.items,
            ) != null;
        }

        pub fn slashCompletionCount(app: *App, agent: *AppAgent) usize {
            if (!slashCompletionQueryActive(app, agent)) return 0;
            return slashCompletionCandidateCount(app);
        }

        fn visibleSlashCompletionQueryActive(app: *App, agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return false;
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return false;
            }
            if (hasFileQuery(app)) return false;
            return slashCompletionQueryActive(app, agent);
        }

        /// Returns selectable completions projected by the footer.
        pub fn visibleSlashCompletionCount(app: *App, agent: *AppAgent) usize {
            if (!visibleSlashCompletionQueryActive(app, agent)) return 0;
            return slashCompletionCandidateCount(app);
        }

        pub fn dismissVisibleInlinePicker(app: *App, agent: *AppAgent) bool {
            const kind = visibleInlinePickerKind(app, agent) orelse return false;
            app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, kind);
            // Escaping the picker abandons the columns it had opened, so the
            // next `/provider` starts from the provider column again. After
            // the hide: a key column that closes gives back the draft a
            // worker's key prompt set aside, and that draft's list shows.
            if (kind == .provider) provider_picker_runtime.Runtime(App).abandon(app);
            return true;
        }

        /// The provider picker takes keys with no turn active, or while the
        /// turn's request waits for the person's answer, when a switch ends
        /// that wait (`app_auth_runtime.zig` requestWaitsForAnswer).
        pub fn providerPickerTakesKeys(app: *App, agent: *AppAgent) bool {
            if (!agent.stream.active) return true;
            if (comptime !@hasField(App, "auth")) return false;
            return app_auth_runtime.Runtime(App).requestWaitsForAnswer(app, agent);
        }

        fn visibleInlinePickerKind(app: *App, agent: *AppAgent) ?picker_state.InlinePickerKind {
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return null;
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return null;
            }
            if (comptime agents.hasAgentField(App, "stream")) {
                if (agent.stream.active) {
                    if (hasCopyQuery(app)) return .copy;
                    if (hasModelQuery(app)) return .model;
                    if (providerPickerTakesKeys(app, agent) and provider_picker_runtime.Runtime(App).hasQuery(app)) return .provider;
                    if (hasFileQuery(app)) return .file;
                    if (visibleInlineSlashCompletion(app, agent) != null) return .slash;
                    if (visibleSlashCompletionCount(app, agent) > 0) return .slash;
                    return null;
                }
            }
            if (hasCopyQuery(app)) return .copy;
            if (hasModelQuery(app)) return .model;
            if (provider_picker_runtime.Runtime(App).hasQuery(app)) return .provider;
            if (hasFileQuery(app)) return .file;
            if (visibleInlineCompletion(app, agent)) |completion| {
                return switch (completion) {
                    .skill => .skill,
                    .slash => .slash,
                };
            }
            if (visibleSlashCompletionCount(app, agent) > 0) return .slash;
            return null;
        }

        fn navigateSlashCompletion(app: *App, agent: *AppAgent, delta: i32, count: usize) !void {
            const rows = try slashCompletionVisibleRows(app, agent, count);
            const draft = &app.input_runtime.picker.draft;
            // The arrows move on from the row the list shows, which the
            // `/theme` list starts on before any frame drew it.
            draft.slash_completion_index = slashCompletionIndex(app, agent);
            list_window.advanceSelectionWithin(&draft.slash_completion_index, &draft.slash_completion_window_start, count, delta, rows);
            draft.slash_completion_moved = true;
        }

        /// The row the slash list highlights, which Tab, Enter, the arrows,
        /// and the `/theme` preview all act on: the row the arrows moved to,
        /// or, until they move, the theme in use in an unfiltered `/theme`
        /// list, as `/model` starts on the model in use. A theme in use with
        /// no row, a name whose file does not load or a `light` or `dark`
        /// pin, shows fx's own colors, so the list starts on `fx`. It needs
        /// no frame, so keys that arrive before one act on the same row.
        pub fn slashCompletionIndex(app: *App, agent: *AppAgent) usize {
            const draft = &app.input_runtime.picker.draft;
            const count = visibleSlashCompletionCount(app, agent);
            if (count == 0) return draft.slash_completion_index;
            if (!draft.slash_completion_moved) {
                if (themeListRows(app, count)) |list| {
                    if (list.query.len == 0) {
                        if (list.rowOf(themes.markedValue()) orelse list.rowOf("fx")) |row| return row;
                    }
                }
            }
            return draft.slash_completion_index % count;
        }

        /// The `/theme` list the composer shows: its rows, the one it
        /// highlights, and the filter typed after `/theme `.
        const ThemeList = struct {
            registry: command_specs.SlashRegistry,
            prefix: []const u8,
            count: usize,
            index: usize = 0,
            /// The arrows moved the highlight since the text last changed.
            moved: bool = false,
            query: []const u8,

            /// The theme the highlighted row names. Borrows the registry.
            pub fn highlighted(self: ThemeList) ?[]const u8 {
                return self.nameAt(self.index);
            }

            /// The row that names `name`, or null.
            fn rowOf(self: ThemeList, name: []const u8) ?usize {
                if (name.len == 0) return null;
                for (0..self.count) |row| {
                    if (std.mem.eql(u8, self.nameAt(row) orelse continue, name)) return row;
                }
                return null;
            }

            fn nameAt(self: ThemeList, row: usize) ?[]const u8 {
                const full = command_specs.nthSlashCompletion(self.registry, self.prefix, row) orelse return null;
                return command_specs.themeArgCompletionPrefix(full);
            }
        };

        pub fn themeList(app: *App, agent: *AppAgent) ?ThemeList {
            const count = visibleSlashCompletionCount(app, agent);
            if (count == 0) return null;
            var list = themeListRows(app, count) orelse return null;
            list.index = slashCompletionIndex(app, agent);
            list.moved = app.input_runtime.picker.draft.slash_completion_moved;
            return list;
        }

        /// The `/theme` list's rows, when the composer shows one of `count`
        /// rows, without its highlight.
        fn themeListRows(app: *App, count: usize) ?ThemeList {
            const registry = app.slashRegistry();
            const prefix = command_specs.slashCompletionPrefix(registry, app.input_runtime.edit_state.input.items) orelse return null;
            const query = command_specs.themeArgCompletionPrefix(prefix) orelse return null;
            return .{ .registry = registry, .prefix = prefix, .count = count, .query = query };
        }

        /// Highlights slash list row `row` and scrolls the list to show it,
        /// as the arrows would, without counting as a move.
        pub fn highlightSlashCompletion(app: *App, agent: *AppAgent, row: usize) void {
            const count = visibleSlashCompletionCount(app, agent);
            if (row >= count) return;
            const draft = &app.input_runtime.picker.draft;
            if (draft.slash_completion_index == row) return;
            // Without a footer to measure, the highlight stays where it is.
            const rows = slashCompletionVisibleRows(app, agent, count) catch return;
            draft.slash_completion_index = row;
            draft.slash_completion_window_start = list_window.updateEdgeStart(draft.slash_completion_window_start, count, row, rows);
            app.shell.render_requests.request(.footer);
        }

        /// The rows the footer shows slash completions in now, so the window
        /// moves exactly as the drawn one does.
        fn slashCompletionVisibleRows(app: *App, agent: *AppAgent, count: usize) !u16 {
            const budget = try footerRowBudget(app, agent);
            const prefix = command_specs.slashCompletionPrefix(app.slashRegistry(), app.input_runtime.edit_state.input.items) orelse "";
            return picker_presentation.slashCompletionVisibleRows(prefix, count, app.shell.layout.rows, budget.input_extra, budget.banner_rows);
        }

        /// The rows the footer shows a list picker in now, such as `/model`'s,
        /// `/copy`'s, or `/provider`'s, so the window moves as the drawn one does.
        fn listPickerVisibleRows(app: *App, agent: *AppAgent) !u16 {
            const budget = try footerRowBudget(app, agent);
            return picker_presentation.activeListPickerReservedRows(app.shell.layout.rows, budget.input_extra, budget.banner_rows);
        }

        pub fn routeSlashCompletionMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            const count = visibleSlashCompletionCount(app, agent);
            if (count == 0) return false;
            try navigateSlashCompletion(app, agent, delta, count);
            return true;
        }

        pub fn routeComposerVertical(
            app: *App,
            agent: *AppAgent,
            direction: visual_layout.Direction,
            delta: i32,
            extend_selection: bool,
            page: bool,
        ) !void {
            const row_count = if (page)
                input_presentation.inputRowLimit(app.shell.layout.content_bottom)
            else
                @as(usize, 1);
            const picker_delta = if (page)
                delta * @as(i32, @intCast(@min(row_count, std.math.maxInt(i32))))
            else
                delta;
            if (try routeNonSlashPickerMove(app, agent, picker_delta)) {
                app.input_runtime.vertical_navigation.reset();
                return;
            }

            const scan = if (page)
                ui_input.scanInputCursorRows(
                    &app.input_runtime,
                    direction,
                    row_count,
                    app.shell.layout.cols,
                    agent.pending_images.items,
                )
            else
                ui_input.scanInputCursorVertical(
                    &app.input_runtime,
                    direction,
                    app.shell.layout.cols,
                    agent.pending_images.items,
                );
            const capped = input_presentation.cappedInputRows(
                scan.total_rows,
                app.shell.layout.content_bottom,
                true,
            );
            const visible_slash_count = if (capped.input_extra == 0) visibleSlashCompletionCount(app, agent) else 0;
            if (visible_slash_count > 0) {
                app.input_runtime.vertical_navigation.reset();
                try navigateSlashCompletion(app, agent, picker_delta, visible_slash_count);
                return;
            }

            if (app.input_runtime.vertical_navigation.applyTargetWithSelection(
                &app.input_runtime.edit_state,
                &app.input_runtime.entities,
                if (scan.target) |target| target.raw_offset else null,
                scan.preferred_column,
                extend_selection,
            )) return;

            if (page or extend_selection) return;

            if (direction == .up and app.input_runtime.edit_state.cursor > 0) {
                _ = horizontal_navigation.move(
                    .draft_start,
                    &app.input_runtime.edit_state,
                    &app.input_runtime.entities,
                    &app.input_runtime.vertical_navigation,
                );
            } else if (direction == .up) {
                if (try restoreQueuedSteerToComposer(app, agent)) return;
                try navigatePromptHistory(app, agent, -1);
            } else if (app.input_runtime.edit_state.cursor < app.input_runtime.edit_state.input.items.len) {
                _ = horizontal_navigation.move(
                    .draft_end,
                    &app.input_runtime.edit_state,
                    &app.input_runtime.entities,
                    &app.input_runtime.vertical_navigation,
                );
            } else if (downOpensAgentList(app)) {
                if (comptime @hasDecl(App, "openAgentsMenu")) try app.openAgentsMenu();
            } else {
                try navigatePromptHistory(app, agent, 1);
            }
        }

        /// ↓ in an idle composer, which history has nothing past, opens the
        /// combined agent and monitor list when there is another agent or an
        /// active monitor on the originating instance.
        fn downOpensAgentList(app: *App) bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            const runtime = app_agents_runtime.Runtime(App);
            return runtime.composerIdle(app) and runtime.canOpenMenu(app);
        }

        /// Pulls the newest queued steering prompt the user wrote that still
        /// waits for a boundary back into the empty composer for editing.
        /// Returns false when no steer is retractable, leaving history
        /// navigation to run unchanged. An active history episode keeps its
        /// stashed draft untouched.
        fn restoreQueuedSteerToComposer(app: *App, agent: *AppAgent) !bool {
            if (comptime !agents.hasAgentField(App, "worker")) return false;
            if (comptime !@hasDecl(@TypeOf(agent.worker), "popQueuedSteerForEdit")) return false;
            if (app.input_runtime.edit_state.input.items.len > 0) return false;
            if (app.input_runtime.composer_history.activeIndex() != null) return false;
            const text = (try agent.worker.popQueuedSteerForEdit(std.heap.c_allocator)) orelse return false;
            defer std.heap.c_allocator.free(text);
            try app.input_runtime.edit_state.setText(app.alloc, text);
            app.input_runtime.vertical_navigation.reset();
            app.input_runtime.historyBoundary(app.alloc);
            debug_trace.eventf(
                "input",
                "queued_steer_restored",
                .{},
                "bytes={d}",
                .{text.len},
            );
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn navigatePromptHistory(app: *App, agent: *AppAgent, delta: i32) !void {
            const has_image_id_owner =
                @hasDecl(App, "peekNextImageId") and @hasDecl(App, "nextImageId");
            const first_image_id = if (comptime has_image_id_owner)
                app.peekNextImageId(agent)
            else
                1;
            const max_input_len = if (comptime @hasDecl(App, "input_limits"))
                App.input_limits.composer_bytes
            else if (comptime @hasDecl(App, "input_byte_limit"))
                App.input_byte_limit
            else
                std.math.maxInt(usize);
            const result = app.input_runtime.composer_history.navigate(
                app.alloc,
                delta,
                .{
                    .edit = &app.input_runtime.edit_state,
                    .entities = &app.input_runtime.entities,
                    .picker = &app.input_runtime.picker,
                    .vertical_navigation = &app.input_runtime.vertical_navigation,
                    .input_limit_rejection = &app.input_runtime.input_limit_rejection,
                    .images = &agent.pending_images,
                },
                first_image_id,
                max_input_len,
            ) catch |err| {
                switch (err) {
                    error.FileNotFound,
                    error.AccessDenied,
                    error.MissingImageSnapshot,
                    error.InvalidImageSnapshotDigest,
                    error.ImageSnapshotPathUnsafe,
                    error.NotRegularFile,
                    error.ImageTooLarge,
                    error.ImageSnapshotCorrupt,
                    error.UnsupportedImageType,
                    error.ImageSnapshotMediaTypeMismatch,
                    => {
                        debug_trace.logf(
                            "prompt_history",
                            "event=recall_rejected err={t}",
                            .{err},
                        );
                        return;
                    },
                    else => return err,
                }
            };
            switch (result) {
                .unchanged => {},
                .limit_exceeded => |attempted_bytes| try input_limit_feedback.report(
                    App,
                    app,
                    .composer,
                    attempted_bytes,
                ),
                .moved => |image_count| {
                    app.input_runtime.historyBoundary(app.alloc);
                    if (comptime has_image_id_owner) {
                        for (0..image_count) |offset| {
                            const committed_id = app.nextImageId(agent);
                            std.debug.assert(committed_id == first_image_id + offset);
                        }
                    } else {
                        std.debug.assert(image_count == 0);
                    }
                },
            }
        }

        pub fn routeVisiblePickerMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (try routeNonSlashPickerMove(app, agent, delta)) return true;
            return try routeSlashCompletionMove(app, agent, delta);
        }

        fn routeNonSlashPickerMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (composer_menu.Menus(App).keyMenu(app, agent)) |menu| {
                if (try routeComposerMenuMove(app, agent, menu, delta)) return true;
            }
            if (routeAuthPickerMove(app, agent, delta)) return true;
            // A `$` skill list, which searches with part of the draft.
            if (try routeSkillsMenuMove(app, agent, delta)) return true;
            if (comptime runtime_profile.allows(App, .durable_sessions)) {
                if (try routeForkMenuMove(app, agent, delta)) return true;
            }
            if (hasCopyQuery(app)) {
                const labels = try copyPickerCompletions(app, agent);
                app.input_runtime.picker.draft.copy_completion_index = copyPickerIndex(app, labels);
                app.input_runtime.picker.draft.copy_completion_window_start = copyPickerWindowStart(app, labels.len, app.input_runtime.picker.draft.copy_completion_index);
                app.input_runtime.picker.draft.copy_completion_moved = true;
                navigatePickerOptions(&app.input_runtime.picker.draft.copy_completion_index, &app.input_runtime.picker.draft.copy_completion_window_start, labels.len, delta, try listPickerVisibleRows(app, agent));
                return true;
            }
            if (hasFileQuery(app)) {
                navigateFilePicker(app, agent, delta);
                return true;
            }
            if (hasModelQuery(app)) {
                try navigateModelPicker(app, delta, try listPickerVisibleRows(app, agent));
                return true;
            }
            if (provider_picker_runtime.Runtime(App).hasQuery(app)) {
                if (providerPickerTakesKeys(app, agent)) provider_picker_runtime.Runtime(App).navigate(app, delta, try listPickerVisibleRows(app, agent));
                return true;
            }
            // Mid-turn bare `/model`: consume arrows without slash/skill navigation.
            if (agent.stream.active and picker_state.isBareModelCommandAtCursor(&app.input_runtime.edit_state)) return true;
            return false;
        }

        /// ↑ and ↓ in `menu`, which holds the composer, move its selection.
        /// A session picker moves none while a response streams, so the arrow
        /// goes on to the composer.
        pub fn routeComposerMenuMove(app: *App, agent: *AppAgent, menu: ComposerMenu, delta: i32) !bool {
            return switch (menu) {
                .agents => try routeAgentsMenuMove(app, agent, delta),
                .settings => try routeSettingsMenuMove(app, agent, delta),
                .model => try routeModelMenuMove(app, agent, delta),
                .help => try routeHelpMenuMove(app, agent, delta),
                .effort => try routeEffortMenuMove(app, agent, delta),
                .usage => try routeUsageMenuMove(app, agent, delta),
                .mcp => try routeMcpHostMenuMove(app, agent, delta),
                .monitors => app_monitor_runtime.Runtime(App).moveMenu(app, delta),
                .skills => try routeSkillsMenuMove(app, agent, delta),
                .sessions => if (comptime runtime_profile.allows(App, .durable_sessions))
                    try routeSessionPickerMove(app, agent, delta)
                else
                    false,
            };
        }

        fn routeMcpHostMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !@hasDecl(App, "mcpHostMenuKey")) return false;
            if (!app.mcp.hostMenuActive()) return false;
            // A server's screen moves within the lines the terminal draws.
            syncMcpHostMenuWindow(app, agent);
            try app.mcpHostMenuKey(if (delta < 0) .up else .down);
            return true;
        }

        /// Gives the `/mcp` menu the lines its server screen draws now, so a
        /// move, a tool filter, and a refresh each keep the selection in view
        /// in the lines on screen, also after the terminal changed size.
        /// A closed menu costs nothing: the composer calls this on each edit.
        pub fn syncMcpHostMenuWindow(app: *App, agent: *AppAgent) void {
            if (comptime !@hasDecl(@TypeOf(app.mcp), "fitHostMenuWindow")) return;
            if (!app.mcp.hostMenuActive()) return;
            const budget = inlineMenuRowBudget(app, agent, mcp_host_menu_presentation.max_inline_rows) catch |err| {
                debug_trace.logf("mcp", "MCP menu kept its last window err={t}", .{err});
                return;
            };
            app.mcp.fitHostMenuWindow(mcp_host_menu_presentation.serverWindow(budget));
        }

        fn routeSettingsMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            const menu = &app.input_runtime.settings_menu;
            if (!menu.active) return false;
            const snapshot = app_commands.settingsCatalogSnapshot(app);
            const projection = if (comptime @hasField(App, "model_cache"))
                render_input.settingsMenuWithModels(menu, snapshot, &app.model_cache, app.input_runtime.edit_state.input.items)
            else
                render_input.settingsMenuProjection(menu, snapshot, app.input_runtime.edit_state.input.items);
            if (comptime @hasField(App, "model_cache")) {
                if (app.model_cache.menu.active) {
                    _ = app.model_cache.menu.moveVisibleItems(
                        app.input_runtime.edit_state.input.items,
                        delta,
                        @max(
                            settings_menu_presentation.visibleModelItemsForBudget(
                                projection,
                                app.shell.layout.cols,
                                try inlineMenuRowBudget(app, agent, settings_menu_presentation.max_inline_rows),
                            ),
                            1,
                        ),
                    );
                    return true;
                }
            }
            const visible_items = settings_menu_presentation.visibleNavigationItemsForBudget(
                projection,
                app.shell.layout.cols,
                try inlineMenuRowBudget(app, agent, settings_menu_presentation.max_inline_rows),
            );
            return menu.move(&snapshot, app.input_runtime.edit_state.input.items, delta, visible_items);
        }

        fn routeHelpMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (!app.input_runtime.help_menu.active) return false;
            const projection = render_input.helpMenuProjection(
                &app.input_runtime.help_menu,
                app.slashRegistry(),
                app.input_runtime.edit_state.input.items,
            );
            const visible_items = help_menu_presentation.visibleNavigationItemsForBudget(
                projection,
                app.shell.layout.cols,
                try inlineMenuRowBudget(app, agent, help_menu_presentation.max_inline_rows),
            );
            return app.input_runtime.help_menu.move(
                app.slashRegistry(),
                app.input_runtime.edit_state.input.items,
                delta,
                visible_items,
            );
        }

        fn routeModelMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !@hasField(App, "model_cache")) return false;
            if (!app.model_cache.menu.active) return false;
            const query = app.input_runtime.edit_state.input.items;
            _ = app.model_cache.menu.moveVisibleItems(
                query,
                delta,
                model_menu_presentation.visibleNavigationItemsForBudget(
                    render_input.modelMenuProjection(&app.model_cache, query),
                    try inlineMenuRowBudget(app, agent, model_menu_presentation.max_inline_rows),
                ),
            );
            return true;
        }

        fn routeSessionPickerMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            if (agent.stream.active) return false;
            if (!agent.session_persistence.session_picker.active) return false;
            _ = app_session_runtime.Runtime(App).moveSessionPicker(app, agent, delta, try sessionPickerVisibleItems(app, agent));
            return true;
        }

        /// Moves the agent list's highlight, keeping it in view, and shows
        /// the agent it lands on; ↑ on the first row closes the list.
        pub fn routeAgentsMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !@hasDecl(App, "openAgentsMenu")) return false;
            const runtime = app_agents_runtime.Runtime(App);
            if (!runtime.menuActive(app)) return false;
            return try runtime.moveMenu(app, delta, try inlineMenuRowBudget(app, agent, agents_menu_presentation.max_inline_rows));
        }

        fn routeForkMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return false;
            const menu = &agent.session_persistence.fork_menu;
            if (!menu.active()) return false;
            const row_budget = try inlineMenuRowBudget(app, agent, fork_menu_presentation.max_inline_rows);
            // The move starts from the lines the terminal draws, which differ
            // from `window_start` after it shrinks.
            menu.window_start = fork_menu_presentation.windowStart(app_session_runtime.forkMenuProjection(menu), app.shell.layout.cols, row_budget);
            menu.move(delta);
            menu.window_start = fork_menu_presentation.windowStart(app_session_runtime.forkMenuProjection(menu), app.shell.layout.cols, row_budget);
            return true;
        }

        fn routeEffortMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            const menu = &app.input_runtime.effort_menu;
            if (!menu.active) return false;
            const row_budget = try inlineMenuRowBudget(app, agent, effort_menu_presentation.max_inline_rows);
            // The move starts from the levels the terminal draws.
            menu.window_start = effort_menu_presentation.windowStart(render_input.effortMenuProjection(menu), row_budget);
            menu.move(delta);
            menu.window_start = effort_menu_presentation.windowStart(render_input.effortMenuProjection(menu), row_budget);
            return true;
        }

        fn routeUsageMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            const menu = &app.input_runtime.usage_menu;
            if (!menu.active) return false;
            const query = app.input_runtime.edit_state.input.items;
            const projection = render_input.usageMenuProjection(menu, query);
            const visible_rows = try inlineMenuRowBudget(
                app,
                agent,
                @intCast(@min(usage_presentation.desiredRowCount(projection), std.math.maxInt(u16))),
            );
            const visible_models = std.math.cast(
                u16,
                usage_presentation.visibleModelItems(projection, visible_rows),
            ) orelse std.math.maxInt(u16);
            _ = menu.moveModel(delta, visible_models, query);
            return true;
        }

        fn routeAuthPickerMove(app: *App, agent: *AppAgent, delta: i32) bool {
            if (comptime !@hasField(App, "auth")) return false;
            if (!composer_menu.Menus(App).signInOnTop(app, agent)) return false;
            return app.auth.movePicker(delta);
        }

        fn routeSkillsMenuMove(app: *App, agent: *AppAgent, delta: i32) !bool {
            if (comptime !@hasField(App, "skills")) return false;
            // Each arrow key passes here, so a menu not drawn reads no
            // footer, and its keys go to the composer: a `$` mention can
            // keep the menu open with nothing drawn.
            if (!app.skills.menuVisible(app.input_runtime.edit_state.input.items)) return false;
            return app.skills.moveMenuSelectionVisibleRows(app.input_runtime.edit_state.input.items, delta, try skillsMenuVisibleRows(app, agent));
        }

        fn skillsMenuVisibleRows(app: *App, agent: *AppAgent) !u16 {
            const projection = render_input.skillsMenuProjection(&app.skills, app.input_runtime.edit_state.input.items);
            return skills_menu_presentation.inlineVisibleNavigationRowsForBudget(
                projection,
                try inlineMenuRowBudget(app, agent, input_presentation.max_model_picker_rows + 2),
            );
        }

        fn inlineMenuRowBudget(app: *App, agent: *AppAgent, max_picker_rows: u16) !u16 {
            const budget = try footerRowBudget(app, agent);
            return picker_presentation.inlinePickerRowBudgetCapped(
                app.shell.layout.rows,
                budget.input_extra,
                budget.banner_rows,
                max_picker_rows,
            );
        }

        const FooterRowBudget = struct {
            input_extra: u16,
            banner_rows: u16,
        };

        fn footerRowBudget(app: *App, agent: *AppAgent) !FooterRowBudget {
            const scan = ui_input.scanInputCursorVertical(
                &app.input_runtime,
                .down,
                app.shell.layout.cols,
                agent.pending_images.items,
            );
            const capped = input_presentation.cappedInputRows(
                scan.total_rows,
                app.shell.layout.content_bottom,
                true,
            );
            if (comptime !@hasDecl(@TypeOf(agent.worker), "snapshotSteeringPresentation")) {
                return .{ .input_extra = capped.input_extra, .banner_rows = 0 };
            }
            var steering = try agent.worker.snapshotSteeringPresentation(app.alloc);
            defer steering.deinit(app.alloc);
            if (comptime agents.hasAgentField(App, "submission")) try agent.submission.addHeldToSteering(app.alloc, &steering);
            const requested_banner_rows = render_input.steeringBannerRowsForMessages(
                steering.messages,
                steering.waits_for_boundary,
                app.shell.layout.cols,
            );
            return .{
                .input_extra = capped.input_extra,
                .banner_rows = surface_frame.clampSteeringBannerRows(
                    requested_banner_rows,
                    app.shell.layout.rows,
                    true,
                    footer_paint_plan.composerTopChromeRows(),
                    capped.input_extra,
                ),
            };
        }

        pub fn syncSessionPickerWindowStart(app: *App, agent: *AppAgent) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const picker = &agent.session_persistence.session_picker;
            const query = app.input_runtime.edit_state.input.items;
            const item_count = picker.navigationItemCount(query);
            if (!picker.active or item_count == 0) {
                picker.window_start = 0;
                return;
            }
            picker.syncWindowStart(query, try sessionPickerVisibleItems(app, agent));
        }

        fn sessionPickerVisibleItems(app: *App, agent: *AppAgent) !u16 {
            const picker = &agent.session_persistence.session_picker;
            const projection: render_input.SessionMenuProjection = .{
                .active = picker.active,
                .load_state = picker.load_state,
                .summaries = picker.summaries.items,
                .has_more = picker.has_more,
                .loading_more = picker.loading_more,
                .scope = picker.scope,
                .selected_index = picker.selected,
                .window_start = picker.window_start,
                .query = app.input_runtime.edit_state.input.items,
                .selection_failure = picker.selection_failure,
            };
            return resume_menu_presentation.visibleNavigationItemsForBudget(
                projection,
                try inlineMenuRowBudget(app, agent, resume_menu_presentation.max_inline_rows),
            );
        }

        pub fn hasCopyQuery(app: *App) bool {
            return app.input_runtime.picker.activeCopyPickerQuery(&app.input_runtime.edit_state) != null;
        }

        fn copyReplies(agent: *AppAgent, buffer: [][]const u8) []const []const u8 {
            if (comptime agents.hasAgentField(App, "session")) {
                if (comptime @hasDecl(@TypeOf(agent.session), "copyReplies")) return agent.session.copyReplies(buffer);
            }
            return &.{};
        }

        pub fn copyPickerStale(app: *App, agent: *AppAgent) bool {
            const picker = &app.input_runtime.picker;
            if (picker.draft.copy_snapshot_count == null) return false;
            var buffer: [picker_state.max_copy_replies][]const u8 = undefined;
            return !picker.reconcileCopySnapshot(@intFromPtr(agent), copyReplies(agent, &buffer));
        }

        /// Labels borrow picker storage until the next call or picker deinit.
        pub fn copyPickerCompletions(app: *App, agent: *AppAgent) ![]const []const u8 {
            const query = app.input_runtime.picker.activeCopyPickerQuery(&app.input_runtime.edit_state) orelse return &.{};
            var replies: [picker_state.max_copy_replies][]const u8 = undefined;
            const found = copyReplies(agent, &replies);
            if (!app.input_runtime.picker.reconcileCopySnapshot(@intFromPtr(agent), found)) return &.{};
            const picker = &app.input_runtime.picker;
            if (!picker.copy_completion_cached) {
                const targets = try copy_targets.collect(app.alloc, found);
                defer copy_targets.free(app.alloc, targets);
                return storeCopyPickerLabels(app, targets, query.query);
            }
            return filterCopyPickerLabels(picker, query.query);
        }

        fn storeCopyPickerLabels(app: *App, targets: []const copy_targets.Target, query: []const u8) ![]const []const u8 {
            const picker = &app.input_runtime.picker;
            picker.copy_completion_cached = false;
            picker.copy_completion_storage.clearRetainingCapacity();
            picker.copy_completion_all_labels.clearRetainingCapacity();
            picker.copy_completion_labels.clearRetainingCapacity();
            var bytes: usize = 0;
            for (targets) |target| bytes += target.name.len;
            try picker.copy_completion_storage.ensureTotalCapacity(app.alloc, bytes);
            try picker.copy_completion_all_labels.ensureTotalCapacity(app.alloc, targets.len);
            try picker.copy_completion_labels.resize(app.alloc, targets.len);
            for (targets) |target| {
                const start = picker.copy_completion_storage.items.len;
                picker.copy_completion_storage.appendSliceAssumeCapacity(target.name);
                picker.copy_completion_all_labels.appendAssumeCapacity(picker.copy_completion_storage.items[start..]);
            }
            picker.copy_completion_cached = true;
            return filterCopyPickerLabels(picker, query);
        }

        fn filterCopyPickerLabels(picker: *picker_state.State, query: []const u8) []const []const u8 {
            const labels = picker.copy_completion_labels.items;
            const matching_count = picker_state.filterCompletionLabels(query, picker.copy_completion_all_labels.items, labels);
            return labels[0..matching_count];
        }

        pub fn copyPickerIndex(app: *App, labels: []const []const u8) usize {
            if (labels.len == 0) return 0;
            const picker = &app.input_runtime.picker;
            if (!picker.draft.copy_completion_moved) {
                const query = picker.activeCopyPickerQuery(&app.input_runtime.edit_state).?;
                const text = std.mem.trim(u8, query.query, " \t");
                for (labels, 0..) |label, i| {
                    if (std.ascii.eqlIgnoreCase(text, label)) return i;
                }
            }
            return picker.draft.copy_completion_index % labels.len;
        }

        pub fn copyPickerWindowStart(app: *App, count: usize, index: usize) usize {
            if (!app.input_runtime.picker.draft.copy_completion_moved) {
                return list_window.updateEdgeStart(0, count, index, list_window.default_max_picker_rows);
            }
            return app.input_runtime.picker.draft.copy_completion_window_start;
        }

        pub fn autocompleteCopyPickerSelection(app: *App, agent: *AppAgent) !bool {
            const labels = try copyPickerCompletions(app, agent);
            if (labels.len == 0) return false;
            const name = labels[copyPickerIndex(app, labels)];
            const text = try app.alloc.print("/copy {s}", .{name});
            defer app.alloc.free(text);
            const snapshot_count = app.input_runtime.picker.draft.copy_snapshot_count;
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
            app.input_runtime.picker.draft.copy_snapshot_count = snapshot_count;
            app.shell.render_requests.request(.footer);
            return true;
        }

        pub fn hasModelQuery(app: *App) bool {
            return app.input_runtime.picker.activeModelCommand(&app.input_runtime.edit_state) != null;
        }

        /// The `/model ` or `/effort ` column the composer text is in, read
        /// from the text alone: a model or level counts as picked when the
        /// catalog names it and a space follows it (`picker_columns.modelPlace`).
        pub fn modelPickerQuery(app: *App) ?picker_state.ModelPickerQuery {
            const editor = &app.input_runtime.edit_state;
            const command = app.input_runtime.picker.activeModelCommand(editor) orelse return null;
            const text = editor.input.items;
            if (command.command == .effort) return .{
                .stage = .effort,
                .command = .effort,
                .query = text[command.args_start..],
                .token_start = command.args_start,
            };

            var words: [picker_columns.model_word_count]picker_columns.Word = undefined;
            const word_count = picker_columns.leadingWords(text, command.args_start, &words);
            var facts: picker_columns.ModelWordFacts = .{};
            var model: []const u8 = "";
            var effort: types.ReasoningEffort = .auto;
            var raw: model_capabilities.Capabilities = .{};
            if (words[0].closed) {
                if (catalogModelCompletion(app, text[words[0].start..words[0].end])) |id| {
                    model = id;
                    raw = model_capabilities.resolveForApp(App, app, id);
                    const capabilities = pickerCapabilitiesFrom(id, raw);
                    facts.model_known = true;
                    facts.has_effort = capabilities.reasoning_efforts.len > 0;
                    facts.has_speed = capabilities.supports_fast_mode or capabilities.supports_ultrafast_mode;
                    if (word_count > 1 and words[1].closed) {
                        if (modelLevelNamed(capabilities, text[words[1].start..words[1].end])) |level| {
                            facts.effort_known = true;
                            effort = level;
                        }
                    }
                }
            }
            const place = picker_columns.modelPlace(command.args_start, words[0..word_count], facts);
            return .{
                .stage = place.stage,
                .query = text[place.query_start..],
                .token_start = place.query_start,
                .model = model,
                .effort = effort,
                .capabilities = raw,
            };
        }

        /// The level `word` names in the `/model` effort column of a model
        /// with `capabilities`. A model without levels offers only `default`.
        fn modelLevelNamed(capabilities: model_capabilities.Capabilities, word: []const u8) ?types.ReasoningEffort {
            const level = types.ReasoningEffort.parse(word) orelse return null;
            if (level.isDefault()) return level;
            if (!model_capabilities.reasoningEffortSupported(capabilities, level)) return null;
            return level;
        }

        pub fn hasFileQuery(app: *App) bool {
            if (comptime !runtime_profile.allows(App, .file_index)) return false;
            return app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) != null;
        }

        pub fn visibleInlineSkillCompletion(app: *App, agent: *AppAgent) ?InlineSkillCompletion {
            if (comptime !@hasField(App, "skills")) return null;
            if (!inlineCompletionSurfaceAvailable(app, agent)) return null;
            const editor = &app.input_runtime.edit_state;
            // The suffix draws after the cursor, so as the slash one it shows
            // only at the end of the text, never over the text after it.
            if (editor.cursor != editor.input.items.len) return null;
            if (app.input_runtime.picker.inlinePickerTriggerKind(editor) != .skill) return null;
            const query = app.input_runtime.picker.activeInlineSkillQuery(editor) orelse return null;
            const match = skill_runtime.firstSkillNameCompletion(app.skills.items, query.query) orelse return null;
            if (!inlineSuffixCanRender(app, agent, match.suffix)) return null;
            return .{
                .skill = match.skill,
                .suffix = match.suffix,
                .replace_start = query.dollar_offset,
                .replace_end = query.token_start + query.query.len,
            };
        }

        pub fn visibleInlineSlashCompletion(app: *App, agent: *AppAgent) ?InlineSlashCompletion {
            if (!inlineCompletionSurfaceAvailable(app, agent)) return null;
            if (app.input_runtime.picker.inlinePickerTriggerKind(&app.input_runtime.edit_state) != .slash) return null;
            const query = app.input_runtime.picker.activeInlineSlashQuery(&app.input_runtime.edit_state) orelse return null;
            const command = command_specs.firstSlashCompletion(app.slashRegistry(), query.prefix) orelse return null;
            const suffix = command[query.prefix.len..];
            if (!inlineSuffixCanRender(app, agent, suffix)) return null;
            return .{ .suffix = suffix };
        }

        pub fn visibleInlineCompletion(app: *App, agent: *AppAgent) ?InlineCompletion {
            if (visibleInlineSkillCompletion(app, agent)) |completion| return .{ .skill = completion };
            if (visibleInlineSlashCompletion(app, agent)) |completion| return .{ .slash = completion };
            return null;
        }

        pub fn autocompleteInlineCompletion(app: *App, agent: *AppAgent, max_input_len: usize) !edit_contract.InsertResult {
            const completion = visibleInlineCompletion(app, agent) orelse return .inactive;
            return switch (completion) {
                .skill => |skill| bindInlineSkillCompletion(app, skill, max_input_len),
                .slash => |slash| app.input_runtime.insertionState().insertSliceBounded(
                    app.alloc,
                    slash.suffix,
                    max_input_len,
                ),
            };
        }

        fn bindInlineSkillCompletion(
            app: *App,
            completion: InlineSkillCompletion,
            max_input_len: usize,
        ) !edit_contract.InsertResult {
            const inserted_len = app.input_runtime.entities.skillTokenInsertedLen(
                app.input_runtime.edit_state.input.items,
                completion.replace_end,
                completion.skill.name,
            );
            if (!app.input_runtime.insertionState().canReplaceRange(
                completion.replace_start,
                completion.replace_end,
                inserted_len,
                max_input_len,
            )) {
                return .limit_exceeded;
            }

            try app.input_runtime.skillBindingState().bindSkillToken(
                app.alloc,
                completion.replace_start,
                completion.replace_end,
                completion.skill.name,
                completion.skill.path,
                skill_runtime.skillDisplaySource(app.skills.items, completion.skill),
            );
            app.input_runtime.picker.resetInlinePickerEpisode();
            return .inserted;
        }

        fn inlineSuffixCanRender(app: *App, agent: *AppAgent, suffix: []const u8) bool {
            if (comptime !@hasField(@TypeOf(app.shell), "layout")) return false;
            const terminal_cols = app.shell.layout.cols;
            if (terminal_cols == 0) return false;

            const cursor = visual_layout.cursorPointAt(.{
                .input = app.input_runtime.edit_state.input.items,
                .cursor = app.input_runtime.edit_state.cursor,
                .terminal_cols = terminal_cols,
                .images = if (comptime agents.hasAgentField(App, "pending_images"))
                    agent.pending_images.items
                else
                    &.{},
                .pasted_blocks = app.input_runtime.entities.pasted_blocks.items,
                .image_tokens = app.input_runtime.entities.image_tokens.items,
                .skill_tokens = app.input_runtime.entities.skill_tokens.items,
            }, app.input_runtime.edit_state.cursor);
            const used_cells = visual_layout.inputPrefix(cursor.row_index).cell_width +| cursor.content_column;
            const available_cells = @as(usize, terminal_cols) -| used_cells;
            const first_unit = display_width.displayUnitAt(suffix, 0);
            return first_unit.byte_len > 0 and
                first_unit.cell_width > 0 and
                first_unit.cell_width <= available_cells;
        }

        fn inlineCompletionSurfaceAvailable(app: *App, agent: *AppAgent) bool {
            if (comptime agents.hasAgentField(App, "question_prompt")) {
                if (agent.question_prompt.isActive()) return false;
            }
            if (comptime agents.hasAgentField(App, "approval_prompt")) {
                if (agent.approval_prompt.isActive()) return false;
            }
            if (catalogMenuOwnsSurface(app, agent)) return false;
            return true;
        }

        /// A menu that holds the composer, or a `$` skill list on screen,
        /// draws in the footer where an inline completion would.
        fn catalogMenuOwnsSurface(app: *App, agent: *AppAgent) bool {
            if (composer_menu.Menus(App).active(app, agent) != null) return true;
            if (comptime @hasField(App, "skills")) {
                if (comptime @hasField(@TypeOf(app.skills), "menu")) {
                    if (app.skills.menuVisible(app.input_runtime.edit_state.input.items)) return true;
                }
            }
            return false;
        }

        fn fileScopeEpoch(app: *const App) u64 {
            if (comptime @hasDecl(App, "fileCompletionScopeEpoch")) return app.fileCompletionScopeEpoch();
            return 0;
        }

        fn filePickerEligible(app: *App, agent: *AppAgent) bool {
            if (comptime !runtime_profile.allows(App, .file_index)) return false;
            if (comptime agents.hasAgentField(App, "question_prompt")) if (agent.question_prompt.isActive()) return false;
            if (comptime agents.hasAgentField(App, "approval_prompt")) if (agent.approval_prompt.isActive()) return false;
            if (comptime @hasField(App, "auth")) {
                if (comptime @hasDecl(@TypeOf(app.auth), "pickerView")) if (app.auth.pickerView().active) return false;
            }
            if (comptime @hasField(App, "shell")) {
                if (comptime @hasDecl(@TypeOf(app.shell), "fullTranscriptActive")) if (app.shell.fullTranscriptActive()) return false;
            }
            return !catalogMenuOwnsSurface(app, agent);
        }

        inline fn mentionPickerSupported() bool {
            return comptime experiment_build.native and app_intercom_runtime.supported and
                @hasField(App, "intercom") and @FieldType(App, "intercom") != void and
                !host_target.is_wasm;
        }

        inline fn mentionPickerEnabled(app: *App) bool {
            if (comptime !mentionPickerSupported()) return false;
            return experiments.on(.walkie_talkie) and app.intercom.enabled;
        }

        pub fn reconcileFilePicker(app: *App, agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            const picker = &app.input_runtime.picker;
            const query = picker.activeFilePickerQuery(&app.input_runtime.edit_state);
            var decoded_storage: [file_index.max_path_len]u8 = undefined;
            const indexed = if (query) |q| blk: {
                const decoded = q.decoded_query(&decoded_storage) catch break :blk true;
                break :blk fileCompletionsDependOnIndex(app, decoded);
            } else true;
            const query_changed = picker.draft.file_completion.reconcile(query, fileScopeEpoch(app), indexed);
            if (query_changed) picker.resetFilePickerIndex();
            const eligible = filePickerEligible(app, agent);
            if (comptime mentionPickerSupported()) {
                if (mentionPickerEnabled(app)) {
                    const mention_at: ?usize = if (eligible) (if (query) |q| q.at_offset else null) else null;
                    if (query_changed) {
                        picker.draft.mention_highlight = .top;
                        picker.draft.mention_window_start = 0;
                    }
                    picker.reconcileMentionList(mention_at);
                    app_intercom_runtime.Runtime(App).requestPeerScan(app, mention_at, viewerSessionId(app, agent));
                }
            }
            if (!eligible) picker.draft.file_completion.distrust();
            if (comptime @hasDecl(App, "reconcileDirectoryCompletion")) app.reconcileDirectoryCompletion(eligible);
            if (comptime @hasField(App, "shell")) {
                if (comptime @hasField(@TypeOf(app.shell), "render_requests")) {
                    if (app.shell.render_requests.resizeLifecyclePending()) picker.draft.file_completion.distrust();
                }
                if (comptime @hasField(@TypeOf(app.shell), "terminal_reset_pending")) {
                    if (app.shell.terminal_reset_pending or app.shell.terminal_dimensions_invalid) picker.draft.file_completion.distrust();
                }
            }
        }

        pub fn collectFilePickerFacts(app: *App, agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            if (comptime mentionPickerSupported()) {
                if (mentionPickerEnabled(app)) app_intercom_runtime.Runtime(App).collectPeerScan(app);
            }
            reconcileFilePicker(app, agent);
            app.harvestDirectoryCompletion(filePickerEligible(app, agent));
        }

        /// Returns true while the frame for a keystroke that started a folder
        /// listing should wait for its rows, so they paint together.
        pub fn holdFrameForFileListing(app: *App, agent: *AppAgent, now_ms: i64) bool {
            if (comptime !runtime_profile.allows(App, .file_index)) return false;
            app.harvestDirectoryCompletion(filePickerEligible(app, agent));
            const picker = &app.input_runtime.picker;
            const state = &picker.draft.file_completion;
            // A lookup that found no folder goes to the index now, so this
            // frame paints the index rows and not a loading row.
            if (state.folder_missing and state.lookup_dirty) prepareFilePicker(app, agent);
            if (!state.active) {
                picker.file_listing_wait = .{};
                return false;
            }
            const in_flight = !state.indexed and state.directory_request != null;
            const was_holding = picker.file_listing_wait.active(now_ms);
            const hold = picker.file_listing_wait.hold(in_flight, now_ms);
            if (was_holding and !hold and in_flight) {
                debug_trace.logf("input", "file picker painted before folder listing request={d}", .{state.directory_request.?});
            }
            return hold;
        }

        /// For the first tick of every folder listing, the event loop checks
        /// back every millisecond instead of every tick. A listing that
        /// finishes in that time is seen at once, which also turns waiting
        /// back on after a slow folder.
        pub fn fileListingHoldPending(app: *const App, now_ms: i64) bool {
            if (comptime !runtime_profile.allows(App, .file_index)) return false;
            return app.input_runtime.picker.file_listing_wait.measuring(now_ms);
        }

        /// The sole acquisition boundary. Called after input batching, never by
        /// painters, navigation or acceptance. Directory work is scheduled, not run.
        pub fn prepareFilePicker(app: *App, agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            reconcileFilePicker(app, agent);
            const picker = &app.input_runtime.picker;
            const state = &picker.draft.file_completion;
            if (!state.active or !filePickerEligible(app, agent)) return;
            // A folder lookup leaves the request pending, so an index search
            // that follows a missing folder refreshes as an index query does.
            if (state.refresh_requested and state.searchesIndex()) {
                state.refresh_requested = false;
                const recent = recentFiles(app, agent);
                picker.setRecentFiles(app.alloc, &recent);
                var refresh = true;
                if (!picker.file_picker_episode_seen) {
                    picker.file_picker_episode_seen = true;
                    if (comptime @hasDecl(App, "isFileIndexLoading")) refresh = !app.isFileIndexLoading();
                }
                if (refresh) {
                    if (comptime @hasDecl(App, "refreshFileIndex")) app.refreshFileIndex();
                }
            }
            var source: file_index.ReadableRevision = .{ .scope_epoch = fileScopeEpoch(app), .state = .ready };
            if (state.searchesIndex()) {
                if (comptime @hasDecl(App, "fileCompletionRevision")) {
                    source = app.fileCompletionRevision();
                } else {
                    if (comptime @hasDecl(App, "isFileIndexLoading")) {
                        if (app.isFileIndexLoading()) source.state = .loading;
                    }
                    if (comptime @hasDecl(App, "isFileIndexFailed")) {
                        if (app.isFileIndexFailed()) source.state = .failed;
                    }
                }
            }
            if (!state.needsLookup(source)) return;
            const query = picker.activeFilePickerQuery(&app.input_runtime.edit_state) orelse return;
            var decoded_storage: [file_index.max_path_len]u8 = undefined;
            const decoded = query.decoded_query(&decoded_storage) catch {
                state.stage(app.alloc, source, .unavailable, null);
                return;
            };
            if (decoded.len > file_index.max_path_len or source.scope_epoch != fileScopeEpoch(app)) {
                state.stage(app.alloc, source, .unavailable, null);
                return;
            }
            if (!state.searchesIndex()) {
                app.prepareDirectoryCompletion();
                return;
            }
            var results: [file_picker_completion_cap]file_index.SearchResult = undefined;
            var spans: [file_picker_match_span_cap]file_index.MatchSpan = undefined;
            var paths: [file_picker_path_storage_cap]u8 = undefined;
            const lookup = if (comptime @hasDecl(App, "fileCompletionsAtRevision"))
                app.fileCompletionsAtRevision(source, decoded, &results, &spans, &paths)
            else
                app.fileCompletions(decoded, &results, &spans, &paths);
            const count = lookup catch |err| {
                debug_trace.logf("input", "file picker preparation failed err={t}", .{err});
                state.stage(app.alloc, source, .unavailable, null);
                return;
            };
            const status: file_completion_state.Status = if (count > 0) .ready else switch (source.state) {
                .loading => .loading,
                .failed => .unavailable,
                .idle, .ready => .empty,
            };
            const rows = file_completion_state.Rows.copy(app.alloc, results[0..count]) catch |err| {
                debug_trace.logf("input", "file picker result copy failed err={t}", .{err});
                state.stage(app.alloc, source, .unavailable, null);
                return;
            };
            state.stage(app.alloc, source, status, rows);
            debug_trace.logf("input", "file picker prepared revision={d} count={d} indexed={}", .{ state.next_revision -% 1, count, state.searchesIndex() });
            app.shell.render_requests.request(.footer);
        }

        /// The files fx edited in this chat and the ones the latest prompts
        /// mention, which the picker lists first until it closes.
        fn recentFiles(app: *App, agent: *AppAgent) recent_files.RecentFiles {
            if (comptime !@hasField(App, "workspace_root")) return .{};
            var prompt_storage: [recent_files.max_recent_prompts][]const u8 = undefined;
            const prompts = recentPrompts(app, &prompt_storage);
            if (comptime !agents.hasAgentField(App, "change_tracker")) return recent_files.collect(app.workspace_root, prompts, &.{});
            var edit_storage: [change_tracker.ChangeTracker.max_listed_paths][]const u8 = undefined;
            const edits = agent.change_tracker.lockPaths(&edit_storage);
            defer agent.change_tracker.unlockPaths();
            return recent_files.collect(app.workspace_root, prompts, edits);
        }

        /// The newest prompts in the composer history, oldest first.
        fn recentPrompts(app: *App, storage: *[recent_files.max_recent_prompts][]const u8) []const []const u8 {
            if (comptime !@hasField(@TypeOf(app.input_runtime), "composer_history")) return &.{};
            const history = &app.input_runtime.composer_history;
            const count = history.count();
            const first = count -| storage.len;
            for (first..count, storage[0 .. count - first]) |entry_index, *prompt| prompt.* = history.entryText(entry_index) orelse "";
            return storage[0 .. count - first];
        }

        pub fn filePickerView(app: *App) file_completion_state.View {
            if (comptime !runtime_profile.allows(App, .file_index)) return .{};
            const picker = &app.input_runtime.picker;
            return picker.draft.file_completion.view(picker.draft.file_completion_index, picker.draft.file_completion_window_start);
        }

        pub fn acknowledgeFilePicker(app: *App, agent: *AppAgent, receipt: FilePickerReceipt) void {
            if (comptime !runtime_profile.allows(App, .file_index)) return;
            if (!filePickerEligible(app, agent)) return;
            const picker = &app.input_runtime.picker;
            picker.draft.file_completion.acknowledge(app.alloc, receipt, &picker.draft.file_completion_index, &picker.draft.file_completion_window_start);
        }

        pub fn distrustFilePicker(app: *App) void {
            if (comptime runtime_profile.allows(App, .file_index)) app.input_runtime.picker.draft.file_completion.distrust();
        }

        const MentionView = struct {
            rows: []const mention_picker.AgentRow = &.{},
            order: mention_picker.Order = .{ .before = &.{}, .after = &.{} },
            highlighted: ?usize = null,
            stale_agent: bool = false,
            file_count: usize = 0,
        };

        fn viewerSessionId(app: *App, agent: *AppAgent) ?[]const u8 {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return null;
            if (comptime agents.hasAgentField(App, "role") and agents.hasAgentField(App, "root_instance")) {
                if (agent.role == .subagent) {
                    const root = agent.root_instance orelse &app.main_agent;
                    return app_session_runtime.Runtime(App).activeSessionId(root);
                }
            }
            return app_session_runtime.Runtime(App).activeSessionId(agent);
        }

        fn viewerPermissionMode(app: *App, agent: *AppAgent) types.PermissionMode {
            if (comptime agents.hasAgentField(App, "permission_mode")) {
                if (comptime agents.hasAgentField(App, "role") and agents.hasAgentField(App, "root_instance")) {
                    if (agent.role == .subagent) {
                        if (agent.root_instance) |root| return root.permission_mode orelse .ask;
                        return app.main_agent.permission_mode orelse .ask;
                    }
                }
                return agent.permission_mode orelse .ask;
            }
            if (comptime @hasField(App, "permission_engine") and @hasField(@FieldType(App, "permission_engine"), "mode")) {
                return app.permission_engine.mode;
            }
            return .ask;
        }

        fn mentionVisibleRows(app: *App, agent: *AppAgent) u16 {
            if (comptime @hasField(App, "shell") and @hasField(@FieldType(App, "shell"), "layout") and agents.hasAgentField(App, "worker")) {
                const budget = footerRowBudget(app, agent) catch return picker_presentation.filePickerReservedRows(app.shell.layout.rows, 0, 0);
                return picker_presentation.filePickerReservedRows(app.shell.layout.rows, budget.input_extra, budget.banner_rows);
            }
            return picker_presentation.filePickerReservedRows(40, 0, 0);
        }

        fn mentionPickerView(app: *App, agent: *AppAgent) MentionView {
            if (comptime !mentionPickerSupported()) return .{};
            if (!mentionPickerEnabled(app)) return .{};
            const picker = &app.input_runtime.picker;
            const query = picker.activeFilePickerQuery(&app.input_runtime.edit_state) orelse return .{};
            if (!filePickerEligible(app, agent)) return .{};
            var decoded_storage: [file_index.max_path_len]u8 = undefined;
            const typed = query.decoded_query(&decoded_storage) catch query.query;
            if (std.mem.findScalar(u8, typed, '/') != null) return .{};

            if (comptime @hasField(App, "child_agents")) {
                app_agents_runtime.Runtime(App).mentionRows(app, agent, &picker.agent_rows) catch |err| {
                    debug_trace.logf("input", "agent rows unavailable err={t}", .{err});
                    picker.agent_rows.clearRetainingCapacity();
                };
            } else {
                picker.agent_rows.clearRetainingCapacity();
            }
            if (comptime agents.hasAgentField(App, "role")) {
                filterMentionRowsForRole(&picker.agent_rows, agent.role);
            }

            const viewer_id = viewerSessionId(app, agent);
            const viewer_host = app_intercom_runtime.Runtime(App).currentHost(app);
            const viewer_mode = viewerPermissionMode(app, agent);
            const workspace_root: []const u8 = if (comptime @hasField(App, "workspace_root")) app.workspace_root else "";
            const dup_ordinals = [_][]const u8{ "#1", "#2", "#3", "#4", "#5", "#6", "#7", "#8", "#9" };
            const all_peers = app_intercom_runtime.Runtime(App).cachedPeers(app);
            for (all_peers, 0..) |peer, peer_idx| {
                if (viewer_id) |own| if (std.mem.eql(u8, own, peer.id)) continue;
                if (viewer_host.len > 0 and !std.mem.eql(u8, viewer_host, peer.host)) continue;
                const mention = if (peer.mention_token.len > 0) peer.mention_token else peer.handle;
                if (!agent_mentions.isPeerMentionLabel(mention)) continue;
                const same_folder = workspace_root.len > 0 and std.mem.eql(u8, peer.folder, workspace_root);
                const folder_base = std.Io.Dir.path.basename(peer.folder);
                const folder_label = if (same_folder) "" else if (folder_base.len > 0) folder_base else peer.folder;
                const state_label = if (std.mem.eql(u8, peer.state_label, "idle")) "" else peer.state_label;
                var same_name_total: usize = 0;
                var same_name_before: usize = 0;
                for (all_peers, 0..) |other, other_idx| {
                    if (viewer_id) |own| if (std.mem.eql(u8, own, other.id)) continue;
                    if (viewer_host.len > 0 and !std.mem.eql(u8, viewer_host, other.host)) continue;
                    const other_mention = if (other.mention_token.len > 0) other.mention_token else other.handle;
                    if (!intercom.titlesMatchNormalized(mention, other_mention)) continue;
                    const other_same = workspace_root.len > 0 and std.mem.eql(u8, other.folder, workspace_root);
                    const other_base = std.Io.Dir.path.basename(other.folder);
                    const other_folder = if (other_same) "" else if (other_base.len > 0) other_base else other.folder;
                    if (!std.mem.eql(u8, folder_label, other_folder)) continue;
                    same_name_total += 1;
                    if (other_idx < peer_idx) same_name_before += 1;
                }
                const title = if (same_name_total > 1)
                    (if (same_name_before < dup_ordinals.len) dup_ordinals[same_name_before] else "#+")
                else
                    "";
                picker.agent_rows.append(app.alloc, .{
                    .id = peer.id,
                    .mention = mention,
                    .kind = .peer,
                    .folder = folder_label,
                    .same_folder = same_folder,
                    .state = state_label,
                    .full_access_mismatch = mention_picker.isFullAccessMismatch(types.PermissionMode.parse(peer.mode), viewer_mode),
                    .title = title,
                    .activity_ms = peer.activity_ms,
                }) catch |err| {
                    debug_trace.logf("input", "peer rows truncated err={t}", .{err});
                    break;
                };
            }

            const rows = picker.agent_rows.items;
            picker.agent_order.resize(app.alloc, rows.len) catch return .{
                .stale_agent = picker.draft.mention_highlight == .agent,
            };
            var path_storage: [file_completion_state.capacity][]const u8 = undefined;
            const file_items = filePickerView(app).items;
            const shown_files = file_items[0..@min(file_items.len, path_storage.len)];
            for (shown_files, path_storage[0..shown_files.len]) |item, *path| path.* = item.path;
            const best_file_class = mention_picker.bestFileClass(path_storage[0..shown_files.len], typed);
            const listed = mention_picker.order(rows, typed, file_items.len > 0, best_file_class, picker.agent_order.items);
            var view: MentionView = .{ .rows = rows, .order = listed, .file_count = file_items.len };
            switch (picker.draft.mention_highlight) {
                .top => view.highlighted = if (listed.before.len > 0 or (file_items.len == 0 and listed.count() > 0)) 0 else null,
                .files => view.highlighted = if (file_items.len == 0 and listed.count() > 0) 0 else null,
                .agent => |key| {
                    view.highlighted = listed.placeOf(rows, &key);
                    view.stale_agent = view.highlighted == null;
                },
            }
            return view;
        }

        /// Returns the flat-list mention rows the footer draws beside the `@`
        /// file rows. Borrows `picker.agent_rows_shown` until the next call.
        pub fn mentionFooterRows(app: *App, agent: *AppAgent) picker_presentation.MentionRows {
            if (comptime !mentionPickerSupported()) return .{};
            const view = mentionPickerView(app, agent);
            if (view.order.count() == 0) return .{ .stale_agent = view.stale_agent };
            const picker = &app.input_runtime.picker;
            const shown = &picker.agent_rows_shown;
            shown.clearRetainingCapacity();
            shown.ensureTotalCapacity(app.alloc, view.order.count()) catch return .{ .stale_agent = view.stale_agent };
            for (0..view.order.count()) |place| shown.appendAssumeCapacity(view.rows[view.order.at(place)]);
            const before = view.order.before.len;
            const window_start = if (view.file_count == 0) blk: {
                const updated = picker_presentation.updateEdgeScrollPickerWindowStart(
                    picker.draft.mention_window_start,
                    view.order.count(),
                    view.highlighted orelse 0,
                    mentionVisibleRows(app, agent),
                );
                picker.draft.mention_window_start = updated;
                break :blk updated;
            } else 0;
            return .{
                .agents_before = shown.items[0..before],
                .agents_after = shown.items[before..],
                .agent_selected = view.highlighted,
                .window_start = window_start,
                .stale_agent = view.stale_agent,
            };
        }

        fn insertMentionRow(app: *App, agent: *AppAgent, row: mention_picker.AgentRow, max_input_len: usize) !edit_contract.InsertResult {
            const query = app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) orelse return .inactive;
            if (!file_picker_path.isRepresentable(row.mention) or row.mention.len > agent_mentions.max_id_bytes) return .inactive;
            if (row.kind.isPeer() and (!agent_mentions.isPeerMentionLabel(row.mention) or !agent_mentions.validId(row.id))) return .inactive;
            if (!row.kind.isPeer() and row.kind == .parent and !agent_mentions.isAgentName(row.mention)) return .inactive;

            const items = app.input_runtime.edit_state.input.items;
            const replace_start = query.at_offset;
            const replace_end = query.replace_end;
            const tail = items[replace_end..];
            const reuses_terminator = tail.len > 0 and picker_state.isFilePickerTerminator(tail[0]);
            const adds_terminator = !reuses_terminator;

            var buf: [1 + agent_mentions.max_id_bytes + 1]u8 = undefined;
            buf[0] = '@';
            @memcpy(buf[1..][0..row.mention.len], row.mention);
            var len: usize = 1 + row.mention.len;
            const separator_offset = replace_start + len;
            if (adds_terminator) {
                buf[len] = ' ';
                len += 1;
            }
            const cursor_after = replace_start + len + @intFromBool(reuses_terminator);
            const result = try app.input_runtime.replacementState(&agent.pending_images).replaceRangeBounded(
                app.alloc,
                .{ .start = replace_start, .end = replace_end },
                buf[0..len],
                cursor_after,
                max_input_len,
            );
            if (result == .inserted) {
                if (adds_terminator) {
                    app.input_runtime.entities.markFileCompletionSeparator(
                        app.input_runtime.edit_state.input.items,
                        app.input_runtime.edit_state.cursor,
                        separator_offset,
                    );
                }
                if (comptime mentionPickerSupported()) {
                    if (row.kind == .peer) {
                        const bound = app.input_runtime.entities.bindPeerMention(app.alloc, .{
                            .start = replace_start,
                            .len = 1 + row.mention.len,
                            .relation = .peer,
                            .id = row.id,
                            .label = row.mention,
                        }) catch |err| blk: {
                            debug_trace.logf("input", "peer mention bind failed err={t}", .{err});
                            break :blk false;
                        };
                        if (!bound) debug_trace.logf("input", "peer mention stayed plain reason=cap_or_invalid", .{});
                    }
                }
                app.input_runtime.picker.resetInlinePickerEpisode();
                if (comptime mentionPickerSupported()) app_intercom_runtime.Runtime(App).requestPeerScan(app, null, null);
                debug_trace.logf("input", "mention inserted kind={s} name_bytes={d}", .{ @tagName(row.kind), row.mention.len });
            }
            return result;
        }

        fn navigateFilePicker(app: *App, agent: *AppAgent, delta: i32) void {
            reconcileFilePicker(app, agent);
            if (!filePickerEligible(app, agent)) return;
            const picker = &app.input_runtime.picker;
            const files = &picker.draft.file_completion;
            if (comptime mentionPickerSupported()) {
                if (mentionPickerEnabled(app)) {
                    const view = mentionPickerView(app, agent);
                    if (view.order.count() > 0) {
                        switch (mention_picker.step(view.order, view.file_count, view.highlighted, picker.draft.file_completion_index, delta)) {
                            .agent => |place| {
                                picker.draft.mention_highlight = if (mention_picker.AgentKey.of(view.rows[view.order.at(place)])) |key| .{ .agent = key } else .files;
                                if (view.file_count == 0) {
                                    picker.draft.mention_window_start = picker_presentation.updateEdgeScrollPickerWindowStart(
                                        picker.draft.mention_window_start,
                                        view.order.count(),
                                        place,
                                        mentionVisibleRows(app, agent),
                                    );
                                }
                            },
                            .within_files => {
                                picker.draft.mention_highlight = .files;
                                files.navigate(&picker.draft.file_completion_index, &picker.draft.file_completion_window_start, delta);
                            },
                            .first_file, .last_file => {
                                picker.draft.mention_highlight = .files;
                                files.rejectSelection();
                                files.navigate(&picker.draft.file_completion_index, &picker.draft.file_completion_window_start, delta);
                            },
                        }
                        return;
                    }
                    picker.draft.mention_highlight = .files;
                }
            }
            files.navigate(&picker.draft.file_completion_index, &picker.draft.file_completion_window_start, delta);
        }

        pub fn autocompleteFilePickerSelection(app: *App, agent: *AppAgent, max_input_len: usize) !edit_contract.InsertResult {
            if (comptime !runtime_profile.allows(App, .file_index)) return .inactive;
            reconcileFilePicker(app, agent);
            if (!filePickerEligible(app, agent)) return .inactive;
            if (comptime mentionPickerSupported()) {
                if (mentionPickerEnabled(app)) {
                    const view = mentionPickerView(app, agent);
                    if (view.stale_agent) {
                        debug_trace.logf("input", "mention autocomplete refused reason=row_gone", .{});
                        app.input_runtime.picker.draft.mention_highlight = .top;
                        app.shell.render_requests.request(.footer);
                        return .inactive;
                    }
                    if (view.highlighted) |place| return try insertMentionRow(app, agent, view.rows[view.order.at(place)], max_input_len);
                }
            }
            const selection = resolveFilePickerSelection(app) orelse {
                const picker = &app.input_runtime.picker;
                const status = filePickerView(app).status;
                if (status != .loading and (status == .unavailable or status == .stale or picker.draft.file_completion.selection_missing)) picker.draft.file_completion.retry();
                app.shell.render_requests.request(.footer);
                return .inactive;
            };
            return applyFilePickerSelection(app, agent, selection, max_input_len, .open);
        }

        fn resolveFilePickerSelection(app: *App) ?FilePickerSelection {
            const picker = &app.input_runtime.picker;
            const query = picker.activeFilePickerQuery(&app.input_runtime.edit_state) orelse return null;
            const choice = picker.draft.file_completion.selected(picker.draft.file_completion_index) orelse return null;
            return .{ .query = query, .choice = choice };
        }

        fn applyFilePickerSelection(
            app: *App,
            agent: *AppAgent,
            selection: FilePickerSelection,
            max_input_len: usize,
            folder_action: FolderAction,
        ) !edit_contract.InsertResult {
            if (!file_picker_path.isRepresentable(selection.choice.path)) {
                debug_trace.logf("input", "file picker rejected unrepresentable selection bytes={d}", .{selection.choice.path.len});
                app.input_runtime.picker.resetFilePickerIndex();
                return .inactive;
            }
            const indexed = app.input_runtime.picker.draft.file_completion.searchesIndex();
            if (!isCurrentFileCompletion(app, indexed, selection.choice.path, selection.choice.kind)) {
                debug_trace.logf("input", "file picker rejected stale selection bytes={d} kind={s}", .{ selection.choice.path.len, @tagName(selection.choice.kind) });
                app.input_runtime.picker.draft.file_completion.rejectSelection();
                return .inactive;
            }

            const items = app.input_runtime.edit_state.input.items;
            const replace_start = selection.query.at_offset;
            const replace_end = selection.query.replace_end;
            const tail = items[replace_end..];
            const reuses_terminator = tail.len > 0 and picker_state.isFilePickerTerminator(tail[0]);
            const is_directory = selection.choice.kind == .directory;
            const opens_directory = is_directory and folder_action == .open;
            const adds_terminator = !opens_directory and !reuses_terminator;
            // An opened folder stays an active query so its contents list next.
            // A selected folder is finished like a file: its path with the
            // trailing slash, any quote closed, and a separating space.
            const selected_folder = if (is_directory and !opens_directory)
                try std.mem.concat(app.alloc, u8, &.{ selection.choice.path, "/" })
            else
                null;
            defer if (selected_folder) |path| app.alloc.free(path);
            const encoded = try file_picker_path.encode(app.alloc, selected_folder orelse selection.choice.path, .{
                .quoted = selection.query.quoted,
                .directory = opens_directory,
                .workspace_relative = indexed,
            });
            var replacement = std.ArrayList(u8).fromOwnedSlice(encoded);
            defer replacement.deinit(app.alloc);
            const separator_offset = replace_start + replacement.items.len;
            if (adds_terminator) try replacement.append(app.alloc, ' ');
            const cursor_after_replacement = replace_start + replacement.items.len + @intFromBool(!opens_directory and reuses_terminator);

            const result = try app.input_runtime.replacementState(&agent.pending_images).replaceRangeBounded(
                app.alloc,
                .{ .start = replace_start, .end = replace_end },
                replacement.items,
                cursor_after_replacement,
                max_input_len,
            );
            if (result == .inserted) {
                if (adds_terminator) {
                    app.input_runtime.entities.markFileCompletionSeparator(
                        app.input_runtime.edit_state.input.items,
                        app.input_runtime.edit_state.cursor,
                        separator_offset,
                    );
                }
                if (opens_directory) app.input_runtime.picker.resetFilePickerIndex();
            }
            return result;
        }

        pub fn submitFilePickerOnEnter(app: *App, agent: *AppAgent, max_input_len: usize) !?edit_contract.InsertResult {
            if (comptime !runtime_profile.allows(App, .file_index)) return null;
            reconcileFilePicker(app, agent);
            if (!filePickerOwnsSurface(app, agent)) return null;
            if (comptime mentionPickerSupported()) {
                if (mentionPickerEnabled(app)) {
                    const view = mentionPickerView(app, agent);
                    if (view.stale_agent) {
                        debug_trace.logf("input", "mention select refused reason=row_gone", .{});
                        app.input_runtime.picker.draft.mention_highlight = .top;
                        return .inactive;
                    }
                    if (view.highlighted) |place| return try insertMentionRow(app, agent, view.rows[view.order.at(place)], max_input_len);
                }
            }
            const selection = resolveFilePickerSelection(app) orelse {
                if (app.input_runtime.picker.draft.file_completion.acceptedEmpty()) return null;
                return .inactive;
            };
            const result = try applyFilePickerSelection(app, agent, selection, max_input_len, .select);
            debug_trace.logf(
                "input",
                "file picker Enter consumed selected={s} limit_exceeded={s}",
                .{
                    if (result == .inserted) "true" else "false",
                    if (result == .limit_exceeded) "true" else "false",
                },
            );
            return result;
        }

        pub fn filePickerOwnsSurface(app: *App, agent: *AppAgent) bool {
            return filePickerEligible(app, agent) and hasFileQuery(app);
        }

        fn isCurrentFileCompletion(app: *App, indexed: bool, path: []const u8, kind: file_index.CandidateKind) bool {
            if (comptime @hasDecl(App, "isCurrentFileCompletion")) {
                return app.isCurrentFileCompletion(indexed, path, kind);
            }
            return true;
        }

        fn fileCompletionsDependOnIndex(app: *App, query: []const u8) bool {
            if (comptime @hasDecl(App, "fileCompletionsDependOnIndex")) {
                return app.fileCompletionsDependOnIndex(query);
            }
            return true;
        }

        /// Moves the `/model` picker's highlight `delta` rows in a list `rows`
        /// rows tall. The highlight keeps the value it lands on, not the row.
        pub fn navigateModelPicker(app: *App, delta: i32, rows: u16) std.mem.Allocator.Error!void {
            const query = modelPickerQuery(app) orelse return;
            const picker = &app.input_runtime.picker;
            switch (query.stage) {
                .model => {
                    var buf: [32][]const u8 = undefined;
                    const column = modelColumn(app, query.query, &buf);
                    if (column.rows.len == 0) return;
                    var index = column.index;
                    picker.draft.model_completion_window_start = column.window_start;
                    navigatePickerOptions(&index, &picker.draft.model_completion_window_start, column.rows.len, delta, rows);
                    try picker.highlightModel(app.alloc, column.rows[index]);
                },
                .effort => {
                    const column = effortColumn(app, query);
                    if (column.count == 0) return;
                    var index = column.index;
                    picker.draft.model_picker_effort_window_start = column.window_start;
                    navigatePickerOptions(&index, &picker.draft.model_picker_effort_window_start, column.count, delta, rows);
                    picker.draft.effort_highlight = column.values[index];
                },
                .fast => {
                    const column = speedColumn(app, query, query.capabilities);
                    if (column.count == 0) return;
                    var index = column.index;
                    picker.draft.model_picker_fast_window_start = column.window_start;
                    navigatePickerOptions(&index, &picker.draft.model_picker_fast_window_start, column.count, delta, rows);
                    picker.draft.speed_highlight = column.labels[index];
                },
            }
        }

        /// The rows of the `/model` column for `query`, the one it highlights,
        /// and the first row it shows. The footer draws it and the keys act
        /// on it, so both always agree on the highlighted model. The footer
        /// fits `window_start` to the rows it draws, so it stays as stored.
        pub const ModelColumn = struct {
            rows: []const []const u8,
            index: usize,
            window_start: usize,
            /// The highlight is on the model the arrows moved to.
            follows_arrows: bool = false,
        };

        pub fn modelColumn(app: *App, query: []const u8, buf: *[32][]const u8) ModelColumn {
            const rows = buf[0..modelPickerCompletions(app, query, buf)];
            const typed = std.mem.trim(u8, query, " \t");
            const highlighted = if (app.input_runtime.picker.modelHighlight()) |model| modelCompletionIndex(rows, model) else null;
            const exact = if (typed.len > 0) modelRowNamed(rows, typed) else null;
            const current = if (comptime provider_runtime.supported(App)) modelCompletionIndex(rows, pickerTargetModel(app)) else null;
            return .{
                .rows = rows,
                .index = picker_columns.highlightRow(highlighted, exact, current, typed.len == 0),
                .window_start = app.input_runtime.picker.draft.model_completion_window_start,
                .follows_arrows = highlighted != null,
            };
        }

        /// The row of the model `typed` names in full, in any case.
        fn modelRowNamed(rows: []const []const u8, typed: []const u8) ?usize {
            for (rows, 0..) |row, index| {
                if (std.ascii.eqlIgnoreCase(row, typed)) return index;
            }
            return null;
        }

        fn isBlank(text: []const u8) bool {
            return std.mem.trim(u8, text, " \t").len == 0;
        }

        /// The models `query` matches. With no query, the list also holds the
        /// model in use, so the column can start on it.
        fn modelPickerCompletions(app: *App, query: []const u8, out: *[32][]const u8) usize {
            const count = app.modelCompletions(query, out);
            if (comptime !provider_runtime.supported(App)) return count;
            if (!isBlank(query)) return count;

            const selected_model = pickerTargetModel(app);
            if (modelCompletionIndex(out[0..count], selected_model) == null) {
                if (catalogModelCompletion(app, selected_model)) |current| {
                    if (count < out.len) {
                        out[count] = current;
                        return count + 1;
                    }
                    if (count > 0) out[count - 1] = current;
                }
            }
            return count;
        }

        fn catalogModelCompletion(app: *App, model: []const u8) ?[]const u8 {
            if (comptime @hasDecl(App, "catalogModelCompletion")) return app.catalogModelCompletion(model);

            var buf: [32][]const u8 = undefined;
            const count = app.modelCompletions(model, &buf);
            const index = modelCompletionIndex(buf[0..count], model) orelse return null;
            return buf[index];
        }

        fn modelCompletionIndex(completions: []const []const u8, model: []const u8) ?usize {
            for (completions, 0..) |candidate, index| {
                if (std.mem.eql(u8, candidate, model)) return index;
            }
            return null;
        }

        const navigatePickerOptions = list_window.advanceSelectionWithin;

        fn prepareModelComposerText(app: *App, comptime fmt: []const u8, args: anytype) !composer_text_replacement.Prepared {
            const text = try app.alloc.print(fmt, args);
            defer app.alloc.free(text);
            return app.input_runtime.textReplacementState().prepare(app.alloc, text);
        }

        fn setModelComposerText(app: *App, comptime fmt: []const u8, args: anytype) !void {
            const text = try app.alloc.print(fmt, args);
            defer app.alloc.free(text);
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
        }

        pub fn autocompleteModelPickerSelection(app: *App) !void {
            const query = modelPickerQuery(app) orelse return;
            if (query.command == .effort) {
                // Tab writes the highlighted level after `/effort`, as it
                // writes the highlighted model after `/model`.
                const effort = selectedEffortCompletion(app, query) orelse return;
                try setModelComposerText(app, "{s}{s}", .{ picker_state.effort_prefix, effort.displayLabel() });
                app.input_runtime.picker.draft.effort_highlight = effort;
                app.shell.render_requests.request(.footer);
                return;
            }
            // Tab writes the highlighted value into the text and keeps it
            // highlighted, whatever rows the written word filters to.
            switch (query.stage) {
                .model => {
                    const model = try app.alloc.dupe(u8, selectedModelCompletion(app, query) orelse return);
                    defer app.alloc.free(model);
                    try setModelComposerText(app, "/model {s}", .{model});
                    try app.input_runtime.picker.highlightModel(app.alloc, model);
                },
                .effort => {
                    const model = try app.alloc.dupe(u8, query.model);
                    defer app.alloc.free(model);
                    const effort = selectedEffortCompletionFrom(app, query, query.capabilities) orelse return;
                    try setModelComposerText(app, "/model {s} {s}", .{ model, effort.displayLabel() });
                    app.input_runtime.picker.draft.effort_highlight = effort;
                },
                .fast => {
                    const model = try app.alloc.dupe(u8, query.model);
                    defer app.alloc.free(model);
                    const speed = selectedSpeedCompletion(app, query, query.capabilities) orelse return;
                    const untouched = app.input_runtime.picker.draft.untouched_effort;
                    try setModelComposerText(app, "/model {s} {s} {s}", .{ model, query.effort.displayLabel(), speed.label });
                    app.input_runtime.picker.draft.speed_highlight = speed.label;
                    app.input_runtime.picker.draft.untouched_effort = untouched;
                },
            }
            app.shell.render_requests.request(.footer);
        }

        /// Space at the end of a `/model` model or level the catalog names
        /// writes the text that opens the next column. Returns false, with the
        /// text unchanged, when it opens none, so the caller types the space.
        /// Space never picks: a model with nothing more to pick waits for Enter.
        pub fn advanceModelPickerOnSpace(app: *App) !bool {
            const query = modelPickerQuery(app) orelse return false;
            if (app.input_runtime.edit_state.cursor != app.input_runtime.edit_state.input.items.len) return false;

            switch (query.stage) {
                .model => {
                    const model = exactModelCompletion(app, query.query) orelse return false;
                    return openModelOptionColumn(app, model, model_capabilities.resolveForApp(App, app, model));
                },
                .effort => {
                    if (query.command == .effort) return false;
                    const model = try app.alloc.dupe(u8, query.model);
                    defer app.alloc.free(model);
                    const raw = query.capabilities;
                    const effort = exactEffortCompletionFrom(query.command, raw, query.query) orelse return false;
                    const capabilities = pickerCapabilitiesFrom(model, raw);
                    if (!capabilities.supports_fast_mode and !capabilities.supports_ultrafast_mode) return false;

                    // The speed column starts on the speed in use.
                    try setModelComposerText(app, "/model {s} {s} ", .{ model, effort.displayLabel() });
                    return true;
                },
                .fast => return false,
            }
        }

        fn exactModelCompletion(app: *App, raw_query: []const u8) ?[]const u8 {
            const query = std.mem.trim(u8, raw_query, " \t");
            if (query.len == 0) return null;

            var buf: [32][]const u8 = undefined;
            const count = modelPickerCompletions(app, query, &buf);
            for (buf[0..count]) |candidate| {
                if (std.ascii.eqlIgnoreCase(candidate, query)) return candidate;
            }
            return null;
        }

        pub fn submitModelPicker(app: *App, agent: *AppAgent) !bool {
            const query = modelPickerQuery(app) orelse return false;
            if (query.command == .effort) return submitEffortPicker(app, agent, query);
            switch (query.stage) {
                .model => {
                    if (app.isModelCacheLoading()) {
                        if (std.mem.trim(u8, query.query, " \t").len > 0) return false;
                        app.shell.render_requests.request(.footer);
                        return true;
                    }
                    const model = selectedModelCompletion(app, query) orelse return false;
                    try beginModelPickerOptions(app, agent, model);
                    return true;
                },
                .effort => {
                    const model = try app.alloc.dupe(u8, query.model);
                    defer app.alloc.free(model);
                    const raw = query.capabilities;
                    const effort = selectedEffortCompletionFrom(app, query, raw) orelse {
                        app.shell.render_requests.request(.footer);
                        return true;
                    };
                    const capabilities = pickerCapabilitiesFrom(model, raw);
                    // Read before the composer changes: a level the person
                    // moved to or typed is their own.
                    const untouched = app.input_runtime.picker.draft.effort_highlight == null and isBlank(query.query);
                    if (capabilities.supports_fast_mode or capabilities.supports_ultrafast_mode) {
                        // The speed column starts on the speed in use.
                        try setModelComposerText(app, "/model {s} {s} ", .{ model, effort.displayLabel() });
                        if (untouched) app.input_runtime.picker.draft.untouched_effort = .of(effort, app.input_runtime.edit_state.input.items);
                    } else {
                        app.input_runtime.inputResetState().clearCurrent(app.alloc);
                        const saved = if (untouched) pickedEffort(app, agent, raw, effort) else effort;
                        try session_commands.Commands(App).selectModelFromPickerFrom(app, agent, model, raw, saved, pickerFastMode(app, agent, model), false);
                    }
                    app.shell.render_requests.request(.footer);
                    return true;
                },
                .fast => {
                    const model = try app.alloc.dupe(u8, query.model);
                    defer app.alloc.free(model);
                    const capabilities = query.capabilities;
                    const speed = selectedSpeedCompletion(app, query, capabilities) orelse {
                        app.shell.render_requests.request(.footer);
                        return true;
                    };
                    const saved = if (untouchedEffortPick(app, query)) pickedEffort(app, agent, capabilities, query.effort) else query.effort;
                    app.input_runtime.inputResetState().clearCurrent(app.alloc);
                    try session_commands.Commands(App).selectModelFromPickerFrom(app, agent, model, capabilities, saved, speed.fast_mode, speed.ultrafast_mode);
                    app.shell.render_requests.request(.footer);
                    return true;
                },
            }
        }

        /// Enter in the `/effort ` column applies the highlighted level, or
        /// the one typed, to the current model. With no level to apply, the
        /// line runs as the `/effort` command, which says why.
        fn submitEffortPicker(app: *App, agent: *AppAgent, query: picker_state.ModelPickerQuery) !bool {
            const effort = selectedEffortCompletion(app, query) orelse return false;
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            try session_commands.Commands(App).selectEffort(app, agent, effort);
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Tab on a bare `/effort` opens its column, which starts on the level
        /// in use, as a typed `/effort ` does.
        pub fn openCurrentEffortPicker(app: *App) !void {
            try app.input_runtime.textReplacementState().replace(app.alloc, picker_state.effort_prefix);
            app.shell.render_requests.request(.footer);
        }

        /// The model Enter and Tab pick: the highlighted one when the arrows
        /// moved there, else the one typed in full, else the highlighted one.
        fn selectedModelCompletion(app: *App, query: picker_state.ModelPickerQuery) ?[]const u8 {
            if (query.stage != .model) return null;
            var buf: [32][]const u8 = undefined;
            const column = modelColumn(app, query.query, &buf);
            if (column.follows_arrows) return column.rows[column.index];
            if (exactModelCompletion(app, query.query)) |model| return model;
            if (column.rows.len == 0) return null;
            return column.rows[column.index];
        }

        /// Opens the model picker for `agent`, the subagent or instance whose
        /// worker or card asked for it: the choice changes that agent's
        /// model, even when another agent is on screen
        /// (`app.model_choice_target`). `reason` names the opener in the
        /// traces of what it closes.
        pub fn openModelPickerForAgent(app: *App, agent: *AppAgent, reason: []const u8) !void {
            // A model picker already open gives its draft back as the menus
            // close, so the draft the picker sets aside is the person's and
            // not a picker's query.
            closeComposerMenusForPicker(app, reason);
            // After the close, which lets go of an earlier picker's agent. A
            // picker that cannot open lets go of this one as the draft comes
            // back, so the card comes back.
            if (comptime @hasField(App, "model_choice_target")) app.model_choice_target = agent;
            // The picker borrows the composer as its query box. The person's
            // draft goes back when the pick or the close is done, so a choice
            // made for a subagent never costs them what they typed
            // (`app_commands.openModelPickerOverDraft`).
            try app_commands.Handlers(App).openModelPickerOverDraft(app, .agent_choice, openCurrentModelPicker, .{});
        }

        /// A model picker or key prompt that a worker or a card opens takes
        /// the composer, so every menu that holds the composer or the footer
        /// closes first: one left open would hide it or take Enter, Esc, and
        /// Ctrl+C ahead of it. Each gives back the draft it set aside and
        /// drops its query (`app_commands.closeComposerMenu`), so the picker
        /// never sets the query aside as the draft. The panels set nothing
        /// aside and hold no query, so the composer keeps its text: a shortcut
        /// bound to `/status` opens one over the person's draft. A `$` skill
        /// list reads its query from the draft, so that text stays too.
        pub fn closeComposerMenusForPicker(app: *App, reason: []const u8) void {
            const composer_agent = if (comptime agents.hasAgentField(App, "session_persistence")) composerAgentOf(app) else {};
            const commands = app_commands.Handlers(App);
            _ = commands.closeComposerMenus(app, composer_agent, reason, composer_menu.ComposerMenuSet.initOne(.agents));
            commands.closePanelsIfPresent(app);
            closeAuthPicker(app, reason);
            if (comptime agents.hasAgentField(App, "session_persistence")) {
                if (composer_agent.session_persistence.fork_menu.active()) {
                    composer_agent.session_persistence.fork_menu.close(app.alloc);
                }
            }
            // After the other queries are cleared and the sign-in picker's
            // key line is gone: the agent list gives back the draft it set
            // aside.
            if (composer_menu.Menus(App).isOpen(app, composer_agent, .agents)) {
                _ = commands.closeComposerMenu(app, composer_agent, .agents, reason);
            }
            // After the agent list, whose draft comes back with the `$` list
            // of its `$` word, as `closeFooterMenus` closes it.
            if (comptime @hasField(App, "skills")) app.skills.closeMenu();
        }

        /// Closes the sign-in picker as Esc on it does: a sign-in in progress
        /// ends, a half-typed code, team search, or key is cleared, and a
        /// prompt that waited for the sign-in is not sent; Up brings it back.
        /// The `/provider ... api-key` key column closes with it, now and not
        /// at the next tick, since the surface that takes the composer next
        /// would set its line aside: the line goes, and a worker's key prompt
        /// gives back the draft it set aside. A column whose key saves has
        /// left the picker, and closes too; the save goes on.
        fn closeAuthPicker(app: *App, reason: []const u8) void {
            if (comptime !(@hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "pickerView"))) return;
            const auth_picker = app.auth.pickerView();
            if (auth_picker.active) {
                debug_trace.logf("input", "auth picker closed reason={s} stage={s}", .{ reason, @tagName(auth_picker.stage) });
                if (comptime @hasDecl(App, "cancelPromptRetryAfterAuth")) app.cancelPromptRetryAfterAuth(composerAgentOf(app));
                app.auth.closePicker(app.alloc);
            }
            _ = provider_picker_runtime.Runtime(App).closeKeyColumn(app);
        }

        /// The screen is about to show another agent. The sign-in picker,
        /// with its code entry, team search, and key field, is the app's,
        /// not the agent's, and takes every key typed on screen, so it
        /// closes here as Esc closes it (`closeAuthPicker`): nothing typed on
        /// the next agent's screen reaches a field opened on this one (RULES S3).
        /// The key column's line leaves the draft that leaves, even while its
        /// key saves: the save goes on, and its end touches no composer. The
        /// `/provider` picker's team list goes too
        /// (`provider_picker_runtime.abandon`).
        pub fn closeAuthForScreenChange(app: *App) void {
            closeAuthPicker(app, "agent_switched");
            provider_picker_runtime.Runtime(App).abandon(app);
        }

        /// The agent whose composer the person sees: the agent on screen,
        /// read from `agent_on_screen` and not `screenAgentOf`, since a visit
        /// puts a hidden agent in `screen_owner` while its events run. The
        /// composer and every menu that holds it, such as Ctrl+P, are its.
        pub fn composerAgentOf(app: *App) *AppAgent {
            if (comptime @hasField(App, "agent_on_screen")) {
                return if (app.agent_on_screen) |child| &child.agent else &app.main_agent;
            }
            return agents.screenAgentOf(app);
        }

        /// Opens the `/model` column, which starts on the model in use.
        pub fn openCurrentModelPicker(app: *App) !void {
            try app.input_runtime.textReplacementState().replace(app.alloc, "/model ");
            app.shell.render_requests.request(.footer);
        }

        fn beginModelPickerOptions(app: *App, agent: *AppAgent, model: []const u8) !void {
            const raw = model_capabilities.resolveForApp(App, app, model);
            if (try openModelOptionColumn(app, model, raw)) return;
            try applyModelPickWithoutOptions(app, agent, model, raw);
        }

        /// Applies a pick of `model`, which has no level and no speed to
        /// pick, with `raw`, its capabilities.
        pub fn applyModelPickWithoutOptions(app: *App, agent: *AppAgent, model: []const u8, raw: model_capabilities.Capabilities) !void {
            // The query text leaves the composer first, so the choice can
            // give the person's draft back in its place.
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            try session_commands.Commands(App).selectModelFromPickerFrom(app, agent, model, raw, pickerTarget(app, agent).effort, pickerFastMode(app, agent, model), false);
            app.shell.render_requests.request(.footer);
        }

        /// Writes the text that opens `model`'s first column after the model
        /// column, from `raw`, the model's capabilities. Returns false, and
        /// writes nothing, when the model has no level and no speed to pick.
        fn openModelOptionColumn(app: *App, model: []const u8, raw: model_capabilities.Capabilities) !bool {
            var prepared = (try prepareModelOptionColumn(app, model, raw)) orelse return false;
            defer prepared.deinit(app.alloc);
            commitModelOptionColumn(app, &prepared);
            return true;
        }

        /// Stages the text that opens `model`'s first column after the model
        /// column without changing the composer, or returns null when the
        /// model has no level and no speed to pick. The caller owns the
        /// result and frees it with `deinit`.
        fn prepareModelOptionColumn(app: *App, model: []const u8, raw: model_capabilities.Capabilities) !?composer_text_replacement.Prepared {
            const capabilities = pickerCapabilitiesFrom(model, raw);
            if (capabilities.reasoning_efforts.len > 0) {
                return try prepareModelComposerText(app, "/model {s} ", .{model});
            }
            if (capabilities.supports_fast_mode or capabilities.supports_ultrafast_mode) {
                // A model without levels runs at its default, so the text
                // names it and the speed column opens at once.
                const default_level: types.ReasoningEffort = .auto;
                return try prepareModelComposerText(app, "/model {s} {s} ", .{ model, default_level.displayLabel() });
            }
            return null;
        }

        /// Puts the staged option column text in the composer. It cannot fail.
        pub fn commitModelOptionColumn(app: *App, prepared: *composer_text_replacement.Prepared) void {
            app.input_runtime.textReplacementState().commit(app.alloc, prepared);
            // The next column starts on the level or speed in use, so Enter keeps it.
            app.shell.render_requests.request(.footer);
        }

        /// The capabilities the model picker offers for `model`, from
        /// `capabilities`, the model's read by the caller. Token Pass credit
        /// does not pay for Fast mode, so for a team with Token Pass its models
        /// offer none, and the picker has no speed stage for them.
        fn pickerCapabilitiesFrom(model: []const u8, capabilities: model_capabilities.Capabilities) model_capabilities.Capabilities {
            var offered = capabilities;
            offered.supports_fast_mode = token_pass.offersFastMode(token_pass_team.paysFor(model), capabilities.supports_fast_mode);
            return offered;
        }

        /// Whether the level the speed column's text holds is the one an
        /// untouched Enter in the effort column wrote, in text not edited since.
        fn untouchedEffortPick(app: *App, query: picker_state.ModelPickerQuery) bool {
            const untouched = app.input_runtime.picker.draft.untouched_effort orelse return false;
            return untouched.level.eql(query.effort) and untouched.holds(app.input_runtime.edit_state.input.items);
        }

        /// The effort an untouched pick of `picked` saves: the saved effort
        /// itself when `picked` is the level the model runs at for it, so a
        /// pick that changes nothing keeps a level this model lacks for the
        /// models that offer it; else `picked`.
        fn pickedEffort(app: *App, agent: *AppAgent, capabilities: model_capabilities.Capabilities, picked: types.ReasoningEffort) types.ReasoningEffort {
            const wish = pickerTarget(app, agent).effort;
            return if (model_capabilities.effectiveEffort(capabilities, wish).eql(picked)) wish else picked;
        }

        /// The agent a picker pick applies to: the one a wait card or worker
        /// bridge opened the picker for (`openModelPickerForAgent`), else `agent`.
        fn pickerTarget(app: *App, agent: *AppAgent) *AppAgent {
            return session_commands.Commands(App).modelChoiceTarget(app) orelse agent;
        }

        /// The model a `/model` pick anchors on: the choice target's, else the screen agent's.
        fn pickerTargetModel(app: *App) []const u8 {
            if (session_commands.Commands(App).modelChoiceTarget(app)) |target| return provider_runtime.modelOf(app, target);
            return provider_runtime.model(app);
        }

        /// The Fast mode a pick without a speed stage keeps: the target agent's
        /// own setting, but normal speed for a Token Pass model of a team with
        /// Token Pass.
        fn pickerFastMode(app: *App, agent: *AppAgent, model: []const u8) bool {
            if (token_pass_team.paysFor(model)) return false;
            return session_commands.Commands(App).fastModeOf(app, pickerTarget(app, agent));
        }

        /// What a pick of `model` in the model menu does next, read and
        /// staged before anything changes, so the menu can stay open with
        /// its query when the pick cannot allocate.
        const ExactModelPick = union(enum) {
            /// The text that opens the model's first option column, not yet
            /// in the composer (`commitModelOptionColumn`).
            option_column: composer_text_replacement.Prepared,
            /// The model has no level and no speed to pick, so the pick
            /// applies with these capabilities (`applyModelPickWithoutOptions`).
            apply: model_capabilities.Capabilities,

            pub fn deinit(self: *ExactModelPick, alloc: std.mem.Allocator) void {
                switch (self.*) {
                    .option_column => |*prepared| prepared.deinit(alloc),
                    .apply => {},
                }
            }
        };

        pub fn prepareExactModelPick(app: *App, model: []const u8) !ExactModelPick {
            const raw = model_capabilities.resolveForApp(App, app, model);
            if (try prepareModelOptionColumn(app, model, raw)) |prepared| return .{ .option_column = prepared };
            return .{ .apply = raw };
        }

        pub fn stepBackModelPicker(app: *App, _: *AppAgent) !bool {
            const query = modelPickerQuery(app) orelse return false;
            if (query.stage == .model or query.command == .effort) return false;

            const model = try app.alloc.dupe(u8, query.model);
            defer app.alloc.free(model);
            switch (query.stage) {
                .model => return false,
                .effort => {
                    try restoreModelPickerModelStage(app, model);
                    return true;
                },
                .fast => {
                    if (query.capabilities.reasoning_efforts.len > 0) {
                        // The speed column starts on the speed in use again.
                        // An untouched level stays untouched: the column
                        // starts on it as the level in use.
                        const untouched = untouchedEffortPick(app, query);
                        try setModelComposerText(app, "/model {s} ", .{model});
                        if (!untouched) app.input_runtime.picker.draft.effort_highlight = query.effort;
                    } else {
                        try restoreModelPickerModelStage(app, model);
                    }
                    return true;
                },
            }
        }

        fn restoreModelPickerModelStage(app: *App, model: []const u8) !void {
            try setModelComposerText(app, "/model {s}", .{model});
            try app.input_runtime.picker.highlightModel(app.alloc, model);
        }

        /// The capabilities of the model whose levels the effort column
        /// lists: the current one for `/effort `, the one the text picked in
        /// the `/model` columns otherwise.
        fn effortColumnCapabilities(app: *App, query: picker_state.ModelPickerQuery) ?model_capabilities.Capabilities {
            return switch (query.command) {
                .effort => if (comptime provider_runtime.supported(App))
                    model_capabilities.resolveForApp(App, app, provider_runtime.model(app))
                else
                    null,
                .model => if (query.model.len > 0) query.capabilities else null,
            };
        }

        /// The rows of an effort column for its query, the one it highlights,
        /// and the first row it shows. The footer draws it and the keys act
        /// on it, so both always agree on the highlighted level.
        pub const EffortColumn = struct {
            values: [types.ReasoningEffort.max_options + 1]types.ReasoningEffort = undefined,
            count: usize = 0,
            index: usize = 0,
            window_start: usize = 0,
            /// The highlight is on the level the arrows moved to.
            follows_arrows: bool = false,

            pub fn highlighted(self: *const EffortColumn) ?types.ReasoningEffort {
                if (self.count == 0) return null;
                return self.values[self.index];
            }
        };

        pub fn effortColumn(app: *App, query: picker_state.ModelPickerQuery) EffortColumn {
            const capabilities = effortColumnCapabilities(app, query) orelse return .{};
            return effortColumnFrom(app, query, capabilities);
        }

        /// `effortColumn` for the model whose levels `capabilities` describes, read once by the caller.
        pub fn effortColumnFrom(app: *App, query: picker_state.ModelPickerQuery, capabilities: model_capabilities.Capabilities) EffortColumn {
            var column: EffortColumn = .{};
            const typed = std.mem.trim(u8, query.query, " \t");
            column.count = effortCompletionValuesFrom(query.command, capabilities, typed, &column.values);
            const rows = column.values[0..column.count];
            const highlighted = if (app.input_runtime.picker.draft.effort_highlight) |level| effortRow(rows, level) else null;
            const exact = if (exactEffortCompletionFrom(query.command, capabilities, typed)) |level| effortRow(rows, level) else null;
            const current = if (effortInUse(app, query.command, capabilities)) |level| effortRow(rows, level) else null;
            column.index = picker_columns.highlightRow(highlighted, exact, current, typed.len == 0);
            column.window_start = app.input_runtime.picker.draft.model_picker_effort_window_start;
            column.follows_arrows = highlighted != null;
            return column;
        }

        fn effortRow(rows: []const types.ReasoningEffort, level: types.ReasoningEffort) ?usize {
            for (rows, 0..) |row, index| {
                if (row.eql(level)) return index;
            }
            return null;
        }

        /// The level an effort column starts on: the one the model runs at
        /// for the saved effort of the agent the pick is for. `/effort `
        /// changes the agent on screen; `/model` changes the choice target's.
        fn effortInUse(app: *App, command: picker_state.ModelPickerCommand, capabilities: model_capabilities.Capabilities) ?types.ReasoningEffort {
            if (comptime !provider_runtime.supported(App)) return null;
            const agent = switch (command) {
                .effort => agents.screenAgentOf(app),
                .model => pickerTargetAgent(app),
            };
            return model_capabilities.effectiveEffort(capabilities, agent.effort);
        }

        /// The agent a `/model` pick changes, read without a key handler's
        /// agent: the choice target, else the agent on screen.
        fn pickerTargetAgent(app: *App) *AppAgent {
            return session_commands.Commands(App).modelChoiceTarget(app) orelse agents.screenAgentOf(app);
        }

        /// The levels of the column `command` opens that match `query`.
        fn effortCompletionValuesFrom(
            command: picker_state.ModelPickerCommand,
            capabilities: model_capabilities.Capabilities,
            query: []const u8,
            out: *[types.ReasoningEffort.max_options + 1]types.ReasoningEffort,
        ) usize {
            var levels: [effort_menu.max_options]types.ReasoningEffort = undefined;
            const count = effortColumnLevels(command, capabilities, &levels);
            return effort_menu.filterLevels(levels[0..count], query, out);
        }

        /// The rows of an effort column: `default`, then each level of the
        /// model. In `/model`, a model without levels still lists `default`,
        /// the level it runs at, so erasing back into that word shows its
        /// row. `/effort ` lists none for it, so Enter runs the command,
        /// which says why.
        pub fn effortColumnLevels(
            command: picker_state.ModelPickerCommand,
            capabilities: model_capabilities.Capabilities,
            out: *[effort_menu.max_options]types.ReasoningEffort,
        ) usize {
            const count = model_capabilities.reasoningEffortOptionCount(capabilities);
            if (count == 0) {
                if (command == .effort) return 0;
                out[0] = .auto;
                return 1;
            }
            for (out[0..count], 0..) |*level, i| level.* = model_capabilities.reasoningEffortAtIndex(capabilities, i);
            return count;
        }

        /// The level the query names exactly, when the column `command` opens
        /// lists it for a model with `capabilities`.
        fn exactEffortCompletionFrom(
            command: picker_state.ModelPickerCommand,
            capabilities: model_capabilities.Capabilities,
            raw_query: []const u8,
        ) ?types.ReasoningEffort {
            const query = std.mem.trim(u8, raw_query, " \t");
            return switch (command) {
                // The same rule that tells whether the effort word is picked
                // (`modelPickerQuery`), so a model without levels takes
                // `default` and `auto`, the row its column lists.
                .model => modelLevelNamed(capabilities, query),
                // `/effort ` lists no row for a model without levels.
                .effort => {
                    if (capabilities.reasoning_efforts.len == 0) return null;
                    const effort = types.ReasoningEffort.parseDisplayLabel(query) orelse return null;
                    if (!model_capabilities.reasoningEffortSupported(capabilities, effort)) return null;
                    return effort;
                },
            };
        }

        fn selectedEffortCompletion(app: *App, query: picker_state.ModelPickerQuery) ?types.ReasoningEffort {
            if (query.stage != .effort) return null;
            const capabilities = effortColumnCapabilities(app, query) orelse return null;
            return selectedEffortCompletionFrom(app, query, capabilities);
        }

        /// `selectedEffortCompletion` for the model whose levels `capabilities` describes, read once by the caller.
        pub fn selectedEffortCompletionFrom(app: *App, query: picker_state.ModelPickerQuery, capabilities: model_capabilities.Capabilities) ?types.ReasoningEffort {
            if (query.stage != .effort) return null;
            // The level the arrows moved to, else the one typed in full,
            // else the highlighted one: the row the footer shows.
            const column = effortColumnFrom(app, query, capabilities);
            if (column.follows_arrows) return column.highlighted();
            if (exactEffortCompletionFrom(query.command, capabilities, query.query)) |effort| return effort;
            return column.highlighted();
        }

        pub const SpeedSelection = struct {
            label: []const u8,
            fast_mode: bool,
            ultrafast_mode: bool,
        };

        /// The speed labels the picked model offers, from `capabilities`, the model's read by the caller.
        fn speedPickerLabelsFrom(capabilities: model_capabilities.Capabilities, query: []const u8, out: *[3][]const u8) usize {
            var options: [3][]const u8 = .{ picker_state.model_picker_speed_options[0], undefined, undefined };
            var option_count: usize = 1;
            if (capabilities.supports_fast_mode) {
                options[option_count] = picker_state.model_picker_speed_options[1];
                option_count += 1;
            }
            if (capabilities.supports_ultrafast_mode) {
                options[option_count] = picker_state.model_picker_speed_options[2];
                option_count += 1;
            }
            return picker_state.filterCompletionLabels(query, options[0..option_count], out[0..]);
        }

        /// The rows of the speed column for its query, the one it highlights,
        /// and the first row it shows.
        pub const SpeedColumn = struct {
            labels: [3][]const u8 = undefined,
            count: usize = 0,
            index: usize = 0,
            window_start: usize = 0,

            pub fn rows(self: *const SpeedColumn) []const []const u8 {
                return self.labels[0..self.count];
            }
        };

        /// The speed column of the model whose speeds `capabilities` describes, read once by the caller.
        pub fn speedColumn(app: *App, query: picker_state.ModelPickerQuery, capabilities: model_capabilities.Capabilities) SpeedColumn {
            var column: SpeedColumn = .{};
            const typed = std.mem.trim(u8, query.query, " \t");
            column.count = speedPickerLabelsFrom(capabilities, typed, &column.labels);
            const rows = column.labels[0..column.count];
            const highlighted = if (app.input_runtime.picker.draft.speed_highlight) |label| speedRow(rows, label) else null;
            const exact = if (speedSelection(typed)) |speed| speedRow(rows, speed.label) else null;
            column.index = picker_columns.highlightRow(highlighted, exact, speedRow(rows, speedInUse(app)), typed.len == 0);
            column.window_start = app.input_runtime.picker.draft.model_picker_fast_window_start;
            return column;
        }

        fn speedRow(rows: []const []const u8, label: []const u8) ?usize {
            for (rows, 0..) |row, index| {
                if (std.ascii.eqlIgnoreCase(row, label)) return index;
            }
            return null;
        }

        /// The speed the agent a `/model` pick changes runs at, as its row label.
        pub fn speedInUse(app: *App) []const u8 {
            const options = picker_state.model_picker_speed_options;
            if (comptime !provider_runtime.supported(App)) return options[0];
            const target = pickerTargetAgent(app);
            if (comptime @hasDecl(@TypeOf(target.worker), "ultrafastMode")) {
                if (target.worker.ultrafastMode()) return options[2];
            }
            if (session_commands.Commands(App).fastModeOf(app, target)) return options[1];
            return options[0];
        }

        pub fn speedSelection(label: []const u8) ?SpeedSelection {
            if (std.ascii.eqlIgnoreCase(label, picker_state.model_picker_speed_options[0])) {
                return .{ .label = picker_state.model_picker_speed_options[0], .fast_mode = false, .ultrafast_mode = false };
            }
            if (std.ascii.eqlIgnoreCase(label, picker_state.model_picker_speed_options[1])) {
                return .{ .label = picker_state.model_picker_speed_options[1], .fast_mode = true, .ultrafast_mode = false };
            }
            if (std.ascii.eqlIgnoreCase(label, picker_state.model_picker_speed_options[2])) {
                return .{ .label = picker_state.model_picker_speed_options[2], .fast_mode = false, .ultrafast_mode = true };
            }
            return null;
        }

        /// The speed Enter picks in the `/model` speed column: the row the
        /// footer highlights (`speedColumn`). `capabilities` is the picked
        /// model's, read once by the caller.
        pub fn selectedSpeedCompletion(app: *App, query: picker_state.ModelPickerQuery, capabilities: model_capabilities.Capabilities) ?SpeedSelection {
            if (query.stage != .fast) return null;
            const column = speedColumn(app, query, capabilities);
            if (column.count == 0) return null;
            return speedSelection(column.labels[column.index]);
        }
    };
}

test "copy picker keeps no copy of the replies it lists" {
    const TestSession = struct {
        replies: []const []const u8,
        pub fn copyReplies(self: *const @This(), out: [][]const u8) []const []const u8 {
            @memcpy(out[0..self.replies.len], self.replies);
            return out[0..self.replies.len];
        }
    };
    const TestApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct { session: TestSession },
    };
    const reply = try std.testing.allocator.alloc(u8, 256 * 1024);
    defer std.testing.allocator.free(reply);
    @memset(reply, 'a');
    var live: @import("../shared/testing_allocator.zig").LiveBytes = .{ .child = std.testing.allocator };
    var app: TestApp = .{ .alloc = live.allocator(), .main_agent = .{ .session = .{ .replies = &.{ reply, reply, reply } } } };
    defer app.input_runtime.deinit(app.alloc);
    const rt = CompletionRuntime(TestApp);
    try app.input_runtime.edit_state.setText(app.alloc, "/copy ");
    const labels = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 4), labels.len);
    try std.testing.expect(live.live < 4096);

    // A changed reply is still seen after the picker is built.
    reply[reply.len / 2] = 'b';
    try std.testing.expect(rt.copyPickerStale(&app, &app.main_agent));
}

test "copy picker caches labels until the snapshot resets" {
    const TestSession = struct {
        replies: []const []const u8,
        pub fn copyReplies(self: *const @This(), out: [][]const u8) []const []const u8 {
            @memcpy(out[0..self.replies.len], self.replies);
            return out[0..self.replies.len];
        }
    };
    const TestApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct { session: TestSession },
    };
    const alloc = std.testing.allocator;
    var app: TestApp = .{ .alloc = alloc, .main_agent = .{ .session = .{ .replies = &.{"```sh\necho hello\n```\n| a | b |\n| - | - |\n"} } } };
    defer app.input_runtime.deinit(alloc);
    const rt = CompletionRuntime(TestApp);
    try app.input_runtime.edit_state.setText(alloc, "/copy ");
    const initial = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 3), initial.len);

    // A redraw and query filtering must not parse or allocate again.
    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    try app.input_runtime.edit_state.setText(alloc, "/copy cmd_echo");
    const filtered = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), filtered.len);
    try std.testing.expectEqualStrings("cmd_echo_hello", filtered[0]);
    try app.input_runtime.edit_state.setText(alloc, "/copy ");
    const restored = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 3), restored.len);
    try std.testing.expectEqualStrings("all", restored[0]);

    app.input_runtime.picker.resetActiveCompletionIndex();
    try std.testing.expectError(error.OutOfMemory, rt.copyPickerCompletions(&app, &app.main_agent));
    app.alloc = alloc;
    app.main_agent.session.replies = &.{"```\nreplacement\n```"};
    app.input_runtime.picker.resetActiveCompletionIndex();
    const changed = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 2), changed.len);
    try std.testing.expectEqualStrings("code_replacement", changed[1]);
}

test "copy picker lists and filters the selected agent replies" {
    const TestSession = struct {
        replies: []const []const u8,
        pub fn copyReplies(self: *const @This(), out: [][]const u8) []const []const u8 {
            @memcpy(out[0..self.replies.len], self.replies);
            return out[0..self.replies.len];
        }
    };
    const TestApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct { session: TestSession },
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
    };
    const replies = [_][]const u8{
        "```\nnew\n```\n| h |\n| - |\n| v |\n",
        "```\nold\n```\n",
    };
    var app: TestApp = .{ .alloc = std.testing.allocator, .main_agent = .{ .session = .{ .replies = &replies } } };
    defer app.input_runtime.deinit(app.alloc);
    const rt = CompletionRuntime(TestApp);
    const targets = try copy_targets.collect(app.alloc, &replies);
    defer copy_targets.free(app.alloc, targets);
    try std.testing.expect(targets.len > 1);
    try app.input_runtime.edit_state.setText(app.alloc, "/copy ");
    var labels = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(targets.len, labels.len);
    for (targets, labels) |target, label| try std.testing.expectEqualStrings(target.name, label);
    const filtered = try app.alloc.print("/copy {s}", .{targets[1].name});
    defer app.alloc.free(filtered);
    try app.input_runtime.edit_state.setText(app.alloc, filtered);
    labels = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expect(labels.len > 0);
    try std.testing.expectEqualStrings(targets[1].name, labels[0]);
    var other_agent = app.main_agent;
    try std.testing.expect(rt.copyPickerStale(&app, &other_agent));
    other_agent.session.replies = &.{};
    try app.input_runtime.edit_state.setText(app.alloc, "/copy ");
    app.input_runtime.picker.resetActiveCompletionIndex();
    labels = try rt.copyPickerCompletions(&app, &other_agent);
    try std.testing.expectEqual(@as(usize, 1), labels.len);
    try std.testing.expectEqualStrings("all", labels[0]);
    app.input_runtime.picker.resetActiveCompletionIndex();
    labels = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqual(targets.len, labels.len);
    try app.input_runtime.edit_state.setText(app.alloc, "/copy target");
    const ambiguous = [_][]const u8{ "target_long", "target" };
    try std.testing.expectEqual(@as(usize, 1), rt.copyPickerIndex(&app, &ambiguous));
    app.input_runtime.picker.draft.copy_completion_moved = true;
    try std.testing.expectEqual(@as(usize, 0), rt.copyPickerIndex(&app, &ambiguous));
    const many: [100]copy_targets.Target = @splat(.{ .name = "quote_once_upon_a_very_long_time", .text = "" });
    labels = try rt.storeCopyPickerLabels(&app, &many, "");
    try std.testing.expectEqual(many.len, labels.len);
    try std.testing.expectEqualStrings(many[99].name, labels[99]);

    // A new reply can assign the selected duplicate's suffix to different text.
    app.input_runtime.picker.resetInlinePickerEpisode();
    app.main_agent.session.replies = &.{ "```\nsame\nnew\n```", "```\nsame\nold\n```", "```\nsame\nfirst\n```" };
    try app.input_runtime.edit_state.setText(app.alloc, "/copy code_same_2");
    labels = try rt.copyPickerCompletions(&app, &app.main_agent);
    try std.testing.expectEqualStrings("code_same_2", labels[0]);
    try std.testing.expect(try rt.autocompleteCopyPickerSelection(&app, &app.main_agent));
    try std.testing.expect(app.input_runtime.picker.draft.copy_snapshot_count != null);
    app.main_agent.session.replies = &.{ "```\nsame\nalt\n```", "```\nsame\nnew\n```", "```\nsame\nold\n```" };
    try std.testing.expect(rt.copyPickerStale(&app, &app.main_agent));
    try std.testing.expect(!try rt.autocompleteCopyPickerSelection(&app, &app.main_agent));
    try std.testing.expectEqualStrings("/copy code_same_2", app.input_runtime.edit_state.input.items);
    app.input_runtime.picker.resetActiveCompletionIndex();
    try std.testing.expect(!(rt.copyPickerStale(&app, &app.main_agent)));
}

const FilePickerTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        stream: types.StreamState = .{},
    } = .{},
    shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
    file_completion_values: []const file_index.Candidate = &.{},
    file_completion_calls: usize = 0,
    file_index_refreshes: usize = 0,

    fn prepareDirectoryCompletion(self: *FilePickerTestApp) void {
        var results: [file_picker_completion_cap]file_index.SearchResult = undefined;
        for (self.file_completion_values, 0..) |value, i| results[i] = .{ .path = value.path, .kind = value.kind, .matched_spans = &.{} };
        const state = &self.input_runtime.picker.draft.file_completion;
        const rows = file_completion_state.Rows.copy(self.alloc, results[0..self.file_completion_values.len]) catch {
            state.stage(self.alloc, .{ .state = .ready }, .unavailable, null);
            return;
        };
        self.file_completion_calls += 1;
        state.stage(self.alloc, .{ .state = .ready }, if (rows.results.len == 0) .empty else .ready, rows);
    }

    pub fn refreshFileIndex(self: *FilePickerTestApp) void {
        self.file_index_refreshes += 1;
    }

    pub fn fileCompletionsDependOnIndex(_: *const FilePickerTestApp, query: []const u8) bool {
        return @import("../workspace/path_completion.zig").queryMode(query) == .workspace_index;
    }

    fn slashRegistry(_: *const FilePickerTestApp) command_specs.SlashRegistry {
        return .{};
    }

    fn deinit(self: *FilePickerTestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
    }

    fn fileCompletions(
        self: *FilePickerTestApp,
        _: []const u8,
        out: *[file_picker_completion_cap]file_index.SearchResult,
        _: *[file_picker_match_span_cap]file_index.MatchSpan,
        _: *[file_picker_path_storage_cap]u8,
    ) file_index.SearchError!usize {
        self.file_completion_calls += 1;
        const count = @min(self.file_completion_values.len, out.len);
        for (self.file_completion_values[0..count], 0..) |value, index| {
            out[index] = .{
                .path = value.path,
                .kind = value.kind,
                .matched_spans = &.{},
            };
        }
        return count;
    }

    pub fn isCurrentFileCompletion(_: *const FilePickerTestApp, _: bool, _: []const u8, _: file_index.CandidateKind) bool {
        return true;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const FilesystemFilePickerTestApp = struct {
    alloc: std.mem.Allocator,
    shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
    workspace_root: []const u8,
    workspace: app_workspace_runtime.State = .{},
    file_index: file_index.FileIndex = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        change_tracker: change_tracker.ChangeTracker = .{},
    } = .{},
    file_index_refreshes: usize = 0,

    pub fn refreshFileIndex(self: *FilesystemFilePickerTestApp) void {
        self.file_index_refreshes += 1;
    }

    pub fn reconcileDirectoryCompletion(self: *FilesystemFilePickerTestApp, eligible: bool) void {
        app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).reconcileDirectoryCompletion(self, eligible);
    }

    fn prepareDirectoryCompletion(self: *FilesystemFilePickerTestApp) void {
        app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).prepareDirectoryCompletion(self);
    }

    fn harvestDirectoryCompletion(self: *FilesystemFilePickerTestApp, eligible: bool) void {
        app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).harvestDirectoryCompletion(self, eligible);
    }

    fn deinit(self: *FilesystemFilePickerTestApp) void {
        app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).deinit(self);
        self.file_index.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
    }

    fn fileCompletions(
        self: *FilesystemFilePickerTestApp,
        query: []const u8,
        out: []file_index.SearchResult,
        match_spans: []file_index.MatchSpan,
        path_storage: []u8,
    ) app_workspace_runtime.FileCompletionError!usize {
        return app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).fileCompletions(
            self,
            query,
            out,
            match_spans,
            path_storage,
        );
    }

    pub fn fileCompletionsDependOnIndex(self: *const FilesystemFilePickerTestApp, query: []const u8) bool {
        return app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).fileCompletionsDependOnIndex(self, query);
    }

    pub fn isCurrentFileCompletion(
        self: *const FilesystemFilePickerTestApp,
        indexed: bool,
        path: []const u8,
        kind: file_index.CandidateKind,
    ) bool {
        return app_workspace_runtime.Runtime(FilesystemFilePickerTestApp).isCurrentFileCompletion(
            self,
            indexed,
            path,
            kind,
        );
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const inline_completion_test_slash_specs = [_]command_specs.SlashSpec{
    .{
        .kind = .help,
        .command = "/help",
        .help_entry = "/help",
    },
    .{
        .kind = .resume_session,
        .command = "/resume",
        .help_entry = "/resume",
    },
};
const inline_completion_test_slash_registry = command_specs.SlashRegistry.fromSpecs(inline_completion_test_slash_specs[0..]);

const InlineCompletionTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        session_persistence: struct {
            session_picker: struct {
                active: bool = false,
            } = .{},
        } = .{},
    } = .{},
    skills: skill_runtime.Runtime = .{},
    model_cache: struct {
        menu: struct {
            active: bool = false,
        } = .{},
    } = .{},
    shell: struct {
        layout: struct {
            cols: u16 = 80,
        } = .{},
        render_requests: render_request.RenderRequestState = .{},
    } = .{},

    fn slashRegistry(_: *const InlineCompletionTestApp) command_specs.SlashRegistry {
        return inline_completion_test_slash_registry;
    }

    fn deinit(self: *InlineCompletionTestApp) void {
        self.input_runtime.deinit(self.alloc);
        self.agent().pending_images.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const ModelPickerTestAgent = struct {
    effort: types.ReasoningEffort = .auto,
    fast_mode: bool = false,
    worker: struct {
        ultrafast_mode: bool = false,

        pub fn ultrafastMode(self: *const @This()) bool {
            return self.ultrafast_mode;
        }
    } = .{},
    session_persistence: struct {
        session_preferences: ?session_codec.DurableSessionPreferences = null,
    } = .{},
};

/// `main_agent` is the screen's agent and `hidden_agent` a subagent the picker
/// may change through `model_choice_target`. Each keeps its own fast mode, as
/// the app does: `fastModeOf` reads the agent's own flag. A subagent with
/// `session_preferences` has its own model; the screen's is `selected_model`.
const ModelPickerCompletionTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    main_agent: ModelPickerTestAgent = .{},
    hidden_agent: ModelPickerTestAgent = .{},
    screen_owner: ?*ModelPickerTestAgent = null,
    model_choice_target: ?*ModelPickerTestAgent = null,
    selected_model: std.ArrayList(u8) = .empty,
    shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},
    capability_reads: usize = 0,
    /// The only models the catalog names; null names every model.
    catalog: ?[]const []const u8 = null,

    fn deinit(self: *ModelPickerCompletionTestApp) void {
        if (self.hidden_agent.session_persistence.session_preferences) |*preferences| preferences.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
    }

    pub fn resolvedModelCapabilities(self: *ModelPickerCompletionTestApp, _: []const u8) model_capabilities.Capabilities {
        self.capability_reads += 1;
        return .{
            .reasoning_efforts = .fromSlice(&.{
                types.ReasoningEffort.literal("future-tier"),
                types.ReasoningEffort.literal("high"),
            }),
            .supports_fast_mode = true,
        };
    }

    pub fn fastModeOf(_: *const ModelPickerCompletionTestApp, agent: *const ModelPickerTestAgent) bool {
        return agent.fast_mode;
    }

    /// No model list: the step back under test reads completions only for a
    /// model without levels, and its test model has levels.
    pub fn modelCompletions(_: *const ModelPickerCompletionTestApp, _: []const u8, _: *[32][]const u8) usize {
        return 0;
    }

    /// Without a `catalog`, the catalog knows every model, so a model the
    /// list lacks still gets a row.
    pub fn catalogModelCompletion(self: *const ModelPickerCompletionTestApp, model: []const u8) ?[]const u8 {
        const listed = self.catalog orelse return model;
        for (listed) |id| {
            if (std.mem.eql(u8, id, model)) return id;
        }
        return null;
    }
};

noinline fn clobberCompletionStack() void {
    var bytes: [8192]u8 = undefined;
    @memset(&bytes, 0xa5);
    std.mem.doNotOptimizeAway(&bytes);
}

test "model picker effort completion labels survive capability resolution" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try rt.setModelComposerText(&app, "/model {s} ", .{"test/model"});
    const query = rt.modelPickerQuery(&app).?;

    const column = rt.effortColumn(&app, query);
    clobberCompletionStack();

    try std.testing.expectEqual(@as(usize, 3), column.count);
    try std.testing.expectEqualStrings("default", column.values[0].displayLabel());
    try std.testing.expectEqualStrings("future-tier", column.values[1].displayLabel());
    try std.testing.expectEqualStrings("high", column.values[2].displayLabel());
}

/// Applies one edit the person can make to the composer, through the same
/// composer state the keys use, with text from `pieces`. `app` holds an
/// `alloc` and an `input_runtime`.
pub fn applyRandomComposerEditForTest(app: anytype, random: std.Random, pieces: []const []const u8) !void {
    const alloc = app.alloc;
    const input = &app.input_runtime;
    const piece = pieces[random.uintLessThan(usize, pieces.len)];
    const max_len: usize = 4096;
    const Edit = enum { insert, backspace, delete, word_left, kill_word, kill_line, yank, undo, redo, move, replace_selection, replace_all };
    switch (random.enumValue(Edit)) {
        .insert => try input.insertionState().insertSlice(alloc, piece),
        .backspace => _ = input.deletionState(null).delete(alloc, .character_left),
        .delete => _ = input.deletionState(null).delete(alloc, .character_right),
        .word_left => _ = input.deletionState(null).delete(alloc, .word_left),
        .kill_word => _ = try input.killRingState(null).delete(alloc, .whitespace_word_left),
        .kill_line => _ = try input.killRingState(null).delete(alloc, .line_start),
        .yank => _ = try input.killRingState(null).yank(alloc, 1, max_len),
        .undo => _ = try input.undoState().undo(alloc),
        .redo => _ = try input.undoState().redo(alloc),
        .move => _ = input.edit_state.setCursor(random.uintAtMost(usize, input.edit_state.input.items.len)),
        .replace_selection => {
            const len = input.edit_state.input.items.len;
            const start = random.uintAtMost(usize, len);
            _ = input.edit_state.beginSelection(start);
            _ = input.edit_state.extendSelection(random.intRangeAtMost(usize, start, len));
            _ = try input.replacementState(null).replaceSelectionOrInsertSliceBounded(alloc, piece, max_len);
            _ = input.edit_state.clearSelection();
        },
        .replace_all => try input.textReplacementState().replace(alloc, piece),
    }
}

fn expectSameModelColumnForTest(expected: ?picker_state.ModelPickerQuery, actual: ?picker_state.ModelPickerQuery) !void {
    try std.testing.expectEqual(expected == null, actual == null);
    const want = expected orelse return;
    const got = actual.?;
    try std.testing.expectEqual(want.stage, got.stage);
    try std.testing.expectEqual(want.command, got.command);
    try std.testing.expectEqualStrings(want.query, got.query);
    try std.testing.expectEqual(want.token_start, got.token_start);
    try std.testing.expectEqualStrings(want.model, got.model);
    try std.testing.expect(want.effort.eql(got.effort));
}

test "a /model column follows its text whatever edits made it" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    const catalog = [_][]const u8{"test/model"};
    const pieces = [_][]const u8{ "/model ", "/effort ", "/mod", "test/model", "test/mode", " ", "  ", "high", "hig", "future-tier", "default", "fast", "normal", "x" };
    var prng = std.Random.DefaultPrng.init(0x6d6f_6465_6c00);
    const random = prng.random();
    const sequence_count = 2000;
    const max_edits = 14;
    for (0..sequence_count) |_| {
        var edited = ModelPickerCompletionTestApp{ .alloc = alloc, .catalog = &catalog };
        defer edited.deinit();
        for (0..random.intRangeAtMost(usize, 1, max_edits)) |_| {
            try applyRandomComposerEditForTest(&edited, random, &pieces);
        }

        var fresh = ModelPickerCompletionTestApp{ .alloc = alloc, .catalog = &catalog };
        defer fresh.deinit();
        try fresh.input_runtime.edit_state.setText(alloc, edited.input_runtime.edit_state.input.items);
        try expectSameModelColumnForTest(rt.modelPickerQuery(&fresh), rt.modelPickerQuery(&edited));
    }
}

test "erasing from the speed column keeps the effort column with the typed level" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    const catalog = [_][]const u8{"test/model"};
    var app = ModelPickerCompletionTestApp{ .alloc = alloc, .catalog = &catalog };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/model test/model high ");
    try std.testing.expectEqual(picker_state.ModelPickerStage.fast, rt.modelPickerQuery(&app).?.stage);

    try std.testing.expect(app.input_runtime.deletionState(null).delete(alloc, .character_left));
    const effort = rt.modelPickerQuery(&app).?;
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, effort.stage);
    try std.testing.expectEqualStrings("high", effort.query);
    try std.testing.expectEqualStrings("test/model", effort.model);

    try std.testing.expect(try app.input_runtime.killRingState(null).delete(alloc, .whitespace_word_left));
    try std.testing.expectEqual(picker_state.ModelPickerStage.effort, rt.modelPickerQuery(&app).?.stage);
    try std.testing.expectEqualStrings("", rt.modelPickerQuery(&app).?.query);
}

/// Opens the speed stage of a pick of "test/model" at the level "high", as the
/// `/model` column leaves it when the model has levels and speeds.
fn openModelPickerSpeedStageForTest(comptime Rt: type, app: *ModelPickerCompletionTestApp) !void {
    try Rt.setModelComposerText(app, "/model {s} {s} ", .{ "test/model", "high" });
}

/// The speed the open speed column highlights.
fn speedHighlightForTest(comptime Rt: type, app: *ModelPickerCompletionTestApp) []const u8 {
    const query = Rt.modelPickerQuery(app).?;
    const column = Rt.speedColumn(app, query, query.capabilities);
    return column.labels[column.index];
}

/// The level the open effort column highlights.
fn effortHighlightForTest(comptime Rt: type, app: *ModelPickerCompletionTestApp) []const u8 {
    const column = Rt.effortColumn(app, Rt.modelPickerQuery(app).?);
    return column.values[column.index].displayLabel();
}

test "model picker speed column starts on the choice target's speed, not the screen's" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    app.model_choice_target = &app.hidden_agent;
    for ([_]bool{ false, true }) |hidden_fast| {
        app.main_agent.fast_mode = !hidden_fast;
        app.hidden_agent.fast_mode = hidden_fast;
        try openModelPickerSpeedStageForTest(rt, &app);
        try std.testing.expectEqualStrings(if (hidden_fast) "fast" else "normal", speedHighlightForTest(rt, &app));

        // Left to the effort column and Enter again start on it too.
        try std.testing.expect(try rt.stepBackModelPicker(&app, &app.main_agent));
        try std.testing.expectEqualStrings("/model test/model ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("high", effortHighlightForTest(rt, &app));
        try openModelPickerSpeedStageForTest(rt, &app);
        try std.testing.expectEqualStrings(if (hidden_fast) "fast" else "normal", speedHighlightForTest(rt, &app));
    }
}

test "model picker speed column follows the screen's fast mode without a choice target" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    app.hidden_agent.fast_mode = false;
    app.main_agent.fast_mode = true;
    try openModelPickerSpeedStageForTest(rt, &app);
    try std.testing.expectEqualStrings("fast", speedHighlightForTest(rt, &app));

    app.main_agent.fast_mode = false;
    app.hidden_agent.fast_mode = true;
    try std.testing.expectEqualStrings("normal", speedHighlightForTest(rt, &app));
}

// This test covers the Fast mode of a pick without a speed stage. The pick's
// effort is not tested here: that pick runs the whole session chain. A model
// with no effort levels and no speed ignores both values, because the effort
// applies only with levels and the speed is clamped without fast support.
test "model picker pick without a speed stage keeps the choice target's fast mode" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    app.main_agent.fast_mode = true;
    app.hidden_agent.fast_mode = false;
    app.model_choice_target = &app.hidden_agent;
    try std.testing.expect(!rt.pickerFastMode(&app, &app.main_agent, "test/model"));

    app.model_choice_target = null;
    try std.testing.expect(rt.pickerFastMode(&app, &app.main_agent, "test/model"));
}

/// The screen's agent runs "main/model" and the choice target, a subagent,
/// runs "hidden/model". The model list is empty, so only the model in use
/// gets a row.
fn setChoiceTargetModelsForTest(alloc: std.mem.Allocator, app: *ModelPickerCompletionTestApp) !void {
    try app.selected_model.appendSlice(alloc, "main/model");
    app.hidden_agent.session_persistence.session_preferences = .{
        .model = try alloc.dupe(u8, "hidden/model"),
        .effort = .auto,
        .fast_mode = false,
    };
    app.model_choice_target = &app.hidden_agent;
}

test "model column starts on the choice target's model, not the screen's" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try setChoiceTargetModelsForTest(alloc, &app);

    var buf: [32][]const u8 = undefined;
    const column = rt.modelColumn(&app, "", &buf);
    try std.testing.expectEqual(@as(usize, 1), column.rows.len);
    try std.testing.expectEqualStrings("hidden/model", column.rows[column.index]);
    // A typed query lists only its matches.
    try std.testing.expectEqual(@as(usize, 0), rt.modelColumn(&app, "x", &buf).rows.len);
}

test "model picker speed column starts on the choice target's ultrafast speed" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    app.model_choice_target = &app.hidden_agent;
    app.hidden_agent.worker.ultrafast_mode = true;
    try std.testing.expectEqualStrings("ultrafast", rt.speedInUse(&app));

    app.main_agent.worker.ultrafast_mode = true;
    app.hidden_agent.worker.ultrafast_mode = false;
    try std.testing.expectEqualStrings("normal", rt.speedInUse(&app));
}

test "model picker speed autocomplete reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try openModelPickerSpeedStageForTest(rt, &app);
    app.capability_reads = 0;

    try rt.autocompleteModelPickerSelection(&app);
    try std.testing.expectEqualStrings("/model test/model high normal", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "model picker effort autocomplete reads the picked model's capabilities once" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try rt.setModelComposerText(&app, "/model {s} ", .{"test/model"});
    app.capability_reads = 0;

    try rt.autocompleteModelPickerSelection(&app);
    try std.testing.expectEqualStrings("/model test/model default", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.capability_reads);
}

test "an effort column starts on the level in use, whatever opened it" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try app.selected_model.appendSlice(alloc, "test/model");
    // "xhigh" is not a level of the model, which runs at "high" for it.
    const cases = [_]struct { wish: types.ReasoningEffort, shown: []const u8 }{
        .{ .wish = .auto, .shown = "default" },
        .{ .wish = types.ReasoningEffort.literal("future-tier"), .shown = "future-tier" },
        .{ .wish = types.ReasoningEffort.literal("xhigh"), .shown = "high" },
    };
    for (cases) |case| {
        app.main_agent.effort = case.wish;
        for ([_][]const u8{ "/model test/model ", "/effort " }) |text| {
            try app.input_runtime.textReplacementState().replace(alloc, text);
            try std.testing.expectEqualStrings(case.shown, effortHighlightForTest(rt, &app));
        }
        try rt.openCurrentEffortPicker(&app);
        try std.testing.expectEqualStrings(case.shown, effortHighlightForTest(rt, &app));
    }
}

test "an effort highlight keeps its level while a filter shows it, then goes back to the level in use" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    app.main_agent.effort = types.ReasoningEffort.literal("future-tier");
    try rt.setModelComposerText(&app, "/model {s} ", .{"test/model"});
    try std.testing.expectEqualStrings("future-tier", effortHighlightForTest(rt, &app));

    // A filter that hides the level in use shows its best match, and erasing
    // it shows the level in use again.
    try app.input_runtime.insertionState().insertSlice(alloc, "h");
    try std.testing.expectEqualStrings("high", effortHighlightForTest(rt, &app));
    try std.testing.expect(app.input_runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expectEqualStrings("future-tier", effortHighlightForTest(rt, &app));

    // A level the arrows chose stays while the filter shows it.
    try rt.navigateModelPicker(&app, 1, list_window.default_max_picker_rows);
    try std.testing.expectEqualStrings("high", effortHighlightForTest(rt, &app));
    try app.input_runtime.insertionState().insertSlice(alloc, "i");
    try std.testing.expectEqualStrings("high", effortHighlightForTest(rt, &app));

    // Tab writes it, and the column it filters to still highlights it.
    try rt.autocompleteModelPickerSelection(&app);
    try std.testing.expectEqualStrings("/model test/model high", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("high", effortHighlightForTest(rt, &app));

    // Text that is no longer the command forgets the highlight.
    try app.input_runtime.textReplacementState().replace(alloc, "/model test/model");
    try app.input_runtime.insertionState().insertSlice(alloc, " ");
    try std.testing.expectEqualStrings("future-tier", effortHighlightForTest(rt, &app));
    try rt.navigateModelPicker(&app, 1, list_window.default_max_picker_rows);
    try std.testing.expect(try app.input_runtime.killRingState(null).delete(alloc, .line_start));
    try std.testing.expect(app.input_runtime.picker.draft.effort_highlight == null);
}

test "a pick of the level a model runs at keeps the saved effort" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(ModelPickerCompletionTestApp);
    var app = ModelPickerCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    const capabilities = app.resolvedModelCapabilities("test/model");
    const high = types.ReasoningEffort.literal("high");
    const future = types.ReasoningEffort.literal("future-tier");

    // "xhigh" runs at "high" here, so a pick of "high" keeps "xhigh" for the
    // models that offer it.
    app.main_agent.effort = types.ReasoningEffort.literal("xhigh");
    try std.testing.expect(rt.pickedEffort(&app, &app.main_agent, capabilities, high).eql(app.main_agent.effort));
    try std.testing.expect(rt.pickedEffort(&app, &app.main_agent, capabilities, future).eql(future));
    try std.testing.expect(rt.pickedEffort(&app, &app.main_agent, capabilities, .auto).eql(.auto));

    // The choice target's saved effort decides, not the screen's.
    app.model_choice_target = &app.hidden_agent;
    try std.testing.expect(rt.pickedEffort(&app, &app.main_agent, capabilities, high).eql(high));
}

test "inline slash completion uses the shared visible suffix and acceptance path" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    var app = InlineCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "explain /he");

    const completion = rt.visibleInlineCompletion(&app, (&app).agent()).?;
    try std.testing.expectEqualStrings("lp", completion.suffix());
    try std.testing.expectEqualStrings(
        "lp",
        rt.visibleInlineSlashCompletion(&app, (&app).agent()).?.suffix,
    );
    try std.testing.expectEqual(
        edit_contract.InsertResult.limit_exceeded,
        try rt.autocompleteInlineCompletion(&app, (&app).agent(), app.input_runtime.edit_state.input.items.len),
    );
    try std.testing.expectEqualStrings("explain /he", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        try rt.autocompleteInlineCompletion(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings("explain /help", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(app.input_runtime.edit_state.input.items.len, app.input_runtime.edit_state.cursor);
}

test "inline slash completion stays inactive when its suffix cannot render" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    var app = InlineCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "x /he");

    app.shell.layout.cols = 7;
    try std.testing.expectEqual(
        @as(?InlineSlashCompletion, null),
        rt.visibleInlineSlashCompletion(&app, (&app).agent()),
    );
    try std.testing.expectEqual(
        edit_contract.InsertResult.inactive,
        try rt.autocompleteInlineCompletion(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings("x /he", app.input_runtime.edit_state.input.items);

    app.shell.layout.cols = 8;
    try std.testing.expectEqualStrings(
        "lp",
        rt.visibleInlineSlashCompletion(&app, (&app).agent()).?.suffix,
    );
}

test "root slash query is dismissible only while candidates are visible" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    var app = InlineCompletionTestApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/hezzzzz");

    try std.testing.expectEqual(@as(usize, 0), rt.visibleSlashCompletionCount(&app, (&app).agent()));
    try std.testing.expect(!rt.dismissVisibleInlinePicker(&app, (&app).agent()));
    try std.testing.expect(!app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state));

    try app.input_runtime.textReplacementState().replace(alloc, "/he");
    try std.testing.expect(rt.visibleSlashCompletionCount(&app, (&app).agent()) > 0);
    try std.testing.expect(rt.dismissVisibleInlinePicker(&app, (&app).agent()));
    try std.testing.expect(app.input_runtime.picker.isInlinePickerDismissed(&app.input_runtime.edit_state));
}

test "root slash completion follows multiline and command argument ownership" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    const skills = [_]skill_runtime.Skill{.{
        .name = "resume-helper",
        .description = "resume a workflow",
        .path = "/tmp/resume-helper/SKILL.md",
        .source = .global_fx,
    }};
    var app = InlineCompletionTestApp{
        .alloc = alloc,
        .skills = .{ .items = @constCast(&skills) },
    };
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "\n   /");
    try std.testing.expect(rt.visibleSlashCompletionCount(&app, (&app).agent()) > 0);

    try app.input_runtime.textReplacementState().replace(alloc, "/resume ");
    try std.testing.expectEqual(@as(usize, 0), rt.visibleSlashCompletionCount(&app, (&app).agent()));
    try std.testing.expect(!rt.dismissVisibleInlinePicker(&app, (&app).agent()));
}

test "inline skill completion stays inactive when its suffix cannot render" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    var app = InlineCompletionTestApp{
        .alloc = alloc,
        .skills = .{ .items = @constCast(&skills) },
    };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "x $man");

    app.shell.layout.cols = 8;
    try std.testing.expectEqual(
        @as(?InlineSkillCompletion, null),
        rt.visibleInlineSkillCompletion(&app, (&app).agent()),
    );
    try std.testing.expectEqual(
        edit_contract.InsertResult.inactive,
        try rt.autocompleteInlineCompletion(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings("x $man", app.input_runtime.edit_state.input.items);

    app.shell.layout.cols = 9;
    try std.testing.expectEqualStrings(
        "aged-menu",
        rt.visibleInlineSkillCompletion(&app, (&app).agent()).?.suffix,
    );
}

/// An app with a skills menu and a footer that counts each read of its row
/// budget, which copies the queued steering messages.
const SkillsMoveTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    skills: skill_runtime.Runtime = .{},
    shell: struct {
        layout: struct { rows: u16 = 40, cols: u16 = 100, content_bottom: u16 = 30 } = .{},
    } = .{},
    main_agent: struct {
        pending_images: std.ArrayList(types.ImageAttachment) = .empty,
        worker: struct {
            snapshot_calls: usize = 0,

            pub fn snapshotSteeringPresentation(self: *@This(), _: std.mem.Allocator) !worker_runtime.SteeringPresentationSnapshot {
                self.snapshot_calls += 1;
                return .{};
            }
        } = .{},
    } = .{},
};

test "an arrow key reads no footer for the skills menu while it is closed" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(SkillsMoveTestApp);
    const skills = [_]skill_runtime.Skill{
        .{ .name = "skill-a", .description = "", .path = "/tmp/skill-a/SKILL.md", .source = .global_fx },
        .{ .name = "skill-b", .description = "", .path = "/tmp/skill-b/SKILL.md", .source = .global_fx },
    };
    var app = SkillsMoveTestApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.input_runtime.deinit(alloc);

    try std.testing.expect(!try rt.routeSkillsMenuMove(&app, &app.main_agent, 1));
    try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.snapshot_calls);

    // Open, the move reads the footer's rows once and moves the selection.
    app.skills.openMenu(app.input_runtime.edit_state.input.items);
    try std.testing.expect(try rt.routeSkillsMenuMove(&app, &app.main_agent, 1));
    try std.testing.expectEqual(@as(usize, 1), app.main_agent.worker.snapshot_calls);
    try std.testing.expectEqual(@as(usize, 1), app.skills.menu.selected_index);
}

test "an arrow key leaves a hidden $ mention menu alone and reads no footer" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(SkillsMoveTestApp);
    // `$alpha.` is a finished mention, so no menu is drawn, but the
    // description still matches it.
    const skills = [_]skill_runtime.Skill{
        .{ .name = "alpha-tool", .description = "runs alpha. workflow", .path = "/tmp/alpha-tool/SKILL.md", .source = .global_fx },
    };
    var app = SkillsMoveTestApp{ .alloc = alloc, .skills = .{ .items = @constCast(&skills) } };
    defer app.input_runtime.deinit(alloc);

    for ([_][]const u8{ "$missing", "$alpha." }) |mention| {
        try app.input_runtime.edit_state.setText(alloc, mention);
        app.skills.openMenuAt(.dollar, .{ .start = 0, .end = mention.len }, mention);
        try std.testing.expect(app.skills.menu.active);
        try std.testing.expect(!app.skills.menuVisible(mention));
        try std.testing.expect(!try rt.routeSkillsMenuMove(&app, &app.main_agent, -1));
        try std.testing.expectEqual(@as(usize, 0), app.main_agent.worker.snapshot_calls);
    }
    try std.testing.expect(app.skills.menuItemCount(app.input_runtime.edit_state.input.items) > 0);
}

test "model picker ownership suppresses inline skill completion" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    var app = InlineCompletionTestApp{
        .alloc = alloc,
        .skills = .{ .items = @constCast(&skills) },
    };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "/model anything $man");

    try std.testing.expect(app.input_runtime.picker.activeModelCommand(&app.input_runtime.edit_state) != null);
    try std.testing.expectEqual(
        @as(?InlineSkillCompletion, null),
        rt.visibleInlineSkillCompletion(&app, (&app).agent()),
    );
    try std.testing.expectEqual(
        edit_contract.InsertResult.inactive,
        try rt.autocompleteInlineCompletion(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings("/model anything $man", app.input_runtime.edit_state.input.items);
}

test "dedicated catalog ownership suppresses inline skill completion" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(InlineCompletionTestApp);
    const skills = [_]skill_runtime.Skill{.{
        .name = "managed-menu",
        .description = "",
        .path = "/tmp/managed-menu/SKILL.md",
        .source = .global_fx,
    }};
    var app = InlineCompletionTestApp{
        .alloc = alloc,
        .skills = .{ .items = @constCast(&skills) },
    };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "x $man");

    try std.testing.expect(rt.visibleInlineSkillCompletion(&app, (&app).agent()) != null);

    app.input_runtime.help_menu.active = true;
    try expectInlineSkillCompletionInactive(&app);
    app.input_runtime.help_menu.active = false;

    app.input_runtime.settings_menu.active = true;
    try expectInlineSkillCompletionInactive(&app);
    app.input_runtime.settings_menu.active = false;

    app.model_cache.menu.active = true;
    try expectInlineSkillCompletionInactive(&app);
    app.model_cache.menu.active = false;

    app.agent().session_persistence.session_picker.active = true;
    try expectInlineSkillCompletionInactive(&app);
    app.agent().session_persistence.session_picker.active = false;

    app.skills.menu.active = true;
    try expectInlineSkillCompletionInactive(&app);

    try std.testing.expect(app.skills.menu.active);
    try std.testing.expectEqualStrings("x $man", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.skill_tokens.items.len);
}

fn expectInlineSkillCompletionInactive(app: *InlineCompletionTestApp) !void {
    const rt = CompletionRuntime(InlineCompletionTestApp);
    try std.testing.expectEqual(
        @as(?InlineSkillCompletion, null),
        rt.visibleInlineSkillCompletion(app, agents.screenAgentOf(app)),
    );
    try std.testing.expectEqual(
        edit_contract.InsertResult.inactive,
        try rt.autocompleteInlineCompletion(app, agents.screenAgentOf(app), 4096),
    );
}

test "file picker disabled profile never claims literal input or prepares rows" {
    const DisabledApp = struct {
        pub const host_profile = runtime_profile.wasm;
        main_agent: struct {} = .{},
        input_runtime: core_input_runtime.Runtime = .{},
        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const rt = CompletionRuntime(DisabledApp);
    var app: DisabledApp = .{};
    defer app.input_runtime.deinit(std.testing.allocator);
    try app.input_runtime.textReplacementState().replace(std.testing.allocator, "@./file");
    rt.prepareFilePicker(&app, (&app).agent());
    rt.reconcileFilePicker(&app, (&app).agent());
    rt.collectFilePickerFacts(&app, (&app).agent());
    const workspace_rt = app_workspace_runtime.Runtime(DisabledApp);
    workspace_rt.prepareDirectoryCompletion(&app);
    workspace_rt.reconcileDirectoryCompletion(&app, true);
    workspace_rt.harvestDirectoryCompletion(&app, true);
    workspace_rt.requestStop(&app);
    try std.testing.expect(!rt.hasFileQuery(&app));
    try std.testing.expect(!rt.filePickerOwnsSurface(&app, (&app).agent()));
    try std.testing.expectEqual(@as(?edit_contract.InsertResult, null), try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096));
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096));
    try std.testing.expect(!app.input_runtime.picker.draft.file_completion.active);
    try std.testing.expectEqualStrings("@./file", app.input_runtime.edit_state.input.items);
}

test "file picker defers bare at refresh until the settled query mode" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.edit_state.insertSlice(alloc, "@");
    rt.reconcileFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.file_index_refreshes);
    try app.input_runtime.edit_state.insertSlice(alloc, "~");
    rt.reconcileFilePicker(&app, (&app).agent());
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 0), app.file_index_refreshes);
    try std.testing.expect(!app.input_runtime.picker.draft.file_completion.indexed);
    // A mode change inside the same occurrence must still refresh the index.
    try app.input_runtime.edit_state.insertSlice(alloc, "notes");
    rt.reconcileFilePicker(&app, (&app).agent());
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refreshes);
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_index_refreshes);
}

test "file picker resize invalidation blocks acceptance without another lookup" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{ .alloc = alloc, .file_completion_values = &.{.{ .path = "file.txt", .kind = .file }} };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "@file");
    try presentFilePickerForTest(&app);
    app.shell.render_requests.observeResizeSignal(0, 100);
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@file", app.input_runtime.edit_state.input.items);
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
    app.shell.render_requests.completeResizeGeometry(false);
    rt.acknowledgeFilePicker(&app, (&app).agent(), rt.filePickerView(&app).receipt.?);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
}

test "file picker preparation caches data but requires an explicit visible receipt" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{ .alloc = alloc, .file_completion_values = &.{.{ .path = "file.txt", .kind = .file }} };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "@file");
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@file", app.input_runtime.edit_state.input.items);
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
    rt.acknowledgeFilePicker(&app, (&app).agent(), rt.filePickerView(&app).receipt.?);
    rt.navigateFilePicker(&app, (&app).agent(), 1);
    _ = rt.filePickerView(&app);
    rt.prepareFilePicker(&app, (&app).agent());
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqual(@as(usize, 1), app.file_completion_calls);
    try std.testing.expectEqualStrings("@file.txt ", app.input_runtime.edit_state.input.items);
}

fn presentFilePickerForTest(app: anytype) !void {
    const rt = CompletionRuntime(@TypeOf(app.*));
    rt.prepareFilePicker(app, agents.screenAgentOf(app));
    if (comptime @TypeOf(app.*) == FilesystemFilePickerTestApp) {
        while (app.input_runtime.picker.draft.file_completion.directory_request != null) {
            rt.collectFilePickerFacts(app, agents.screenAgentOf(app));
            try std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake);
        }
        // As in the event loop, each frame prepares the picker again before it paints.
        rt.prepareFilePicker(app, agents.screenAgentOf(app));
    }
    if (rt.filePickerView(app).receipt) |receipt| rt.acknowledgeFilePicker(app, agents.screenAgentOf(app), receipt);
}

test "a folder list without its highlighted path takes no row on Enter or Tab until an arrow moves the highlight" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    const listed = [_]file_index.Candidate{
        .{ .path = "./a.txt", .kind = .file },
        .{ .path = "./b.txt", .kind = .file },
        .{ .path = "./c.txt", .kind = .file },
    };
    var app = FilePickerTestApp{ .alloc = alloc, .file_completion_values = &listed };
    defer app.deinit();
    const state = &app.input_runtime.picker.draft.file_completion;
    try app.input_runtime.textReplacementState().replace(alloc, "@./");
    try presentFilePickerForTest(&app);
    try std.testing.expect(!state.searchesIndex());
    rt.navigateFilePicker(&app, (&app).agent(), 2);
    // The folder lists again, and a frame shows it still listing.
    state.stage(alloc, .{ .state = .ready }, .loading, null);
    try presentFilePickerForTest(&app);
    app.file_completion_values = listed[0..2];
    state.retry();
    rt.prepareFilePicker(&app, (&app).agent());
    const view = rt.filePickerView(&app);
    try std.testing.expectEqual(file_completion_state.Status.stale, view.status);
    try std.testing.expect(view.receipt.?.selected == null);
    rt.acknowledgeFilePicker(&app, (&app).agent(), view.receipt.?);

    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@./", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096));
    try std.testing.expectEqualStrings("@./", app.input_runtime.edit_state.input.items);
    // Tab asks for the folder again, the next frame lists it, and its rows
    // still lack the path.
    try std.testing.expect(state.lookup_dirty);
    const listings = app.file_completion_calls;
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(listings + 1, app.file_completion_calls);
    try std.testing.expectEqual(file_completion_state.Status.stale, rt.filePickerView(&app).status);
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@./", app.input_runtime.edit_state.input.items);

    rt.navigateFilePicker(&app, (&app).agent(), 1);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@./a.txt ", app.input_runtime.edit_state.input.items);
}

test "streaming file selection commits the selected path" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{
        .alloc = alloc,
        .file_completion_values = &.{.{ .path = "src/main.zig", .kind = .file }},
    };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "review @src/mai");
    app.agent().stream.active = true;
    try presentFilePickerForTest(&app);

    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?,
    );
    try std.testing.expectEqualStrings("review @src/main.zig ", app.input_runtime.edit_state.input.items);
}

test "file picker encodes literal quotes without reopening quote grammar" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{
        .alloc = alloc,
        .file_completion_values = &.{.{ .path = "\"weird", .kind = .file }},
    };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "@we");
    try presentFilePickerForTest(&app);

    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings("@\"\\\"weird\" ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
}

test "file picker quoted middle replacement preserves only the outside tail" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app = FilePickerTestApp{ .alloc = alloc, .file_completion_values = &.{.{ .path = "a\\b.txt", .kind = .file }} };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "read @\"a\\\\old.txt\" suffix");
    app.input_runtime.edit_state.cursor = "read @\"a\\\\".len;
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096));
    try std.testing.expectEqualStrings("read @\"a\\\\b.txt\" suffix", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual("read @\"a\\\\b.txt\" ".len, app.input_runtime.edit_state.cursor);
}

test "filesystem file picker pipeline drills into a directory and selects a file" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/space dir");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "workspace/space dir/item.txt",
        .data = "inside",
    });

    const io_mod = @import("../shared/io.zig");
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{
        .alloc = alloc,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "@./space");
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings(
        "@\"./space dir/",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expectEqualStrings(
        "./space dir/",
        app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state).?.query,
    );

    try app.input_runtime.edit_state.insertSlice(alloc, "item");
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096),
    );
    try std.testing.expectEqualStrings(
        "@\"./space dir/item.txt\" ",
        app.input_runtime.edit_state.input.items,
    );
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
}

test "an opened @ picker lists mentioned and edited files first and keeps them while typing" {
    const alloc = std.testing.allocator;
    var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = "/w" };
    defer app.deinit();
    try app.file_index.buildFromCandidates(alloc, &.{
        .{ .path = "AGENTS.md", .kind = .file },
        .{ .path = "a.txt", .kind = .file },
        .{ .path = "b.txt", .kind = .file },
        .{ .path = "c.txt", .kind = .file },
        .{ .path = "d.txt", .kind = .file },
        .{ .path = "src/data.txt", .kind = .file },
    });
    try app.input_runtime.composer_history.installTextEntries(alloc, &.{ "old @b.txt", "see @c.txt" });
    try app.agent().change_tracker.pushOperation(alloc, .{ .kind = .edit, .path = try alloc.dupe(u8, "/w/d.txt"), .previous_content = null });

    try app.input_runtime.textReplacementState().replace(alloc, "fix @");
    try presentFilePickerForTest(&app);
    const view = CompletionRuntime(FilesystemFilePickerTestApp).filePickerView(&app);
    const expected = [_][]const u8{ "c.txt", "d.txt", "b.txt", "AGENTS.md", "a.txt", "src/data.txt" };
    try std.testing.expectEqual(expected.len, view.items.len);
    for (expected, view.items) |want, got| try std.testing.expectEqualStrings(want, got.path);

    try app.agent().change_tracker.pushOperation(alloc, .{ .kind = .edit, .path = try alloc.dupe(u8, "/w/a.txt"), .previous_content = null });
    try app.input_runtime.edit_state.insertSlice(alloc, "txt");
    try presentFilePickerForTest(&app);
    const typed = CompletionRuntime(FilesystemFilePickerTestApp).filePickerView(&app);
    const expected_typed = [_][]const u8{ "b.txt", "c.txt", "d.txt", "a.txt", "src/data.txt" };
    try std.testing.expectEqual(expected_typed.len, typed.items.len);
    for (expected_typed, typed.items) |want, got| try std.testing.expectEqualStrings(want, got.path);
}

test "filesystem file picker lists an opened folder first and Enter selects it" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/space dir");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "workspace/space dir/item.txt",
        .data = "inside",
    });

    const io_mod = @import("../shared/io.zig");
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{
        .alloc = alloc,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "@./space");
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096));
    try std.testing.expectEqualStrings("@\"./space dir/", app.input_runtime.edit_state.input.items);

    try presentFilePickerForTest(&app);
    const folder = app.input_runtime.picker.draft.file_completion.selected(0).?;
    try std.testing.expectEqualStrings("./space dir", folder.path);
    try std.testing.expectEqual(file_index.CandidateKind.directory, folder.kind);
    try std.testing.expectEqualStrings("./space dir/item.txt", app.input_runtime.picker.draft.file_completion.selected(1).?.path);

    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@\"./space dir/\" ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.picker.activeFilePickerQuery(&app.input_runtime.edit_state) == null);
}

test "filesystem file picker releases a held folder frame only with its rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "workspace/tree");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "workspace/tree/leaf.txt", .data = "leaf" });

    const io_mod = @import("../shared/io.zig");
    const workspace_root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, "workspace");
    defer alloc.free(workspace_root);

    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{
        .alloc = alloc,
        .workspace_root = workspace_root,
    };
    defer app.deinit();

    try app.input_runtime.textReplacementState().replace(alloc, "@./tree/");
    rt.prepareFilePicker(&app, (&app).agent());
    // The clock stands still, so the wait can end only because the rows arrived.
    const now_ms: i64 = 1_000;
    var polls: usize = 0;
    while (rt.holdFrameForFileListing(&app, (&app).agent(), now_ms)) : (polls += 1) {
        if (polls == 5_000) return error.TestUnexpectedResult;
        std.Io.sleep(std.testing.io, .fromMilliseconds(1), .awake) catch unreachable;
    }
    const view = rt.filePickerView(&app);
    try std.testing.expectEqual(file_completion_state.Status.ready, view.status);
    try std.testing.expectEqual(@as(usize, 2), view.items.len);
    try std.testing.expectEqualStrings("./tree", view.items[0].path);
    try std.testing.expectEqualStrings("./tree/leaf.txt", view.items[1].path);
    try std.testing.expect(!rt.fileListingHoldPending(&app, now_ms));
}

fn indexedTestWorkspace(alloc: std.mem.Allocator, tmp: *std.testing.TmpDir, candidates: []const file_index.Candidate) ![]u8 {
    for (candidates) |candidate| {
        const path = try std.mem.concat(alloc, u8, &.{ "workspace/", candidate.path });
        defer alloc.free(path);
        switch (candidate.kind) {
            .directory => try tmp.dir.createDirPath(std.testing.io, path),
            .file => {
                try tmp.dir.createDirPath(std.testing.io, std.Io.Dir.path.dirname(path).?);
                try tmp.dir.writeFile(std.testing.io, .{ .sub_path = path, .data = "x" });
            },
        }
    }
    return @import("../shared/io.zig").dirRealpathAlloc(alloc, tmp.dir, "workspace");
}

/// Indexes `candidates` with the workspace as the index's only root, as a scope would.
fn indexTestCandidates(app: *FilesystemFilePickerTestApp, candidates: []const file_index.Candidate) !void {
    try app.file_index.buildFromCandidates(app.alloc, candidates);
    const roots = try app.alloc.alloc([]u8, 1);
    errdefer app.alloc.free(roots);
    roots[0] = try app.alloc.dupe(u8, app.workspace_root);
    app.file_index.roots = roots;
}

fn submittedFilePickerText(app: *FilesystemFilePickerTestApp, text: []const u8) ![]const u8 {
    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    try app.input_runtime.textReplacementState().replace(app.alloc, text);
    try presentFilePickerForTest(app);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(app, app.agent(), 4096)).?);
    return app.input_runtime.edit_state.input.items;
}

test "filesystem file picker searches the index when a relative folder does not exist" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidates = [_]file_index.Candidate{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/core", .kind = .directory },
        .{ .path = "src/core/workspace", .kind = .directory },
        .{ .path = "src/core/workspace/file_index.zig", .kind = .file },
    };
    const workspace_root = try indexedTestWorkspace(alloc, &tmp, &candidates);
    defer alloc.free(workspace_root);
    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = workspace_root };
    defer app.deinit();
    try indexTestCandidates(&app, &candidates);

    try app.input_runtime.textReplacementState().replace(alloc, "@core/workspace/file");
    try presentFilePickerForTest(&app);
    const view = rt.filePickerView(&app);
    try std.testing.expectEqual(file_completion_state.Status.ready, view.status);
    try std.testing.expectEqualStrings("src/core/workspace/file_index.zig", view.items[0].path);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@src/core/workspace/file_index.zig ", app.input_runtime.edit_state.input.items);

    // A folder named from the workspace root, home, or `/` stays exact.
    try app.input_runtime.textReplacementState().replace(alloc, "@./core/workspace/file");
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(file_completion_state.Status.unavailable, rt.filePickerView(&app).status);
}

test "filesystem file picker inserts an index row for a missing folder as an index query does" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidates = [_]file_index.Candidate{
        .{ .path = "docs dir/core/notes.txt", .kind = .file },
        .{ .path = "~notes/core/plan.txt", .kind = .file },
    };
    const workspace_root = try indexedTestWorkspace(alloc, &tmp, &candidates);
    defer alloc.free(workspace_root);
    var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = workspace_root };
    defer app.deinit();
    try indexTestCandidates(&app, &candidates);

    for ([_][2][]const u8{ .{ "@core/notes", "@notes.txt" }, .{ "@core/plan", "@plan.txt" } }) |queries| {
        const from_missing_folder = try alloc.dupe(u8, try submittedFilePickerText(&app, queries[0]));
        defer alloc.free(from_missing_folder);
        try std.testing.expectEqualStrings(try submittedFilePickerText(&app, queries[1]), from_missing_folder);
    }
    try std.testing.expectEqualStrings("@./~notes/core/plan.txt ", app.input_runtime.edit_state.input.items);
}

test "filesystem file picker releases a held missing-folder frame with index rows" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidates = [_]file_index.Candidate{.{ .path = "src/core/workspace/file_index.zig", .kind = .file }};
    const workspace_root = try indexedTestWorkspace(alloc, &tmp, &candidates);
    defer alloc.free(workspace_root);
    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = workspace_root };
    defer app.deinit();
    try indexTestCandidates(&app, &candidates);

    try app.input_runtime.textReplacementState().replace(alloc, "@core/workspace/file");
    rt.prepareFilePicker(&app, (&app).agent());
    // The lookup ends before the frame asks, so the frame harvests the missing
    // folder itself and must paint the index rows, not hold or show loading.
    app.workspace.directory_completion.waitForPublished();
    // The thread is joined, so the job's own cleanup must not join it again.
    try std.testing.expect(app.workspace.directory_completion.task.?.thread == null);
    try std.testing.expect(!rt.holdFrameForFileListing(&app, (&app).agent(), 1_000));
    const view = rt.filePickerView(&app);
    try std.testing.expectEqual(file_completion_state.Status.ready, view.status);
    try std.testing.expectEqualStrings("src/core/workspace/file_index.zig", view.items[0].path);
}

test "filesystem file picker refreshes the index for a missing folder as for an index query" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidates = [_]file_index.Candidate{.{ .path = "src/core/workspace/file_index.zig", .kind = .file }};
    const workspace_root = try indexedTestWorkspace(alloc, &tmp, &candidates);
    defer alloc.free(workspace_root);
    for ([_][]const u8{ "@file_ind", "@core/workspace/fil" }) |query| {
        var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = workspace_root };
        defer app.deinit();
        try indexTestCandidates(&app, &candidates);
        try app.input_runtime.textReplacementState().replace(alloc, query);
        try presentFilePickerForTest(&app);
        // A picker that opens refreshes its index once, so a moved folder's
        // old rows go away.
        try std.testing.expectEqual(@as(usize, 1), app.file_index_refreshes);
        try presentFilePickerForTest(&app);
        try std.testing.expectEqual(@as(usize, 1), app.file_index_refreshes);
    }
}

test "filesystem file picker drops a missing-folder index search when the query names a real folder" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const candidates = [_]file_index.Candidate{
        .{ .path = "src", .kind = .directory },
        .{ .path = "src/core", .kind = .directory },
        .{ .path = "src/core/x.txt", .kind = .file },
    };
    const workspace_root = try indexedTestWorkspace(alloc, &tmp, &candidates);
    defer alloc.free(workspace_root);
    const rt = CompletionRuntime(FilesystemFilePickerTestApp);
    var app = FilesystemFilePickerTestApp{ .alloc = alloc, .workspace_root = workspace_root };
    defer app.deinit();
    try indexTestCandidates(&app, &candidates);

    try app.input_runtime.textReplacementState().replace(alloc, "@core/x");
    try presentFilePickerForTest(&app);
    try std.testing.expectEqual(file_completion_state.Status.ready, rt.filePickerView(&app).status);
    try std.testing.expectEqualStrings("src/core/x.txt", rt.filePickerView(&app).items[0].path);

    try app.input_runtime.textReplacementState().replace(alloc, "@src/");
    try presentFilePickerForTest(&app);
    const view = rt.filePickerView(&app);
    try std.testing.expectEqual(file_completion_state.Status.ready, view.status);
    try std.testing.expectEqual(@as(usize, 2), view.items.len);
    try std.testing.expectEqualStrings("src", view.items[0].path);
    try std.testing.expectEqualStrings("src/core", view.items[1].path);
}

test "file picker keeps watching a listing after a slow folder so waiting can turn back on" {
    const rt = CompletionRuntime(FilePickerTestApp);
    var app: FilePickerTestApp = .{ .alloc = std.testing.allocator };
    defer app.deinit();

    // The previous folder outlasted the wait, so this listing's frame paints
    // at once, but the loop still checks back every millisecond.
    app.input_runtime.picker.file_listing_wait = .{ .started_ms = 1_000, .last_outlasted_hold = true };
    try std.testing.expect(!app.input_runtime.picker.file_listing_wait.active(1_001));
    try std.testing.expect(rt.fileListingHoldPending(&app, 1_001));
}

test "file picker loading Tab preserves pending request and Enter never queues acceptance" {
    const alloc = std.testing.allocator;
    const rt = CompletionRuntime(FilePickerTestApp);
    var app: FilePickerTestApp = .{ .alloc = alloc };
    defer app.deinit();
    try app.input_runtime.textReplacementState().replace(alloc, "@./pending/");
    rt.reconcileFilePicker(&app, (&app).agent());
    const state = &app.input_runtime.picker.draft.file_completion;
    state.stage(alloc, .{ .state = .ready }, .loading, null);
    state.directory_request = 71;
    state.rejectSelection(); // A retry of stale rows must also stay loading.
    for (0..4) |_| {
        try std.testing.expectEqual(edit_contract.InsertResult.inactive, try rt.autocompleteFilePickerSelection(&app, (&app).agent(), 4096));
        try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
        rt.prepareFilePicker(&app, (&app).agent());
        try std.testing.expectEqual(@as(?u64, 71), state.directory_request);
        try std.testing.expect(!state.lookup_dirty);
    }
    try std.testing.expectEqual(@as(usize, 0), app.file_completion_calls);
    try std.testing.expectEqualStrings("@./pending/", app.input_runtime.edit_state.input.items);
    state.directory_request = null;
    state.stage(alloc, .{ .state = .ready }, .ready, try file_completion_state.Rows.copy(alloc, &.{.{ .path = "./pending/a", .kind = .file, .matched_spans = &.{} }}));
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    try std.testing.expectEqualStrings("@./pending/", app.input_runtime.edit_state.input.items);
    rt.acknowledgeFilePicker(&app, (&app).agent(), rt.filePickerView(&app).receipt.?);
    try std.testing.expectEqualStrings("@./pending/", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(edit_contract.InsertResult.inactive, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
    rt.navigateFilePicker(&app, (&app).agent(), 1);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, (try rt.submitFilePickerOnEnter(&app, (&app).agent(), 4096)).?);
}

test "catalogMenuOwnsSurface treats active /mcp menu as owning composer surface" {
    const alloc = std.testing.allocator;
    const McpSurfaceTestApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct {
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
            stream: types.StreamState = .{},
        } = .{},
        mcp: struct {
            host_menu_active: bool = false,

            pub fn hostMenuActive(self: *const @This()) bool {
                return self.host_menu_active;
            }
        } = .{},

        pub fn mcpHostMenuKey(_: *@This(), _: anytype) !void {}
        fn slashRegistry(_: *const @This()) command_specs.SlashRegistry {
            return .{};
        }
        fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };

    var app: McpSurfaceTestApp = .{ .alloc = alloc };
    defer app.input_runtime.deinit(alloc);
    app.mcp.host_menu_active = true;

    const rt = CompletionRuntime(McpSurfaceTestApp);
    try std.testing.expect(rt.catalogMenuOwnsSurface(&app, app.agent()));
    try std.testing.expect(!rt.inlineCompletionSurfaceAvailable(&app, app.agent()));
    try std.testing.expect(!rt.filePickerEligible(&app, app.agent()));
}

test "closeComposerMenusForPicker closes app.mcp host menu without mcpHostMenuKey" {
    const alloc = std.testing.allocator;
    const McpOnlyFakeApp = struct {
        alloc: std.mem.Allocator,
        input_runtime: core_input_runtime.Runtime = .{},
        shell: struct {
            render_requests: RenderRequests = .{},
            const RenderRequests = struct {
                pub fn request(_: *@This(), _: anytype) void {}
            };
        } = .{},
        mcp: McpProbe = .{},

        const McpProbe = struct {
            active: bool = true,
            active_calls: usize = 0,
            close_calls: usize = 0,

            pub fn hostMenuActive(self: *@This()) bool {
                self.active_calls += 1;
                return self.active;
            }

            pub fn closeHostMenu(self: *@This()) void {
                self.close_calls += 1;
                self.active = false;
            }
        };
    };

    var app: McpOnlyFakeApp = .{ .alloc = alloc };
    defer app.input_runtime.deinit(alloc);
    // The typed `/mcp` filter is the menu's query, never the draft.
    try app.input_runtime.textReplacementState().replace(alloc, "github");

    CompletionRuntime(McpOnlyFakeApp).closeComposerMenusForPicker(&app, "worker_model_picker");
    try std.testing.expectEqual(@as(usize, 1), app.mcp.active_calls);
    try std.testing.expectEqual(@as(usize, 1), app.mcp.close_calls);
    try std.testing.expect(!app.mcp.active);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

/// Top-level instances never have a parent or sibling subagent route, so drop
/// `.sibling` and `.parent` rows on `.instance` screens (defensive companion to
/// `app_agents_runtime.mentionRows`).
fn filterMentionRowsForRole(rows: *std.ArrayList(mention_picker.AgentRow), role: agents.Role) void {
    if (role != .instance) return;
    var kept: usize = 0;
    for (rows.items) |row| {
        if (row.kind == .sibling or row.kind == .parent) continue;
        rows.items[kept] = row;
        kept += 1;
    }
    rows.shrinkRetainingCapacity(kept);
}

var mention_test_wake_event: std.Io.Event = .unset;

fn onMentionTestWake() void {
    const io_mod = @import("../shared/io.zig");
    mention_test_wake_event.set(io_mod.getIo());
}

test "mention picker Tab and Enter complete plain handle.<id4>, persist window_start at zero files, and stay dark when walkie_talkie is off" {
    const builtin = @import("builtin");
    if (comptime !experiment_build.native or !app_intercom_runtime.supported or host_target.is_wasm or builtin.single_threaded) {
        return error.SkipZigTest;
    }
    const io_mod = @import("../shared/io.zig");
    const loop_wake = @import("../agent/loop_wake.zig");
    const testing_event = @import("../shared/testing_event.zig");

    const FakeV2 = struct {
        session_id: []const u8,
        pub fn id(self: *const @This()) []const u8 {
            return self.session_id;
        }
    };
    const MentionTestApp = struct {
        alloc: std.mem.Allocator,
        workspace_root: []const u8 = "/Users/example/repo",
        intercom: app_intercom_runtime.State = .{},
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct {
            role: agents.Role = .instance,
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
            stream: types.StreamState = .{},
            permission_mode: ?types.PermissionMode = .ask,
            session_persistence: struct {
                session_picker: struct { active: bool = false } = .{},
                v2: ?*FakeV2 = null,
                js_host_session: ?struct { state: struct { id: []const u8 } } = null,
            } = .{},
        } = .{},
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},

        pub fn harvestDirectoryCompletion(_: *@This(), _: bool) void {}
        pub fn slashRegistry(_: *const @This()) command_specs.SlashRegistry {
            return .{};
        }
        fn deinit(self: *@This()) void {
            self.input_runtime.deinit(self.alloc);
            self.main_agent.pending_images.deinit(self.alloc);
        }
    };

    const alloc = std.testing.allocator;
    const io = io_mod.getIo();
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "fx", .fromMode(0o700));
    var fx_dir = try tmp.dir.openDir(io, "fx", .{ .iterate = true });
    defer fx_dir.close(io);
    const dirs = try intercom.openScopeFolder(io, fx_dir, "mention-scope");

    const rt = CompletionRuntime(MentionTestApp);
    const intercom_rt = app_intercom_runtime.Runtime(MentionTestApp);
    var self_v2: FakeV2 = .{ .session_id = "self-sess" };
    var app: MentionTestApp = .{ .alloc = alloc };
    defer app.deinit();
    defer intercom_rt.withdrawAll(&app);
    defer loop_wake.disarm();
    app.main_agent.session_persistence.v2 = &self_v2;
    app.intercom.enabled = true;
    app.intercom.dirs = dirs;
    const host = "local-host";
    @memcpy(app.intercom.host_buf[0..host.len], host);
    app.intercom.host_len = host.len;

    var offer_self = try intercom.Offer.take(io, dirs.scope, "self-sess");
    defer offer_self.withdraw(io, dirs.scope);
    try offer_self.write(io, dirs.scope, .{ .id = "self-sess", .title = "me", .folder = "/Users/example/repo", .mode = "ask", .state = .idle, .activity_ms = 500, .pid = 1, .started_ms = 1, .host = host });

    var offer_a = try intercom.Offer.take(io, dirs.scope, "sess-example-1");
    defer offer_a.withdraw(io, dirs.scope);
    try offer_a.write(io, dirs.scope, .{ .id = "sess-example-1", .title = "", .folder = "/Users/example/repo", .mode = "full-access", .state = .working, .activity_ms = 300, .pid = 2, .started_ms = 1, .host = host });

    var offer_b = try intercom.Offer.take(io, dirs.scope, "cand-251046");
    defer offer_b.withdraw(io, dirs.scope);
    try offer_b.write(io, dirs.scope, .{ .id = "cand-251046", .title = "", .folder = "/Users/example/other", .mode = "auto", .state = .idle, .activity_ms = 400, .pid = 3, .started_ms = 1, .host = host });

    var offer_foreign = try intercom.Offer.take(io, dirs.scope, "foreign-1");
    defer offer_foreign.withdraw(io, dirs.scope);
    try offer_foreign.write(io, dirs.scope, .{ .id = "foreign-1", .title = "remote", .folder = "/Users/example/repo", .mode = "ask", .state = .idle, .activity_ms = 900, .pid = 4, .started_ms = 1, .host = "other-host" });

    // Flag off: zero peer/subagent rows and zero scans even when `intercom.enabled` is true.
    const prev_flag = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, prev_flag);
    experiments.forceForTest(.walkie_talkie, false);
    try app.input_runtime.textReplacementState().replace(alloc, "hi @");
    rt.reconcileFilePicker(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 0), app.intercom.peer_scan_started_count);
    try std.testing.expectEqual(@as(usize, 0), rt.mentionFooterRows(&app, &app.main_agent).agentCount());

    // Flag on: one async scan for the `@` occurrence; typing more at same offset keeps count at 1.
    experiments.forceForTest(.walkie_talkie, true);
    mention_test_wake_event = .unset;
    loop_wake.arm(onMentionTestWake);
    rt.reconcileFilePicker(&app, &app.main_agent);
    try app.input_runtime.edit_state.insertSlice(alloc, "e");
    rt.reconcileFilePicker(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), app.intercom.peer_scan_started_count);
    try std.testing.expect(testing_event.setInTime(&mention_test_wake_event));
    loop_wake.disarm();
    rt.collectFilePickerFacts(&app, &app.main_agent);

    const footer = rt.mentionFooterRows(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 2), footer.agentCount());
    // Untitled peers use their folder basename (`repo` / `other`); same-folder ranks first.
    try std.testing.expectEqualStrings("repo", footer.agents_before[0].mention);
    try std.testing.expectEqualStrings("", footer.agents_before[0].title);
    try std.testing.expect(footer.agents_before[0].full_access_mismatch);
    try std.testing.expect(!footer.agents_before[1].full_access_mismatch);
    // Viewer in full access suppresses mismatch badge.
    app.main_agent.permission_mode = .yolo;
    try std.testing.expect(!rt.mentionFooterRows(&app, &app.main_agent).agents_before[0].full_access_mismatch);
    app.main_agent.permission_mode = .ask;

    // Tab completes highlighted peer row as plain `@repo ` (needs_quotes == false).
    const encoded = try file_picker_path.encode(alloc, "round-yak.22f7", .{});
    defer alloc.free(encoded);
    try std.testing.expectEqualStrings("@round-yak.22f7", encoded);
    try std.testing.expect(agent_mentions.isPeerHandle("round-yak.22f7"));
    try std.testing.expect(!agent_mentions.isAgentName("round-yak.22f7"));
    try std.testing.expect("round-yak.22f7".len <= agent_mentions.max_name_bytes);

    try std.testing.expectEqual(edit_contract.InsertResult.inserted, try rt.autocompleteFilePickerSelection(&app, &app.main_agent, 4096));
    try std.testing.expectEqualStrings("hi @repo ", app.input_runtime.edit_state.input.items);
    try std.testing.expect(agent_mentions.readsIn(app.input_runtime.edit_state.input.items, 3, "repo"));
    // Tab pick binds immutable Contact.id (`sess-example-1`), not plain text.
    const tab_bound = app.input_runtime.entities.peerMentionsSlice();
    try std.testing.expectEqual(@as(usize, 1), tab_bound.len);
    try std.testing.expectEqual(agent_mentions.Relation.peer, tab_bound[0].relation);
    try std.testing.expectEqual(@as(usize, 3), tab_bound[0].start);
    try std.testing.expectEqual("@repo".len, tab_bound[0].len);
    try std.testing.expectEqualStrings("sess-example-1", tab_bound[0].id);
    try std.testing.expectEqualStrings("repo", tab_bound[0].label);

    // Replacing text (or plain typed/pasted `@repo`) clears prior binding and never auto-binds.
    try app.input_runtime.textReplacementState().replace(alloc, "hi @repo");
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.peerMentionsSlice().len);
    try std.testing.expectEqual(
        edit_contract.InsertResult.inserted,
        try app.input_runtime.replacementState(&app.main_agent.pending_images).replaceSelectionOrInsertPastedSliceBounded(alloc, " @cand-handle", 4096),
    );
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.entities.peerMentionsSlice().len);

    // Slash query produces zero mention rows.
    try app.input_runtime.textReplacementState().replace(alloc, "@src/ro");
    try std.testing.expectEqual(@as(usize, 0), rt.mentionFooterRows(&app, &app.main_agent).agentCount());

    // Enter selects highlighted peer row; also verifies persisted `mention_window_start` at 0 files.
    var extra_offers: [10]intercom.Offer = undefined;
    var extra_ids: [10][12]u8 = undefined;
    var opened: usize = 0;
    defer for (0..opened) |i| extra_offers[i].withdraw(io, dirs.scope);
    for (0..10) |i| {
        const eid = try std.mem.print(&extra_ids[i], "peer-extra-{d}", .{i});
        extra_offers[i] = try intercom.Offer.take(io, dirs.scope, eid);
        opened += 1;
        try extra_offers[i].write(io, dirs.scope, .{ .id = eid, .title = "t", .folder = "/Users/example/repo", .mode = "ask", .state = .idle, .activity_ms = @intCast(10 + i), .pid = @intCast(10 + i), .started_ms = 1, .host = host });
    }
    try app.input_runtime.textReplacementState().replace(alloc, "@");
    mention_test_wake_event = .unset;
    loop_wake.arm(onMentionTestWake);
    rt.reconcileFilePicker(&app, &app.main_agent);
    try std.testing.expect(testing_event.setInTime(&mention_test_wake_event));
    loop_wake.disarm();
    rt.collectFilePickerFacts(&app, &app.main_agent);

    try std.testing.expectEqual(@as(usize, 12), rt.mentionFooterRows(&app, &app.main_agent).agentCount());
    for (0..10) |_| rt.navigateFilePicker(&app, &app.main_agent, 1);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.draft.mention_window_start);
    try std.testing.expectEqual(@as(usize, 1), rt.mentionFooterRows(&app, &app.main_agent).window_start);

    // Flag off hides rows even after snapshot was populated.
    experiments.forceForTest(.walkie_talkie, false);
    try std.testing.expectEqual(@as(usize, 0), rt.mentionFooterRows(&app, &app.main_agent).agentCount());
    experiments.forceForTest(.walkie_talkie, true);

    const enter_res = (try rt.submitFilePickerOnEnter(&app, &app.main_agent, 4096)).?;
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, enter_res);
    try std.testing.expect(std.mem.startsWith(u8, app.input_runtime.edit_state.input.items, "@"));
    try std.testing.expect(std.mem.endsWith(u8, app.input_runtime.edit_state.input.items, " "));
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.peerMentionsSlice().len);
    try std.testing.expectEqual(agent_mentions.Relation.peer, app.input_runtime.entities.peerMentionsSlice()[0].relation);
    try std.testing.expect(agent_mentions.validId(app.input_runtime.entities.peerMentionsSlice()[0].id));

    // Titled peer exposes its session title token without duplicating it in `.title`.
    try offer_a.write(io, dirs.scope, .{ .id = "sess-example-1", .title = "backend", .folder = "/Users/example/repo", .mode = "full-access", .state = .working, .activity_ms = 500, .pid = 2, .started_ms = 1, .host = host });
    try app.input_runtime.textReplacementState().replace(alloc, "ping @back");
    mention_test_wake_event = .unset;
    loop_wake.arm(onMentionTestWake);
    rt.reconcileFilePicker(&app, &app.main_agent);
    try std.testing.expect(testing_event.setInTime(&mention_test_wake_event));
    loop_wake.disarm();
    rt.collectFilePickerFacts(&app, &app.main_agent);
    const titled_footer = rt.mentionFooterRows(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 1), titled_footer.agentCount());
    try std.testing.expectEqualStrings("backend", titled_footer.agents_before[0].mention);
    try std.testing.expectEqualStrings("", titled_footer.agents_before[0].title);
    try std.testing.expectEqual(edit_contract.InsertResult.inserted, try rt.autocompleteFilePickerSelection(&app, &app.main_agent, 4096));
    try std.testing.expectEqualStrings("ping @backend ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.entities.peerMentionsSlice().len);
    try std.testing.expectEqualStrings("sess-example-1", app.input_runtime.entities.peerMentionsSlice()[0].id);
    try std.testing.expectEqualStrings("backend", app.input_runtime.entities.peerMentionsSlice()[0].label);
}

test "mentionFooterRows preserves stale_agent when empty and filterMentionRowsForRole drops sibling and parent on instances" {
    const alloc = std.testing.allocator;
    var rows: std.ArrayList(mention_picker.AgentRow) = .empty;
    defer rows.deinit(alloc);
    try rows.appendSlice(alloc, &.{
        .{ .id = "c1", .mention = "worker", .kind = .child, .state = "idle" },
        .{ .id = "s1", .mention = "other", .kind = .sibling, .state = "idle" },
        .{ .id = "p0", .mention = "parent", .kind = .parent, .state = "working" },
        .{ .id = "peer-1", .mention = "round-yak", .kind = .peer, .state = "idle" },
    });
    filterMentionRowsForRole(&rows, .subagent);
    try std.testing.expectEqual(@as(usize, 4), rows.items.len);
    filterMentionRowsForRole(&rows, .instance);
    try std.testing.expectEqual(@as(usize, 2), rows.items.len);
    try std.testing.expectEqual(mention_picker.Kind.child, rows.items[0].kind);
    try std.testing.expectEqual(mention_picker.Kind.peer, rows.items[1].kind);

    if (comptime !experiment_build.native or !app_intercom_runtime.supported or host_target.is_wasm) return;
    const FakeV2 = struct {
        pub fn id(_: *const @This()) []const u8 {
            return "self-sess";
        }
    };
    const StaleApp = struct {
        alloc: std.mem.Allocator,
        intercom: app_intercom_runtime.State = .{},
        input_runtime: core_input_runtime.Runtime = .{},
        main_agent: struct {
            role: agents.Role = .instance,
            pending_images: std.ArrayList(types.ImageAttachment) = .empty,
            stream: types.StreamState = .{},
            permission_mode: ?types.PermissionMode = .ask,
            session_persistence: struct {
                session_picker: struct { active: bool = false } = .{},
                v2: ?*FakeV2 = null,
                js_host_session: ?struct { state: struct { id: []const u8 } } = null,
            } = .{},
        } = .{},
        shell: struct { render_requests: render_request.RenderRequestState = .{} } = .{},

        pub fn harvestDirectoryCompletion(_: *@This(), _: bool) void {}
        pub fn slashRegistry(_: *const @This()) command_specs.SlashRegistry {
            return .{};
        }
        fn deinit(self: *@This()) void {
            self.input_runtime.deinit(self.alloc);
            self.main_agent.pending_images.deinit(self.alloc);
        }
    };
    const prev_flag = experiments.on(.walkie_talkie);
    defer experiments.forceForTest(.walkie_talkie, prev_flag);
    experiments.forceForTest(.walkie_talkie, true);
    var app: StaleApp = .{ .alloc = alloc };
    defer app.deinit();
    app.intercom.enabled = true;
    try app.input_runtime.textReplacementState().replace(alloc, "@");
    const gone = mention_picker.AgentKey.of(.{ .id = "gone-peer", .mention = "calm-fox", .kind = .peer, .state = "idle" }).?;
    app.input_runtime.picker.draft.mention_highlight = .{ .agent = gone };
    const footer = CompletionRuntime(StaleApp).mentionFooterRows(&app, &app.main_agent);
    try std.testing.expectEqual(@as(usize, 0), footer.agentCount());
    try std.testing.expectEqual(@as(?usize, null), footer.agent_selected);
    try std.testing.expect(footer.stale_agent);
}
