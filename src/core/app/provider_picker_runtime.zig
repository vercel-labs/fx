//! Behavior for the columnar `/provider` picker.
//!
//! The picker walks left to right: provider, then the sign-in method for the
//! gateway (`oauth`/`api-key`), then either the Vercel team (oauth with a live
//! session), the which-key column (`env`/`saved`/`new`), or the masked key
//! entry field. Each list column writes its choice into the composer, and the
//! text alone says which column shows (`Runtime.columnQuery`), the way
//! `/model` does, so every edit shows the column its text names.
//!
//! Terminal actions are not reimplemented here. Every commit is expressed as an
//! `auth_runtime.Choice` and handed to the auth runtime, which already owns
//! provider switching, OAuth, API key entry, and team selection.

const std = @import("std");
const team_readiness = @import("../team_readiness/team_readiness.zig");
const agents = @import("../agents/agents.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const credentials = @import("../auth/credentials.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const provider_picker_catalog = @import("../auth/provider_picker_catalog.zig");
const model_provider = @import("../config/model_provider.zig");
const picker_state = @import("../input/picker_state.zig");
const picker_columns = @import("../input/picker_columns.zig");
const list_window = @import("../shared/list_window.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const app_auth_runtime = @import("app_auth_runtime.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const provider_runtime = @import("provider_runtime.zig");
const app_commands = @import("app_commands.zig");
const composer_menu = @import("composer_menu.zig");

/// What `Runtime.lateComposerWrite` decides for a write.
pub const LateComposerWrite = enum { lands, entry_holds_composer, entry_opened_since };

const ProviderPickerStage = picker_state.ProviderPickerStage;
const inline_option_cap = @max(provider_picker_catalog.max_provider_options, 4);

/// What a provider-stage row is. A connection named like a built-in (`vercel`,
/// `ai-gateway`) is still a connection, so the row kind decides what Enter does.
const ProviderRow = union(enum) {
    builtin: model_provider.ProviderId,
    /// Index into `provider_selection.definitions.definitions`.
    configured: usize,
};

/// Scratch for one column: stack-local in key handlers, container-retained in
/// the render path. Team labels borrow from the auth runtime's team list, so
/// no slice may be kept past the frame or key press that filled the buffer.
/// Small stages fit inline; larger team lists spill into heap storage freed by
/// `deinit`.
pub const ColumnBuffer = struct {
    inline_labels: [inline_option_cap][]const u8 = undefined,
    inline_annotations: [inline_option_cap][]const u8 = undefined,
    heap_labels: std.ArrayList([]const u8) = .empty,
    heap_annotations: std.ArrayList([]const u8) = .empty,
    /// Parallel to `labelSlice()` in the provider stage only, and empty while the
    /// column shows a `ColumnStatus` line instead of options.
    provider_rows: [provider_picker_catalog.max_provider_options]ProviderRow = undefined,
    count: usize = 0,
    using_heap: bool = false,
    /// Backing bytes for the API key column, whose single row is composed per
    /// frame rather than picked from a list.
    field: [provider_picker_catalog.max_key_field_bytes]u8 = undefined,

    pub fn deinit(self: *ColumnBuffer, alloc: std.mem.Allocator) void {
        self.heap_labels.deinit(alloc);
        self.heap_annotations.deinit(alloc);
        self.heap_labels = .empty;
        self.heap_annotations = .empty;
        self.count = 0;
        self.using_heap = false;
    }

    pub fn labelSlice(self: *const ColumnBuffer) []const []const u8 {
        const backing: []const []const u8 = if (self.using_heap) self.heap_labels.items else &self.inline_labels;
        return backing[0..self.count];
    }

    pub fn annotationSlice(self: *const ColumnBuffer) []const []const u8 {
        const backing: []const []const u8 = if (self.using_heap) self.heap_annotations.items else &self.inline_annotations;
        return backing[0..self.count];
    }

    fn mutableLabels(self: *ColumnBuffer) [][]const u8 {
        return if (self.using_heap) self.heap_labels.items else &self.inline_labels;
    }

    fn mutableAnnotations(self: *ColumnBuffer) [][]const u8 {
        return if (self.using_heap) self.heap_annotations.items else &self.inline_annotations;
    }

    fn prepare(self: *ColumnBuffer, alloc: std.mem.Allocator, needed: usize) std.mem.Allocator.Error!void {
        if (needed <= inline_option_cap) {
            self.using_heap = false;
            return;
        }
        try self.heap_labels.resize(alloc, needed);
        try self.heap_annotations.resize(alloc, needed);
        self.using_heap = true;
    }
};

/// Hosts without a composer, an auth runtime, a provider selection, or native
/// auth have no `/provider` picker; every entry point below is inert for them.
/// The native-auth gate matters because the picker triggers on typed text: the
/// command handlers refuse politely on WASM, but the composer would otherwise
/// still open columns whose leaves (key entry, OAuth) cannot run there.
pub fn supported(comptime App: type) bool {
    return runtime_profile.allows(App, .native_auth) and
        @hasField(App, "input_runtime") and
        @hasField(App, "auth") and
        provider_runtime.supported(App);
}

/// The line a column shows in place of its options while the credentials are
/// checked or the team list loads. It is not a row: no key acts on it, and
/// `ColumnBuffer.provider_rows` holds nothing for it.
const ColumnStatus = enum {
    checking_credentials,
    loading_teams,

    fn label(self: ColumnStatus) []const u8 {
        return switch (self) {
            .checking_credentials => "checking credentials...",
            .loading_teams => auth_runtime.team_list_loading_label,
        };
    }
};

/// The `/provider` column the composer text is in. Borrows the composer text,
/// so copy what you need before you replace the text.
pub const Query = struct {
    stage: ProviderPickerStage,
    /// The `/provider ` or `/login ` the person typed.
    prefix: []const u8,
    query: []const u8,
    token_start: usize,
    /// The provider the text picked, in every column after the first.
    provider: model_provider.ProviderId = .gateway,
    /// The method the text picked, in every column after the method column.
    method: ?provider_picker_catalog.Method = null,
};

/// The built-in provider `word` names, ignoring case as Enter does, when it
/// has sign-in methods to show in the next column. A connection has none.
fn providerWithMethodsNamed(word: []const u8) ?model_provider.ProviderId {
    for (provider_picker_catalog.visible_providers) |id| {
        if (provider_picker_catalog.providerMethods(id).len == 0) continue;
        if (typedLabelMatches(word, provider_catalog.find(id).slug)) return id;
    }
    return null;
}

/// The method of `provider` that `word` names, ignoring case as Enter does.
fn methodNamed(provider: model_provider.ProviderId, word: []const u8) ?provider_picker_catalog.Method {
    for (provider_picker_catalog.providerMethods(provider)) |method| {
        if (typedLabelMatches(word, provider_picker_catalog.methodSlug(method))) return method;
    }
    return null;
}

/// Whether `query` is the method column of `provider`. A null provider names
/// no column.
fn showsMethodsOf(query: Query, provider: ?model_provider.ProviderId) bool {
    const wanted = provider orelse return false;
    return query.stage == .method and query.provider.eql(wanted);
}

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};
        /// The auth runtime that acts on what the picker hands off: a switch,
        /// a sign-in, a team list, a team pick. A test app names a fake of
        /// its own with `ProviderPickerAuth`.
        const AuthRuntime = if (@hasDecl(App, "ProviderPickerAuth")) App.ProviderPickerAuth else app_auth_runtime.Runtime(App);

        /// The `/provider` column the composer text is in, read from the text
        /// alone: a provider or method counts as picked when it names an
        /// option and a space follows it (`picker_columns.providerPlace`).
        /// A host without the picker has no column, so the footer draws none.
        pub fn columnQuery(app: *App) ?Query {
            if (comptime !supported(App)) return null;
            const editor = &app.input_runtime.edit_state;
            const command = app.input_runtime.picker.activeProviderCommand(editor) orelse return null;
            return queryOf(app, command);
        }

        /// The column `command`, the composer's `/provider` command, is in,
        /// whether its list shows or Esc hid it.
        fn queryOf(app: *App, command: picker_state.ProviderCommand) Query {
            const text = app.input_runtime.edit_state.input.items;
            var words: [picker_columns.provider_word_count]picker_columns.Word = undefined;
            const word_count = picker_columns.leadingWords(text, command.args_start, &words);
            var facts: picker_columns.ProviderWordFacts = .{};
            var provider: model_provider.ProviderId = .gateway;
            var method: ?provider_picker_catalog.Method = null;
            if (words[0].closed) {
                if (providerWithMethodsNamed(text[words[0].start..words[0].end])) |id| {
                    provider = id;
                    facts.provider_known = true;
                    if (word_count > 1 and words[1].closed) {
                        if (methodNamed(id, text[words[1].start..words[1].end])) |named| {
                            method = named;
                            facts.method_known = true;
                            facts.next_stage = columnAfterMethod(app, id, named);
                        }
                    }
                }
            }
            const place = picker_columns.providerPlace(command.args_start, words[0..word_count], facts);
            return .{
                .stage = place.stage,
                .prefix = command.prefix,
                .query = text[place.query_start..],
                .token_start = place.query_start,
                .provider = provider,
                .method = switch (place.stage) {
                    .provider, .method => null,
                    .team, .key_source, .api_key => method,
                },
            };
        }

        /// The column `method` opens that can show now, or null when Enter on
        /// it must act first: sign in, load the teams, or open the key field.
        fn columnAfterMethod(
            app: *App,
            provider: model_provider.ProviderId,
            method: provider_picker_catalog.Method,
        ) ?ProviderPickerStage {
            switch (method) {
                .plan => return null,
                .oauth => return if (app.auth.loadedTeamSelection() != null) .team else null,
                .api_key => {
                    if (app.input_runtime.picker.key_field_open) return .api_key;
                    if (provider != .gateway) return null;
                    const view = app.auth.pickerView();
                    const has_detected_key = view.available_sources.contains(.ai_gateway_api_key) or
                        view.available_sources.contains(.stored_key);
                    return if (has_detected_key) .key_source else null;
                },
            }
        }

        /// What the column shows in place of its options, or null when it
        /// lists options. `columnOptions` and every key handler read this one
        /// rule, so a key never acts on a status line.
        fn columnStatus(app: *App) ?ColumnStatus {
            if (app.auth.sourceInventoryRefreshActive()) return .checking_credentials;
            if (comptime @hasDecl(@TypeOf(app.auth), "teamListLoading")) {
                if (app.auth.teamListLoading()) return .loading_teams;
            }
            return null;
        }

        /// The switch that still prepares for the person, whose rows say
        /// pending, or null with none.
        fn runningPreparation(app: *App) ?auth_runtime.ProviderPreparationIntent {
            if (comptime !@hasDecl(@TypeOf(app.auth), "providerPreparationIntent")) return null;
            return app.auth.providerPreparationIntent();
        }

        /// Fills one column with its options and their `current` annotations,
        /// then narrows both to what the typed query matches.
        pub fn columnOptions(
            app: *App,
            query: Query,
            column: *ColumnBuffer,
        ) usize {
            // Emptied up front so early returns leave no stale slice count in
            // a caller-retained buffer.
            column.count = 0;
            column.using_heap = false;
            if (comptime !supported(App)) return 0;
            if (columnStatus(app)) |status| {
                column.inline_labels[0] = status.label();
                column.inline_annotations[0] = "";
                column.count = 1;
                return column.count;
            }
            const active_provider = provider_runtime.provider(app);
            const preparation = runningPreparation(app);
            var count: usize = 0;
            switch (query.stage) {
                .provider => {
                    var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
                    count = provider_picker_catalog.providerOptions(&slugs);
                    for (slugs[0..count], 0..) |slug, i| {
                        column.inline_labels[i] = slug;
                        const id = provider_catalog.parse(slug) orelse .gateway;
                        column.provider_rows[i] = .{ .builtin = id };
                        const is_current = id.eql(active_provider) and
                            model_provider.authorizesCredential(id, app.auth.credentialSource());
                        column.inline_annotations[i] = pendingOr(
                            preparation,
                            .{ .provider = id },
                            providerAnnotation(id, is_current, app.auth.credentialSource()),
                        );
                    }
                    if (comptime @hasField(App, "provider_selection")) {
                        for (app.provider_selection.definitions.definitions, 0..) |definition, def_index| {
                            if (count >= provider_picker_catalog.max_provider_options) break;
                            column.inline_labels[count] = definition.id;
                            column.provider_rows[count] = .{ .configured = def_index };
                            const is_current = active_provider == .configured and
                                std.mem.eql(u8, active_provider.label(), definition.id);
                            const annotation = configuredProviderAnnotation(is_current);
                            column.inline_annotations[count] = if (model_provider.parse(definition.id)) |id|
                                pendingOr(preparation, .{ .provider = id }, annotation)
                            else
                                annotation;
                            count += 1;
                        }
                    }
                },
                .method => {
                    const provider = query.provider;
                    const active_source = app.auth.credentialSource();
                    const view = app.auth.pickerView();
                    const methods = provider_picker_catalog.providerMethods(provider);
                    for (methods, 0..) |method, i| {
                        column.inline_labels[i] = provider_picker_catalog.methodSlug(method);
                        const in_use = provider.eql(active_provider) and
                            if (active_source) |source| provider_picker_catalog.methodMatchesSource(method, source) else false;
                        column.inline_annotations[i] = methodAnnotation(provider, method, in_use, view);
                    }
                    count = methods.len;
                },
                .key_source => {
                    const view = app.auth.pickerView();
                    // `current` always means "used for inference right now",
                    // so a key is only current while the gateway is active.
                    const active = if (active_provider == .gateway) app.auth.credentialSource() else null;
                    inline for (@typeInfo(provider_picker_catalog.KeySource).@"enum".field_names) |field_name| {
                        const key_source = @field(provider_picker_catalog.KeySource, field_name);
                        const credential = provider_picker_catalog.keySourceCredential(key_source);
                        const detected = if (credential) |value| view.available_sources.contains(value) else true;
                        if (detected) {
                            column.inline_labels[count] = provider_picker_catalog.keySourceSlug(key_source);
                            column.inline_annotations[count] = provider_picker_catalog.keySourceAnnotation(
                                key_source,
                                credential != null and credential == active,
                            );
                            count += 1;
                        }
                    }
                },
                .api_key => {
                    // The column outlives the entry while the save thread
                    // works; an empty ready-looking field there would invite
                    // pasting the key again, into the composer this time.
                    column.inline_labels[0] = if (app.auth.apiKeySaveInFlight())
                        "saving the key..."
                    else
                        provider_picker_catalog.writeKeyField(&column.field, app.auth.apiKeyMaskCount());
                    column.inline_annotations[0] = "";
                    column.count = 1;
                    return 1;
                },
                .team => {
                    const selection = app.auth.loadedTeamSelection() orelse return 0;
                    // `current` always means "used for inference right now".
                    // The login session remembers a team even while a
                    // subscription provider or an API key is doing the actual
                    // inference; that remembered team earns no marker then.
                    const oauth_inference_active = active_provider == .gateway and
                        app.auth.credentialSource() == .fx_login;
                    const current = if (oauth_inference_active) selection.currentTeam() else null;
                    const team_count = @min(selection.teams.items.len, provider_picker_catalog.max_team_options);
                    column.prepare(app.alloc, team_count) catch {
                        // Keep the inline prefix on OOM so `columnOptions` stays infallible without leaking.
                        debug_trace.logf("provider", "provider picker team buffer OOM count={d}", .{team_count});
                    };
                    const labels = column.mutableLabels();
                    const annotations = column.mutableAnnotations();
                    const limit = @min(team_count, labels.len);
                    for (selection.teams.items[0..limit]) |team| {
                        labels[count] = team.slug;
                        const is_current = if (current) |slug|
                            std.mem.eql(u8, slug, team.slug) or std.mem.eql(u8, slug, team.id)
                        else
                            false;
                        // A team fx cannot use as it is shows why; that
                        // mark wins over `current`.
                        const mark = team_readiness.rowMark(team.state);
                        annotations[count] = pendingOr(
                            preparation,
                            .{ .team = count },
                            if (mark.len > 0) mark else if (is_current) "current" else "",
                        );
                        count += 1;
                    }
                },
            }
            column.count = if (query.stage == .provider)
                picker_state.filterAnnotatedLabelRows(
                    ProviderRow,
                    query.query,
                    &column.inline_labels,
                    &column.inline_annotations,
                    &column.provider_rows,
                    count,
                )
            else
                picker_state.filterAnnotatedLabels(
                    query.query,
                    column.mutableLabels(),
                    column.mutableAnnotations(),
                    count,
                );
            return column.count;
        }

        pub fn selectedDetailLines(
            app: *App,
            query: Query,
            column: *const ColumnBuffer,
            selected_index: usize,
        ) []const []const u8 {
            if (comptime !supported(App)) return &.{};
            if (query.stage != .method or column.count == 0) return &.{};
            const selected_label = column.labelSlice()[selected_index % column.count];
            return app.auth.pickerView().methodDetailLines(query.provider, selected_label);
        }

        pub fn hasQuery(app: *App) bool {
            return columnQuery(app) != null;
        }

        /// Moves the selection in the active column, a list `rows` rows tall.
        pub fn navigate(app: *App, delta: i32, rows: u16) void {
            if (comptime !supported(App)) return;
            if (!hasQuery(app)) return;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored navigate reason={t}", .{status});
                return;
            }
            const query = columnQuery(app) orelse return;
            var column: ColumnBuffer = .{};
            defer column.deinit(app.alloc);
            const count = columnOptions(app, query, &column);
            const picker = &app.input_runtime.picker;
            switch (query.stage) {
                .provider => list_window.advanceSelectionWithin(&picker.draft.provider_column_index, &picker.draft.provider_column_window_start, count, delta, rows),
                .method => list_window.advanceSelectionWithin(&picker.draft.method_column_index, &picker.draft.method_column_window_start, count, delta, rows),
                .team => list_window.advanceSelectionWithin(&picker.draft.team_column_index, &picker.draft.team_column_window_start, count, delta, rows),
                .key_source => list_window.advanceSelectionWithin(&picker.draft.key_source_column_index, &picker.draft.key_source_column_window_start, count, delta, rows),
                .api_key => {},
            }
        }

        /// Tab: write the highlighted option into the composer without moving
        /// to the next column. No space follows it, so the text still names
        /// this column.
        pub fn autocomplete(app: *App) !void {
            if (comptime !supported(App)) return;
            if (!hasQuery(app)) return;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored tab reason={t}", .{status});
                return;
            }
            const query = columnQuery(app) orelse return;
            const stage = query.stage;
            if (stage == .api_key) return;
            var column: ColumnBuffer = .{};
            defer column.deinit(app.alloc);
            _ = columnOptions(app, query, &column);
            const picked = selectedIndex(app, query, &column) orelse return;
            const selected = column.labelSlice()[picked];

            const prefix = try app.alloc.dupe(u8, query.prefix);
            defer app.alloc.free(prefix);
            const provider_slug = provider_catalog.find(query.provider).slug;
            const method_slug = if (query.method) |method| provider_picker_catalog.methodSlug(method) else "";

            switch (stage) {
                .provider => {
                    try setComposerText(app, "{s}{s}", .{ prefix, selected });
                    // The rewrite clears the highlight, and the built-in row
                    // now comes first for the same text. Keep a connection
                    // highlighted, so Enter still switches to it.
                    const row = column.provider_rows[picked];
                    switch (row) {
                        .builtin => {},
                        .configured => highlightProviderRow(app, row),
                    }
                },
                .method => try setComposerText(app, "{s}{s} {s}", .{ prefix, provider_slug, selected }),
                .team, .key_source => try setComposerText(app, "{s}{s} {s} {s}", .{ prefix, provider_slug, method_slug, selected }),
                .api_key => unreachable,
            }
            app.shell.render_requests.request(.footer);
        }

        /// What Space does in the picker: type a space, consume it, or submit the row.
        const SpaceAction = enum { types, consumed, submits };

        /// Space advances only when the exact typed token opens another column
        /// with no side effects: a provider that has a method column, or the
        /// `api-key` method (its next column is local). A highlighted connection
        /// takes the space and changes nothing, so the text keeps its name.
        /// Everything that acts (switching, OAuth, saving) stays on Enter, so a
        /// reflexive space never commits and never touches the network.
        fn spaceAction(app: *App) SpaceAction {
            if (comptime !supported(App)) return .types;
            if (columnStatus(app) != null) return .types;
            if (!hasQuery(app)) return .types;
            const query = columnQuery(app) orelse return .types;
            if (app.input_runtime.edit_state.cursor != app.input_runtime.edit_state.input.items.len) return .types;
            if (std.mem.trim(u8, query.query, " \t").len == 0) return .types;

            var column: ColumnBuffer = .{};
            defer column.deinit(app.alloc);
            _ = columnOptions(app, query, &column);
            const index = typedIndex(app, query, &column) orelse return .types;
            switch (query.stage) {
                .provider => switch (column.provider_rows[index]) {
                    .configured => {
                        debug_trace.logf("provider", "provider picker ignored space reason=connection_row", .{});
                        return .consumed;
                    },
                    .builtin => if (!providerRowOpensMethods(column.provider_rows[index])) return .types,
                },
                .method => {
                    if (provider_picker_catalog.parseMethod(column.labelSlice()[index]) != .api_key) return .types;
                },
                .team, .key_source, .api_key => return .types,
            }
            return .submits;
        }

        pub fn advanceOnSpace(app: *App) !bool {
            return switch (spaceAction(app)) {
                .types => false,
                .consumed => true,
                .submits => try submit(app),
            };
        }

        /// Enter: open the next column, or hand the completed choice to the
        /// auth runtime. Right at the end of the text and a Space that
        /// advances act through here too, so active or queued work refuses
        /// all three alike.
        pub fn submit(app: *App) !bool {
            if (comptime !supported(App)) return false;
            if (!hasQuery(app)) return false;
            if (try AuthRuntime.reject_provider_picker_if_busy(app, agents.screenAgentOf(app))) return true;
            if (columnStatus(app)) |status| {
                debug_trace.logf("provider", "provider picker ignored enter reason={t}", .{status});
                return true;
            }
            const query = columnQuery(app) orelse return false;
            var column: ColumnBuffer = .{};
            defer column.deinit(app.alloc);
            _ = columnOptions(app, query, &column);
            // No matching option: let Enter fall through so the router reports
            // the unknown text instead of silently eating the key.
            const picked = selectedIndex(app, query, &column) orelse return false;
            if (try openNextColumn(app, query, &column, picked)) return true;
            const selected = column.labelSlice()[picked];

            switch (query.stage) {
                .provider => switch (column.provider_rows[picked]) {
                    .builtin => |provider| {
                        try commit(app, .{ .provider = provider });
                        return true;
                    },
                    .configured => |definition_index| return try submitConfiguredProvider(app, definition_index),
                },
                .method => {
                    const method = provider_picker_catalog.parseMethod(selected) orelse return false;
                    try app.auth.refreshSourceInventory(app.alloc);
                    const provider = query.provider;
                    if (method == .plan) {
                        const view = app.auth.pickerView();
                        if (view.available_sources.contains(.google_subscription)) {
                            if (try commitGooglePlanSource(app, agents.screenAgentOf(app)) == .done) return true;
                        }
                        app.input_runtime.inputResetState().clearCurrent(app.alloc);
                        try AuthRuntime.beginGoogleSignInForProviderPicker(app, agents.screenAgentOf(app));
                        app.shell.render_requests.request(.footer);
                        return true;
                    }
                    // A team list from an earlier visit would show as the team
                    // column while the new one loads (`columnAfterMethod`).
                    app.auth.releaseLoadedTeamSelection(app.alloc);
                    // A first sign-in picks the team as part of the OAuth flow,
                    // so the team column only earns a place once a session
                    // exists to list teams for. Listing talks to the network,
                    // so it may finish in `collectProviderPickerTeams`.
                    const teams = (try AuthRuntime.beginTeamsForProviderPicker(app)) orelse {
                        app.input_runtime.picker.team_list_provider = provider;
                        app.shell.render_requests.request(.footer);
                        return true;
                    };
                    try continueOauthChoice(app, query.prefix, provider, teams);
                    return true;
                },
                .key_source => {
                    const key_source = provider_picker_catalog.parseKeySource(selected) orelse return false;
                    const credential = provider_picker_catalog.keySourceCredential(key_source) orelse return false;
                    try commitSource(app, agents.screenAgentOf(app), credential, query.provider);
                    return true;
                },
                // Enter is consumed by the key field itself, which the auth
                // runtime routes before the composer ever sees the byte.
                .api_key => return false,
                .team => {
                    const index = teamIndex(app, selected) orelse return false;
                    try commitTeam(app, agents.screenAgentOf(app), index, query.provider);
                    return true;
                },
            }
        }

        /// Enter on a row whose next column the picker opens by itself: a
        /// provider with methods, `api-key`, or `new`. Nothing is applied
        /// yet. Returns false for a row the auth runtime must act on.
        fn openNextColumn(app: *App, query: Query, column: *const ColumnBuffer, picked: usize) !bool {
            switch (query.stage) {
                .provider => {
                    const provider = switch (column.provider_rows[picked]) {
                        .builtin => |id| id,
                        .configured => return false,
                    };
                    // The provider is only a heading until the method, and
                    // then the team, are chosen too.
                    if (provider_picker_catalog.providerMethods(provider).len == 0) return false;
                    try setComposerText(app, "{s}{s} ", .{ query.prefix, provider_catalog.find(provider).slug });
                    app.shell.render_requests.request(.footer);
                    return true;
                },
                .method => {
                    if (provider_picker_catalog.parseMethod(column.labelSlice()[picked]) != .api_key) return false;
                    // The inventory is what says whether this method already
                    // has a credential to switch to; it goes stale the moment
                    // a key lands in the environment or the keychain.
                    try app.auth.refreshSourceInventory(app.alloc);
                    if (query.provider == .google) {
                        try openKeyStageForProvider(app, query.prefix, .google, .api_key, .google);
                        return true;
                    }
                    // With detected keys the next column asks which to use
                    // (or `new` to paste one); with none there is nothing
                    // to ask, so the paste field opens directly.
                    const view = app.auth.pickerView();
                    if (view.available_sources.contains(.ai_gateway_api_key) or
                        view.available_sources.contains(.stored_key))
                    {
                        try openKeyStage(app, query.prefix, .key_source);
                        return true;
                    }
                    try openKeyStage(app, query.prefix, .api_key);
                    return true;
                },
                .key_source => {
                    const key_source = provider_picker_catalog.parseKeySource(column.labelSlice()[picked]) orelse return false;
                    if (provider_picker_catalog.keySourceCredential(key_source) != null) return false;
                    try openKeyStage(app, query.prefix, .api_key);
                    return true;
                },
                .team, .api_key => return false,
            }
        }

        /// Opens `/provider google api-key` directly on the masked key field,
        /// for a worker. The line borrows the composer, so the person's draft
        /// waits aside until the prompt closes, saved or not
        /// (`closeKeyColumn`).
        pub fn openGoogleApiKeyPrompt(app: *App) !void {
            if (comptime !supported(App)) return;
            // First: opening the field closes the menus that set a draft
            // aside (`auth.picker_opening`), and so would give this one back.
            app.auth.openGoogleApiKeyPickerInline(app.alloc);
            // Before anything that can fail, so an error as the prompt opens
            // closes the key field (`closeKeyColumn`).
            app.input_runtime.picker.key_field_open = true;
            try app_commands.Handlers(App).openModelPickerOverDraft(app, .google_api_key, writeGoogleApiKeyLine, .{});
        }

        /// Writes the key prompt's `/provider google api-key` line over the
        /// composer. A line that fails to write closes the key column, which
        /// gives the draft back (`closeKeyColumn`).
        fn writeGoogleApiKeyLine(app: *App) !void {
            errdefer _ = closeKeyColumn(app);
            const provider_slug = provider_catalog.find(.google).slug;
            const method_slug = provider_picker_catalog.methodSlug(.api_key);
            try setComposerText(app, "{s}{s} {s} ", .{ picker_state.provider_prefix, provider_slug, method_slug });
            app.shell.render_requests.request(.footer);
        }

        /// Whether the composer holds the key column's line as the column
        /// wrote it, `/provider <provider> api-key `, its list shown or hidden
        /// by Esc. An edit to the line makes the text the person's.
        fn keyLineHoldsComposer(app: *App) bool {
            if (!app.input_runtime.picker.key_field_open) return false;
            const command = picker_state.rawProviderCommand(&app.input_runtime.edit_state) orelse return false;
            const query = queryOf(app, command);
            return query.stage == .api_key and query.query.len == 0;
        }

        /// Closes the key column: its masked field, its line in the composer,
        /// and the draft a worker's Gemini key prompt set aside, which comes
        /// back in the line's place. Every way the column ends comes here, so
        /// the line goes when the field goes: an ended entry, a saved or
        /// failed key, or an edit to the line while the key saves
        /// (`settleKeyColumn`), another surface that takes the composer or
        /// sets it aside, such as the agent list, a model picker, or a query
        /// menu (`app_commands.closeComposerMenus`), the sign-in picker's
        /// close (`input_completion_runtime.closeAuthPicker`), Ctrl+X over a
        /// prompt that covers the field, Esc on the `/provider` list, every
        /// agent switch, and an error as a prompt opens. The line never
        /// rides in a draft set aside, so nothing has to find it there later.
        /// A save in flight goes on, and its end finds the column closed and
        /// touches no composer, which may be another agent's by then. Text
        /// that replaced the line stays. True when the column was open or a
        /// draft came back.
        pub fn closeKeyColumn(app: *App) bool {
            if (comptime !supported(App)) return false;
            const line_held = keyLineHoldsComposer(app);
            const picker = &app.input_runtime.picker;
            const was_open = picker.key_field_open;
            if (was_open) {
                app.auth.cancelInlineApiKeyEntry(app.alloc);
                picker.key_field_open = false;
                app.shell.render_requests.request(.footer);
            }
            if (app.input_runtime.modelPickerHoldingDraft() == .google_api_key) {
                const borrowed_bytes = app.input_runtime.edit_state.input.items.len;
                if (!line_held and borrowed_bytes > 0) {
                    debug_trace.logf("input", "key column closed; discarding borrowed composer bytes={d} picker=google_api_key to restore the draft", .{borrowed_bytes});
                }
                return app_commands.Handlers(App).giveBackModelPickerDraftOf(app, .google_api_key) or was_open;
            }
            if (line_held) app.input_runtime.inputResetState().clearCurrent(app.alloc);
            return was_open;
        }

        /// Closes the key column once its field takes no more keys, as while
        /// its key saves, for a surface that takes the composer
        /// (`app_commands.closeComposerMenus`). A field that still takes keys
        /// is the sign-in picker's, and closes with it
        /// (`input_completion_runtime.closeAuthPicker`), which also drops a
        /// prompt that waited for the sign-in. True when the column closed.
        pub fn closeKeyColumnPastEntry(app: *App) bool {
            if (comptime !supported(App)) return false;
            if (keyFieldTakesKeys(app)) return false;
            return closeKeyColumn(app);
        }

        /// Whether the key column's masked field still takes keys, so its
        /// line holds the composer and nothing else may write there until
        /// the field closes.
        pub fn keyFieldTakesKeys(app: *App) bool {
            if (comptime !supported(App)) return false;
            return app.auth.apiKeyInlineActive();
        }

        /// Whether a secret entry holds the composer now: the inline key
        /// field, whose line holds it until its key saves, or, while the
        /// sign-in picker shows, its staged key field or its sign-in code
        /// entry. A picker that a running turn hides waits unseen, and the
        /// composer takes the person's own keys and pastes then
        /// (`composer_menu.SignInPicker.place`).
        pub fn keyEntryHoldsComposer(app: *App) bool {
            if (comptime supported(App)) {
                if (app.input_runtime.picker.key_field_open) return true;
            }
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "apiKeyEntryActive")) return false;
            const code_entry_open = if (comptime @hasDecl(@TypeOf(app.auth), "signInCodeEntryActive"))
                app.auth.signInCodeEntryActive()
            else
                false;
            if (!app.auth.apiKeyEntryActive() and !code_entry_open) return false;
            return composer_menu.Menus(App).signInPlace(app, agents.screenAgentOf(app)) != .hidden;
        }

        /// How many key fields, and sign-in code entries, have opened so
        /// far. The act that starts a write, such as a paste, Ctrl+V, or a
        /// paste event, keeps the count so its result can learn that one
        /// opened since.
        pub fn keyEntriesOpened(app: *App) u32 {
            if (comptime !@hasField(App, "auth") or !@hasDecl(@TypeOf(app.auth), "secretEntriesOpened")) return 0;
            return app.auth.secretEntriesOpened();
        }

        pub fn keyFieldOpenedSince(app: *App, opened_at_start: u32) bool {
            return keyEntriesOpened(app) != opened_at_start;
        }

        /// The one rule for a write that reaches the composer after the act
        /// that asked for it: a paste's end, a terminal's reply, or a
        /// clipboard read (`RULES.md` R1.8, R4.8). It lands only when no key
        /// entry holds the composer now and no key field opened since the
        /// act began. A paste or Ctrl+V the person makes while a turn hides
        /// a staged key field so lands in the composer they see, as typed
        /// keys do, and a result whose act began before a key field opened
        /// never lands: the clipboard may hold the key the person copied for
        /// it (`tests/tla/clipboard_read/ClipboardRead.tla` KeyFieldUntouched,
        /// NoWriteAfterKeyFieldOpened).
        pub fn lateComposerWrite(app: *App, key_field_opened_since: bool) LateComposerWrite {
            if (keyEntryHoldsComposer(app)) return .entry_holds_composer;
            if (key_field_opened_since) return .entry_opened_since;
            return .lands;
        }

        /// Closes the key column once nothing holds it open: the field took
        /// its last key (Enter, Esc, Ctrl+C, or Ctrl+D) and no save runs, or
        /// its line left the composer. While a key saves, the line stays to
        /// say so. Runs after every key, so text read with Ctrl+C lands in the
        /// draft that comes back, and on every tick, so a save's end retires it.
        pub fn settleKeyColumn(app: *App) void {
            if (comptime !supported(App)) return;
            if (!app.input_runtime.picker.key_field_open) return;
            const in_use = app.auth.apiKeyInlineActive() or app.auth.apiKeySaveInFlight();
            if (in_use and keyLineHoldsComposer(app)) return;
            _ = closeKeyColumn(app);
        }

        /// Opens one of the api-key stages under the `api-key` argument: the
        /// which-key list, or the masked entry field (whose bytes the auth
        /// runtime owns; the composer only carries the breadcrumb).
        fn openKeyStage(app: *App, prefix: []const u8, stage: ProviderPickerStage) !void {
            try openKeyStageForProvider(app, prefix, .gateway, stage, .gateway);
        }

        fn openKeyStageForProvider(
            app: *App,
            prefix: []const u8,
            provider: model_provider.ProviderId,
            stage: ProviderPickerStage,
            target: auth_runtime.ApiKeyTarget,
        ) !void {
            const provider_slug = provider_catalog.find(provider).slug;
            const method_slug = provider_picker_catalog.methodSlug(.api_key);
            const stable_prefix = try app.alloc.dupe(u8, prefix);
            defer app.alloc.free(stable_prefix);

            if (stage == .api_key) {
                // First: opening the field closes the surfaces that hold the
                // composer, with any key column open before (`auth.picker_opening`),
                // which would take this column's line too.
                switch (target) {
                    .gateway => app.auth.openApiKeyPickerInline(app.alloc),
                    .google => app.auth.openGoogleApiKeyPickerInline(app.alloc),
                }
            }
            errdefer if (stage == .api_key) app.auth.cancelInlineApiKeyEntry(app.alloc);
            try setComposerText(app, "{s}{s} {s} ", .{ stable_prefix, provider_slug, method_slug });
            app.input_runtime.picker.key_field_open = stage == .api_key;
            app.shell.render_requests.request(.footer);
        }

        /// Left arrow at the start of a column: reopen the column to its left.
        pub fn stepBack(app: *App) !bool {
            if (comptime !supported(App)) return false;
            if (!hasQuery(app)) return false;
            const query = columnQuery(app) orelse return false;
            if (query.stage == .provider) return false;

            const prefix = try app.alloc.dupe(u8, query.prefix);
            defer app.alloc.free(prefix);
            const provider_slug = provider_catalog.find(query.provider).slug;

            switch (query.stage) {
                .provider => return false,
                // Arrow keys never reach here while the key field is active;
                // its entry routing consumes them. Esc is the way out.
                .api_key => return false,
                .method => {
                    // Back to the full provider column, not to the committed
                    // token as a filter: the point of stepping back is seeing
                    // the alternatives again, with the old choice preselected.
                    try setComposerText(app, "{s}", .{prefix});
                    syncProviderSelection(app, provider_slug);
                },
                .team, .key_source => {
                    try setComposerText(app, "{s}{s} ", .{ prefix, provider_slug });
                    if (query.method) |method| syncMethodSelection(app, query.provider, method);
                },
            }
            app.shell.render_requests.request(.footer);
            return true;
        }

        /// Lets go of the picker's state outside the draft: the team list it
        /// loaded and the key column.
        pub fn abandon(app: *App) void {
            if (comptime !supported(App)) return;
            app.auth.releaseLoadedTeamSelection(app.alloc);
            _ = closeKeyColumn(app);
        }

        /// A configured connection commits like a built-in provider. The auth
        /// runtime owns the settings load, the credential, the model, and the
        /// persistence, so a configured switch refuses busy work and resumes a
        /// held prompt exactly as a built-in one does.
        fn submitConfiguredProvider(app: *App, definition_index: usize) !bool {
            if (comptime !@hasField(App, "provider_selection")) return false;
            const definitions = app.provider_selection.definitions;
            if (definition_index >= definitions.definitions.len) return false;
            const definition = definitions.definitions[definition_index];
            const raw_id = model_provider.parse(definition.id) orelse return false;
            const bound = raw_id.bind(definitions) catch return false;
            try commit(app, .{ .provider = bound });
            return true;
        }

        fn commit(app: *App, choice: auth_runtime.Choice) !void {
            // Clear first: the choice may open the device-code or API key
            // screen, and a leftover `/provider ...` line under it reads as if the
            // picker were still waiting for input.
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            try AuthRuntime.applyPickerChoice(app, agents.screenAgentOf(app), choice);
            app.shell.render_requests.request(.footer);
        }

        /// An ambient OIDC token satisfies the oauth method without a browser
        /// round trip. It is the only source worth switching to here: a stored
        /// fx login session that reached this point was already judged dead by
        /// the team load, so offering it back would switch to a corpse.
        /// Resumes the Vercel account choice once its team list loads, if the
        /// picker still shows the method column of the provider it loaded for.
        pub fn collectProviderPickerTeams(app: *App) !void {
            if (comptime !supported(App)) return;
            if (comptime !@hasDecl(@TypeOf(app.auth), "takeTeamList")) return;
            const loaded = app.auth.takeTeamList(.provider_picker) orelse return;
            const loaded_for = app.input_runtime.picker.team_list_provider;
            app.input_runtime.picker.team_list_provider = null;
            const active = columnQuery(app);
            const query = if (active) |value| if (showsMethodsOf(value, loaded_for)) value else null else null;
            if (query == null) {
                debug_trace.logf("provider", "team list dropped reason=picker_moved", .{});
                var dropped = loaded;
                if (dropped) |*selection| selection.deinit(app.alloc) else |_| {}
                // An open picker still shows the loading line until a redraw;
                // the list is gone now, so draw its rows without another key.
                if (active != null) app.shell.render_requests.request(.footer);
                return;
            }
            const teams = try AuthRuntime.finishTeamsForProviderPicker(app, loaded);
            try continueOauthChoice(app, query.?.prefix, query.?.provider, teams);
        }

        /// Finishes choosing a Vercel account once the team column is known.
        fn continueOauthChoice(
            app: *App,
            query_prefix: []const u8,
            provider: model_provider.ProviderId,
            teams: AuthRuntime.TeamColumn,
        ) !void {
            // Rewriting the composer replaces the text these borrow.
            const prefix = try app.alloc.dupe(u8, query_prefix);
            defer app.alloc.free(prefix);

            switch (teams) {
                .ready => {},
                .needs_sign_in, .blocked => {
                    // An ambient OIDC token satisfies oauth without a browser
                    // round trip; switch to it instead of forcing a sign-in it
                    // does not need.
                    if (ambientOauthSource(app)) |source| {
                        try commitSource(app, agents.screenAgentOf(app), source, provider);
                        return;
                    }
                    if (teams == .blocked) return;
                    app.input_runtime.inputResetState().clearCurrent(app.alloc);
                    try AuthRuntime.beginSignInForProviderPicker(app, agents.screenAgentOf(app));
                    app.shell.render_requests.request(.footer);
                    return;
                },
                // Teams refine the account rather than gate it, so this is the
                // last column the choice has: the login is still the
                // credential the user asked for, teams or not.
                .unavailable => {
                    try commitSource(app, agents.screenAgentOf(app), .fx_login, provider);
                    return;
                },
            }
            try openTeamColumn(app, prefix, provider);
        }

        /// Writes the oauth choice and shows the loaded team list as the
        /// last column, on the saved team.
        fn openTeamColumn(app: *App, prefix: []const u8, provider: model_provider.ProviderId) !void {
            const provider_slug = provider_catalog.find(provider).slug;
            const method_slug = provider_picker_catalog.methodSlug(.oauth);
            try setComposerText(app, "{s}{s} {s} ", .{ prefix, provider_slug, method_slug });
            selectCurrentTeam(app);
            app.shell.render_requests.request(.footer);
        }

        fn ambientOauthSource(app: *App) ?credentials.Source {
            const view = app.auth.pickerView();
            if (!view.available_sources.contains(.vercel_oidc_token)) return null;
            if (app.auth.credentialSource() == .vercel_oidc_token) return null;
            return .vercel_oidc_token;
        }

        /// What the Google plan method does after the saved plan was tried:
        /// `sign_in` when there is none to use, so the picker signs in.
        const GooglePlanChoice = enum { done, sign_in };

        fn commitGooglePlanSource(app: *App, agent: *AppAgent) !GooglePlanChoice {
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            const choice = AuthRuntime.applySourceChoice(app, agent, .google_subscription) catch |err| switch (err) {
                error.GoogleSignInRequired => return .sign_in,
                else => return err,
            };
            switch (choice) {
                .switched => {},
                // The refusal said why. A sign-in would change the credential
                // just as the choice would, so none opens (R4.8).
                .busy => {
                    app.shell.render_requests.request(.footer);
                    return .done;
                },
                .unavailable => return .sign_in,
            }
            if (!provider_runtime.providerOf(app, agent).eql(.google)) {
                try AuthRuntime.applyPickerChoice(app, agent, .{ .provider = .google });
            }
            app.shell.render_requests.request(.footer);
            return .done;
        }

        /// Switching to a detected credential is a complete leaf: apply the
        /// source, then the provider it authenticates.
        fn commitSource(app: *App, agent: *AppAgent, source: credentials.Source, provider: model_provider.ProviderId) !void {
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
            // The provider only follows a credential that actually applied;
            // switching after a failed selection would strand the provider
            // without the credential the user just asked it to use.
            if (try AuthRuntime.applySourceChoice(app, agent, source) == .switched) {
                if (!provider_runtime.providerOf(app, agent).eql(provider)) {
                    try AuthRuntime.applyPickerChoice(app, agent, .{ .provider = provider });
                }
            }
            app.shell.render_requests.request(.footer);
        }

        /// The team is the last column, so this is where the whole path
        /// (provider, method, team) finally takes effect.
        fn commitTeam(app: *App, agent: *AppAgent, index: usize, provider: model_provider.ProviderId) !void {
            // A refusal keeps the list open, so the person can pick another
            // team; every other pick leaves the list.
            if (AuthRuntime.teamPickPlan(app, index) != .show_refusal) {
                app.input_runtime.inputResetState().clearCurrent(app.alloc);
            }
            if (try AuthRuntime.chooseTeam(app, agent, index) == .switched) {
                if (!provider_runtime.providerOf(app, agent).eql(provider)) {
                    try AuthRuntime.applyPickerChoice(app, agent, .{ .provider = provider });
                }
            }
            app.shell.render_requests.request(.footer);
        }

        /// Puts the provider highlight on `row` in the column that the
        /// composer's new text lists. A row the new text no longer lists keeps
        /// the reset highlight.
        fn highlightProviderRow(app: *App, row: ProviderRow) void {
            const query = columnQuery(app) orelse return;
            if (query.stage != .provider) return;
            var column: ColumnBuffer = .{};
            defer column.deinit(app.alloc);
            const count = columnOptions(app, query, &column);
            for (column.provider_rows[0..count], 0..) |candidate, index| {
                if (!std.meta.eql(candidate, row)) continue;
                pinProviderHighlight(app, index, count);
                return;
            }
        }

        fn pinProviderHighlight(app: *App, index: usize, count: usize) void {
            const picker = &app.input_runtime.picker;
            picker.draft.provider_column_index = index;
            picker.draft.provider_column_window_start = list_window.updateEdgeStart(
                0,
                count,
                index,
                list_window.default_max_picker_rows,
            );
        }

        /// The row Enter acts on: the row the typed text names, else the
        /// highlighted row.
        fn selectedIndex(
            app: *App,
            query: Query,
            column: *const ColumnBuffer,
        ) ?usize {
            if (column.count == 0) return null;
            return typedIndex(app, query, column) orelse currentIndex(app, query.stage) % column.count;
        }

        /// The row the typed text names, which Space and Enter both act on: the
        /// highlighted row when its label is the typed text, else the first
        /// exact match.
        fn typedIndex(
            app: *App,
            query: Query,
            column: *const ColumnBuffer,
        ) ?usize {
            if (column.count == 0) return null;
            const highlighted = currentIndex(app, query.stage) % column.count;
            if (typedLabelMatches(query.query, column.labelSlice()[highlighted])) return highlighted;
            return exactIndex(query.query, column);
        }

        fn currentIndex(app: *App, stage: ProviderPickerStage) usize {
            const picker = &app.input_runtime.picker;
            return switch (stage) {
                .provider => picker.draft.provider_column_index,
                .method => picker.draft.method_column_index,
                .team => picker.draft.team_column_index,
                .key_source => picker.draft.key_source_column_index,
                .api_key => 0,
            };
        }

        fn teamIndex(app: *App, slug: []const u8) ?usize {
            const selection = app.auth.loadedTeamSelection() orelse return null;
            for (selection.teams.items, 0..) |team, index| {
                if (std.mem.eql(u8, team.slug, slug)) return index;
            }
            return null;
        }

        fn selectCurrentTeam(app: *App) void {
            const picker = &app.input_runtime.picker;
            picker.draft.team_column_index = 0;
            picker.draft.team_column_window_start = 0;

            const selection = app.auth.loadedTeamSelection() orelse return;
            // Only the rows the column shows can be the default, so the
            // cursor never wraps past the column (`columnOptions`).
            const shown = selection.teams.items[0..@min(selection.teams.items.len, provider_picker_catalog.max_team_options)];
            const saved = if (savedTeamIndex(selection)) |found| (if (found < shown.len) found else null) else null;
            // The saved team when fx can use it, else the first team it can
            // use (`tests/tla/team_readiness/TeamPick.tla` NeverDefaultKnownRefused).
            const index = team_readiness.defaultIndex(shown, saved);
            if (index >= shown.len) return;
            picker.draft.team_column_index = index;
            picker.draft.team_column_window_start = list_window.updateEdgeStart(
                0,
                shown.len,
                index,
                list_window.default_max_picker_rows,
            );
        }

        fn savedTeamIndex(selection: anytype) ?usize {
            const current = selection.currentTeam() orelse return null;
            for (selection.teams.items, 0..) |team, index| {
                if (std.mem.eql(u8, current, team.slug) or std.mem.eql(u8, current, team.id)) return index;
            }
            return null;
        }

        fn syncMethodSelection(app: *App, provider: model_provider.ProviderId, method: provider_picker_catalog.Method) void {
            for (provider_picker_catalog.providerMethods(provider), 0..) |candidate, index| {
                if (candidate != method) continue;
                app.input_runtime.picker.draft.method_column_index = index;
                return;
            }
        }

        fn syncProviderSelection(app: *App, slug: []const u8) void {
            var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
            const count = provider_picker_catalog.providerOptions(&slugs);
            for (slugs[0..count], 0..) |candidate, index| {
                if (!std.mem.eql(u8, candidate, slug)) continue;
                pinProviderHighlight(app, index, count);
                return;
            }
        }

        fn setComposerText(app: *App, comptime fmt: []const u8, args: anytype) !void {
            const text = try app.alloc.print(fmt, args);
            defer app.alloc.free(text);
            try app.input_runtime.textReplacementState().replace(app.alloc, text);
        }
    };
}

/// Row `choice`'s annotation: pending while `preparation` switches to it
/// (`auth_runtime.preparationTargets`), else `annotation`.
fn pendingOr(
    preparation: ?auth_runtime.ProviderPreparationIntent,
    choice: auth_runtime.Choice,
    annotation: []const u8,
) []const u8 {
    const intent = preparation orelse return annotation;
    return if (auth_runtime.preparationTargets(intent, choice)) auth_runtime.pending_choice_label else annotation;
}

fn providerAnnotation(
    id: model_provider.ProviderId,
    is_current: bool,
    active_source: ?credentials.Source,
) []const u8 {
    if (!is_current) return "";
    if (id == .google) {
        return if (active_source == .google_subscription)
            "Google AI Ultra plan · current"
        else
            "Gemini API key · current";
    }
    return "current";
}

fn configuredProviderAnnotation(is_current: bool) []const u8 {
    return if (is_current) "settings · current" else "settings";
}

fn methodAnnotation(
    provider: model_provider.ProviderId,
    method: provider_picker_catalog.Method,
    in_use: bool,
    view: auth_runtime.PickerView,
) []const u8 {
    if (provider == .google) {
        return switch (method) {
            .plan => if (in_use) view.googlePlanCurrentLabel() else view.googlePlanLabel(),
            .api_key => if (in_use) "Gemini API key · current" else "Gemini API key",
            .oauth => "",
        };
    }
    return if (in_use) "current" else "";
}

/// Whether a label is the typed text, ignoring case and the surrounding spaces.
fn typedLabelMatches(raw_query: []const u8, label: []const u8) bool {
    const query = std.mem.trim(u8, raw_query, " \t");
    return query.len > 0 and std.ascii.eqlIgnoreCase(label, query);
}

/// The first row whose label is the typed text. A built-in row comes first, so
/// typed `vercel` picks it, and a Down onto a connection of that name picks the
/// connection (see `typedIndex`).
fn exactIndex(raw_query: []const u8, column: *const ColumnBuffer) ?usize {
    for (column.labelSlice(), 0..) |candidate, index| {
        if (typedLabelMatches(raw_query, candidate)) return index;
    }
    return null;
}

/// Whether Space may open the row's method column: only a built-in provider
/// with methods has one. A connection never does.
fn providerRowOpensMethods(row: ProviderRow) bool {
    return switch (row) {
        .builtin => |id| provider_picker_catalog.providerMethods(id).len > 0,
        .configured => false,
    };
}

test "exact label matching ignores case and surrounding spaces" {
    var column: ColumnBuffer = .{};
    column.inline_labels[0] = "vercel";
    column.inline_labels[1] = "codex";
    column.count = 2;

    try std.testing.expectEqual(@as(?usize, 1), exactIndex(" CODEX ", &column));
    try std.testing.expect(exactIndex("cod", &column) == null);
    try std.testing.expect(exactIndex("", &column) == null);
}

test "model provider identity stays aligned with the catalog slugs" {
    var slugs: [provider_picker_catalog.max_provider_options][]const u8 = undefined;
    const count = provider_picker_catalog.providerOptions(&slugs);
    for (slugs[0..count]) |slug| {
        const id: model_provider.ProviderId = provider_catalog.parse(slug).?;
        try std.testing.expectEqualStrings(slug, provider_catalog.find(id).slug);
    }
}

const core_input_runtime = @import("../input/runtime.zig");
const login_flow = @import("../auth/login_flow.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const ColumnTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    auth: TestAuth = .{},
    main_agent: TestAgent = .{},
    shell: struct {
        render_requests: struct {
            pub fn request(_: *@This(), _: enum { footer }) void {}
        } = .{},
    } = .{},

    pub const ProviderPickerAuth = FakeAuthRuntime;

    const TestAgent = struct { id: u8 = 0 };

    pub fn agent(self: *ColumnTestApp) *TestAgent {
        return &self.main_agent;
    }

    const TestAuth = struct {
        source: ?credentials.Source = null,
        mask_count: usize = 0,
        save_in_flight: bool = false,
        inventory_refresh_active: bool = false,
        team_list_loading: bool = false,
        available: auth_runtime.SourceSet = .empty,
        google_plan_label: []const u8 = "",
        google_plan_current_label: []const u8 = "",
        key_entry_active: bool = true,
        teams: ?login_flow.TeamSelection = null,
        /// What the auth runtime answers to Enter on oauth (`FakeAuthRuntime`).
        team_outcome: TeamOutcome = .ready,
        /// A team list that finished loading, for `takeTeamList`.
        arrived_teams: ?anyerror!login_flow.TeamSelection = null,
        /// How often Enter on oauth got each `TeamOutcome`.
        team_outcomes_seen: [@typeInfo(TeamOutcome).@"enum".field_names.len]usize = @splat(0),
        /// What the auth runtime answers when the person picks the Google plan (`FakeAuthRuntime`).
        plan_answer: PlanAnswer = .switched,
        /// How often the Google plan got each `PlanAnswer`, and how often a Google sign-in began.
        plan_answers_seen: [@typeInfo(PlanAnswer).@"enum".field_names.len]usize = @splat(0),
        google_sign_ins: usize = 0,
        vercel_sign_ins: usize = 0,
        oidc_switches: usize = 0,
        fx_login_switches: usize = 0,
        /// Team lists the picker took that could not load, so
        /// `finishTeamsForProviderPicker` answered `unavailable`.
        team_list_failures: usize = 0,
        /// How often the source inventory was refreshed: Enter on a method.
        inventory_refreshes: usize = 0,
        /// The choices handed to the auth runtime: switches, sign-ins, picks.
        handoffs: usize = 0,
        last_team_index: ?usize = null,
        /// A provider or team switch that still prepares.
        preparation: ?auth_runtime.ProviderPreparationIntent = null,

        fn sourceInventoryRefreshActive(self: *const TestAuth) bool {
            return self.inventory_refresh_active;
        }

        pub fn providerPreparationIntent(self: *const TestAuth) ?auth_runtime.ProviderPreparationIntent {
            return self.preparation;
        }

        pub fn teamListLoading(self: *const TestAuth) bool {
            return self.team_list_loading;
        }

        fn credentialSource(self: *const TestAuth) ?credentials.Source {
            return self.source;
        }

        fn pickerView(self: *const TestAuth) auth_runtime.PickerView {
            return .{
                .active = false,
                .available_sources = self.available,
                .selected_choice = null,
                .active_source = self.source,
                .include_skip = false,
                .google_plan_label = self.google_plan_label,
                .google_plan_current_label = self.google_plan_current_label,
            };
        }

        fn apiKeyMaskCount(self: *const TestAuth) usize {
            return self.mask_count;
        }

        fn apiKeyInlineActive(self: *const TestAuth) bool {
            return self.key_entry_active;
        }

        fn apiKeySaveInFlight(self: *const TestAuth) bool {
            return self.save_in_flight;
        }

        fn loadedTeamSelection(self: *TestAuth) ?*login_flow.TeamSelection {
            if (self.teams == null) return null;
            return &self.teams.?;
        }

        fn releaseLoadedTeamSelection(self: *TestAuth, alloc: std.mem.Allocator) void {
            if (self.teams) |*selection| selection.deinit(alloc);
            self.teams = null;
        }

        pub fn takeTeamList(self: *TestAuth, _: anytype) ?anyerror!login_flow.TeamSelection {
            const arrived = self.arrived_teams orelse return null;
            self.arrived_teams = null;
            return arrived;
        }

        fn refreshSourceInventory(self: *TestAuth, _: std.mem.Allocator) !void {
            self.inventory_refreshes += 1;
        }

        fn openApiKeyPickerInline(self: *TestAuth, _: std.mem.Allocator) void {
            self.key_entry_active = true;
        }

        fn openGoogleApiKeyPickerInline(self: *TestAuth, _: std.mem.Allocator) void {
            self.key_entry_active = true;
        }

        fn cancelInlineApiKeyEntry(self: *TestAuth, _: std.mem.Allocator) void {
            self.key_entry_active = false;
        }
    };

    fn init(alloc: std.mem.Allocator) ColumnTestApp {
        return .{ .alloc = alloc, .provider_selection = .{ .alloc = alloc } };
    }

    fn deinit(self: *ColumnTestApp) void {
        self.auth.releaseLoadedTeamSelection(self.alloc);
        if (self.auth.arrived_teams) |arrived| {
            var selection = arrived catch login_flow.TeamSelection{};
            selection.deinit(self.alloc);
        }
        self.input_runtime.deinit(self.alloc);
        self.provider_selection.deinit();
    }
};

/// How the team list answers Enter on oauth, as `continueOauthChoice`
/// handles each answer. `loading` answers later, through `takeTeamList`.
const TeamOutcome = enum { ready, loading, needs_sign_in, blocked, unavailable };

/// How the auth runtime answers the Google plan (`applySourceChoice`): it
/// switched, it refused while work runs (`busy`), the plan can't be used
/// now, or there is no saved plan (`error.GoogleSignInRequired`).
const PlanAnswer = enum { switched, busy, unavailable, sign_in_required };

/// One team the fake Vercel login lists. Caller owns the result.
fn fakeTeamsForTest(alloc: std.mem.Allocator) !login_flow.TeamSelection {
    var selection: login_flow.TeamSelection = .{};
    errdefer selection.deinit(alloc);
    try selection.teams.ensureTotalCapacity(alloc, 1);
    const id = try alloc.dupe(u8, "team_1");
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, "acme");
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, "Acme");
    selection.teams.appendAssumeCapacity(.{ .id = id, .slug = slug, .name = name });
    return selection;
}

/// Stands in for `app_auth_runtime.Runtime` behind `Runtime.submit`: it
/// records what the picker hands off and gives the answer the real one gives,
/// with no sign-in, network, or credential store.
const FakeAuthRuntime = struct {
    pub const TeamColumn = enum { ready, needs_sign_in, unavailable, blocked };
    pub const TeamPickOutcome = enum { switched, not_switched, refusal_shown };
    const Agent = ColumnTestApp.TestAgent;

    pub fn applyPickerChoice(app: *ColumnTestApp, _: *Agent, _: auth_runtime.Choice) !void {
        app.auth.handoffs += 1;
    }

    /// No work runs in these tests, so nothing refuses a key.
    pub fn reject_provider_picker_if_busy(_: *ColumnTestApp, _: *Agent) !bool {
        return false;
    }

    /// The same three answers as the real `applySourceChoice`.
    pub const SourceChoice = enum { switched, busy, unavailable };

    /// A switch makes `source` the credential in use, as the real one does.
    pub fn applySourceChoice(app: *ColumnTestApp, _: *Agent, source: credentials.Source) error{ GoogleSignInRequired, OutOfMemory }!SourceChoice {
        app.auth.handoffs += 1;
        const choice: SourceChoice = if (source != .google_subscription) .switched else choice: {
            app.auth.plan_answers_seen[@backingInt(app.auth.plan_answer)] += 1;
            break :choice switch (app.auth.plan_answer) {
                .switched => .switched,
                .busy => .busy,
                .unavailable => .unavailable,
                .sign_in_required => return error.GoogleSignInRequired,
            };
        };
        if (choice != .switched) return choice;
        app.auth.source = source;
        switch (source) {
            .vercel_oidc_token => app.auth.oidc_switches += 1,
            .fx_login => app.auth.fx_login_switches += 1,
            else => {},
        }
        return choice;
    }

    pub fn beginGoogleSignInForProviderPicker(app: *ColumnTestApp, _: *Agent) !void {
        app.auth.handoffs += 1;
        app.auth.google_sign_ins += 1;
    }

    pub fn beginSignInForProviderPicker(app: *ColumnTestApp, _: *Agent) !void {
        app.auth.handoffs += 1;
        app.auth.vercel_sign_ins += 1;
    }

    pub fn beginTeamsForProviderPicker(app: *ColumnTestApp) !?TeamColumn {
        app.auth.team_outcomes_seen[@backingInt(app.auth.team_outcome)] += 1;
        return switch (app.auth.team_outcome) {
            .ready => try finishTeamsForProviderPicker(app, fakeTeamsForTest(app.alloc)),
            .loading => {
                app.auth.team_list_loading = true;
                return null;
            },
            .needs_sign_in => .needs_sign_in,
            .blocked => .blocked,
            .unavailable => .unavailable,
        };
    }

    /// Adopts a list that loaded, as the real one does, or answers
    /// `needs_sign_in` for no session and `unavailable` for a list that
    /// could not load.
    pub fn finishTeamsForProviderPicker(app: *ColumnTestApp, loaded: anyerror!login_flow.TeamSelection) !TeamColumn {
        var selection = loaded catch |err| {
            if (err == error.NoSession) return .needs_sign_in;
            app.auth.team_list_failures += 1;
            return .unavailable;
        };
        app.auth.releaseLoadedTeamSelection(app.alloc);
        app.auth.teams = selection.take();
        return .ready;
    }

    pub fn teamPickPlan(_: *ColumnTestApp, _: usize) ?team_readiness.PickPlan {
        return null;
    }

    pub fn chooseTeam(app: *ColumnTestApp, _: *Agent, index: usize) !TeamPickOutcome {
        app.auth.handoffs += 1;
        app.auth.last_team_index = index;
        return .switched;
    }
};

fn fillColumn(app: *ColumnTestApp, stage: ProviderPickerStage, query: []const u8, column: *ColumnBuffer) void {
    _ = Runtime(ColumnTestApp).columnOptions(app, .{
        .stage = stage,
        .prefix = "/provider ",
        .query = query,
        .token_start = 0,
    }, column);
}

fn methodColumnFor(app: *ColumnTestApp, provider: model_provider.ProviderId) ColumnBuffer {
    var column: ColumnBuffer = .{};
    _ = Runtime(ColumnTestApp).columnOptions(app, .{
        .stage = .method,
        .prefix = "/provider ",
        .query = "",
        .token_start = 0,
        .provider = provider,
    }, &column);
    return column;
}

/// Returns a copy of the column, so it serves only inline stages whose labels
/// do not point into the buffer's own `field` and do not allocate on the heap.
/// Use `fillColumn` with a caller-owned `ColumnBuffer` (and `defer deinit`) for
/// the key stage or team lists larger than `inline_option_cap`.
fn columnFor(app: *ColumnTestApp, stage: ProviderPickerStage, query: []const u8) ColumnBuffer {
    std.debug.assert(stage != .api_key);
    var column: ColumnBuffer = .{};
    fillColumn(app, stage, query, &column);
    std.debug.assert(!column.using_heap);
    return column;
}

test "provider column lists every provider and marks the active one" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.source = .ai_gateway_api_key;

    const column = columnFor(&app, .provider, "");
    try std.testing.expect(column.count >= 4);
    try std.testing.expectEqualStrings("vercel", column.labelSlice()[0]);
    try std.testing.expectEqualStrings("current", column.annotationSlice()[0]);
    for (column.annotationSlice()[1..]) |annotation| {
        try std.testing.expectEqualStrings("", annotation);
    }
}

fn appendColumnTestTeam(selection: *login_flow.TeamSelection, alloc: std.mem.Allocator, slug_value: []const u8) !void {
    const id = try alloc.dupe(u8, slug_value);
    errdefer alloc.free(id);
    const slug = try alloc.dupe(u8, slug_value);
    errdefer alloc.free(slug);
    const name = try alloc.dupe(u8, slug_value);
    errdefer alloc.free(name);
    try selection.teams.append(alloc, .{ .id = id, .slug = slug, .name = name });
}

fn providerAnnotationForTest(column: *const ColumnBuffer, id: model_provider.ProviderId) ![]const u8 {
    for (column.provider_rows[0..column.count], column.annotationSlice()) |row, annotation| {
        if (row == .builtin and row.builtin.eql(id)) return annotation;
    }
    return error.TestProviderRowMissing;
}

test "the provider or team a switch prepares for says pending, and the one in use stays current" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.source = .ai_gateway_api_key;

    // The person picked codex, and its switch still prepares.
    app.auth.preparation = .{ .provider = .{ .target = .codex, .allow_login = true, .origin = .manual } };
    const providers = columnFor(&app, .provider, "");
    try std.testing.expectEqualStrings(auth_runtime.pending_choice_label, try providerAnnotationForTest(&providers, .codex));
    try std.testing.expectEqualStrings("current", try providerAnnotationForTest(&providers, .gateway));
    try std.testing.expectEqualStrings("", try providerAnnotationForTest(&providers, .grok));

    // A team pick that turns AI Gateway on marks the team and AI Gateway.
    app.auth.source = .chatgpt_subscription;
    app.auth.teams = .{};
    try appendColumnTestTeam(&app.auth.teams.?, alloc, "vercel");
    try appendColumnTestTeam(&app.auth.teams.?, alloc, "acme");
    app.auth.preparation = .{ .team = .{ .index = 1, .activate_gateway = true } };
    try std.testing.expectEqualStrings(auth_runtime.pending_choice_label, try providerAnnotationForTest(&columnFor(&app, .provider, ""), .gateway));
    const teams = columnFor(&app, .team, "");
    try std.testing.expectEqual(@as(usize, 2), teams.count);
    try std.testing.expectEqualStrings("vercel", teams.labelSlice()[0]);
    try std.testing.expectEqualStrings("", teams.annotationSlice()[0]);
    try std.testing.expectEqualStrings("acme", teams.labelSlice()[1]);
    try std.testing.expectEqualStrings(auth_runtime.pending_choice_label, teams.annotationSlice()[1]);
    // The mark goes with its row when a query hides the rows before it.
    const filtered = columnFor(&app, .team, "acm");
    try std.testing.expectEqual(@as(usize, 1), filtered.count);
    try std.testing.expectEqualStrings(auth_runtime.pending_choice_label, filtered.annotationSlice()[0]);

    // Once the switch ends, nothing waits.
    app.auth.preparation = null;
    try std.testing.expectEqualStrings("", columnFor(&app, .team, "").annotationSlice()[1]);
    try std.testing.expectEqualStrings("", try providerAnnotationForTest(&columnFor(&app, .provider, ""), .gateway));
}

test "provider column requires matching authentication for a current annotation" {
    var app = ColumnTestApp.init(std.testing.allocator);
    defer app.deinit();
    for ([_]?credentials.Source{ null, .chatgpt_subscription }) |source| {
        app.auth.source = source;
        const column = columnFor(&app, .provider, "");
        for (column.annotationSlice()) |annotation| {
            try std.testing.expect(std.mem.find(u8, annotation, "current") == null);
        }
    }
    app.auth.source = .host_managed;
    try std.testing.expectEqualStrings("current", columnFor(&app, .provider, "").annotationSlice()[0]);
}

test "google provider and method columns show approved labels and active state" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const inactive = columnFor(&app, .provider, "goo");
    try std.testing.expectEqual(@as(usize, 1), inactive.count);
    try std.testing.expectEqualStrings("google", inactive.labelSlice()[0]);
    try std.testing.expectEqualStrings("", inactive.annotationSlice()[0]);

    const methods_inactive = methodColumnFor(&app, .google);
    try std.testing.expectEqual(@as(usize, 2), methods_inactive.count);
    try std.testing.expectEqualStrings("plan", methods_inactive.labelSlice()[0]);
    try std.testing.expectEqualStrings("Sign in with Google (AI Ultra)", methods_inactive.annotationSlice()[0]);
    try std.testing.expectEqualStrings("api-key", methods_inactive.labelSlice()[1]);
    try std.testing.expectEqualStrings("Gemini API key", methods_inactive.annotationSlice()[1]);

    app.auth.available = auth_runtime.SourceSet.initOne(.google_subscription);
    app.auth.google_plan_label = "Google AI Ultra plan · dev@example.com";
    app.auth.google_plan_current_label = "Google AI Ultra plan · dev@example.com · current";
    try app.provider_selection.replaceSelection(.google, "gemini-4-hydrogen");
    app.auth.source = .google_subscription;
    const plan_active = columnFor(&app, .provider, "goo");
    try std.testing.expectEqualStrings("Google AI Ultra plan · current", plan_active.annotationSlice()[0]);

    const methods_plan_active = methodColumnFor(&app, .google);
    try std.testing.expectEqualStrings("Google AI Ultra plan · dev@example.com · current", methods_plan_active.annotationSlice()[0]);
    try std.testing.expectEqualStrings("Gemini API key", methods_plan_active.annotationSlice()[1]);

    app.auth.source = .gemini_api_key;
    const active = columnFor(&app, .provider, "goo");
    try std.testing.expectEqualStrings("Gemini API key · current", active.annotationSlice()[0]);

    const methods_active = methodColumnFor(&app, .google);
    try std.testing.expectEqualStrings("Google AI Ultra plan · dev@example.com", methods_active.annotationSlice()[0]);
    try std.testing.expectEqualStrings("Gemini API key · current", methods_active.annotationSlice()[1]);

    const method_query = Query{
        .stage = .method,
        .prefix = "/provider ",
        .query = "",
        .token_start = "/provider google ".len,
        .provider = .google,
    };
    const plan_details = Runtime(ColumnTestApp).selectedDetailLines(&app, method_query, &methods_active, 0);
    try std.testing.expectEqual(@as(usize, 4), plan_details.len);
    try std.testing.expectEqualStrings("Sign out on this device: /logout google", plan_details[0]);
    try std.testing.expectEqualStrings("Disconnect Google Account: /logout google --disconnect", plan_details[1]);
    try std.testing.expectEqualStrings("Manage access: https://myaccount.google.com/connections", plan_details[2]);
    try std.testing.expectEqualStrings("Help: https://ai.dev/connect", plan_details[3]);
    try std.testing.expectEqual(@as(usize, 0), Runtime(ColumnTestApp).selectedDetailLines(&app, method_query, &methods_active, 1).len);
}

test "provider column narrows to what was typed" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const column = columnFor(&app, .provider, "gro");
    try std.testing.expectEqual(@as(usize, 1), column.count);
    try std.testing.expectEqualStrings("grok", column.labelSlice()[0]);
}

test "provider picker loading preserves query and selection instead of exposing cached options" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.inventory_refresh_active = true;
    try app.input_runtime.textReplacementState().replace(alloc, "/provider co");
    app.input_runtime.picker.draft.provider_column_index = 2;

    const pending = columnFor(&app, .provider, "co");
    try std.testing.expectEqual(@as(usize, 1), pending.count);
    try std.testing.expectEqualStrings("checking credentials...", pending.labelSlice()[0]);
    try Runtime(ColumnTestApp).autocomplete(&app);
    Runtime(ColumnTestApp).navigate(&app, 1, list_window.default_max_picker_rows);
    try std.testing.expectEqualStrings("/provider co", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 2), app.input_runtime.picker.draft.provider_column_index);

    app.auth.inventory_refresh_active = false;
    const ready = columnFor(&app, .provider, "co");
    try std.testing.expectEqual(@as(usize, 1), ready.count);
    try std.testing.expectEqualStrings("codex", ready.labelSlice()[0]);
    try Runtime(ColumnTestApp).autocomplete(&app);
    try std.testing.expectEqualStrings("/provider codex", app.input_runtime.edit_state.input.items);
}

test "method column marks the credential the active provider is using" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.source = .ai_gateway_api_key;

    const column = columnFor(&app, .method, "");
    try std.testing.expectEqual(@as(usize, 2), column.count);
    try std.testing.expectEqualStrings("oauth", column.labelSlice()[0]);
    try std.testing.expectEqualStrings("", column.annotationSlice()[0]);
    try std.testing.expectEqualStrings("api-key", column.labelSlice()[1]);
    try std.testing.expectEqualStrings("current", column.annotationSlice()[1]);
}

test "a subscription provider has no method column to open" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    try std.testing.expectEqual(@as(usize, 0), methodColumnFor(&app, .codex).count);
}

test "key column is a masked field, not a list of options" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    var empty: ColumnBuffer = .{};
    fillColumn(&app, .api_key, "", &empty);
    try std.testing.expectEqual(@as(usize, 1), empty.count);
    try std.testing.expect(std.mem.endsWith(u8, empty.labelSlice()[0], provider_picker_catalog.key_field_placeholder));

    app.auth.mask_count = 4;
    var typed: ColumnBuffer = .{};
    fillColumn(&app, .api_key, "", &typed);
    try std.testing.expectEqual(@as(usize, 1), typed.count);
    try std.testing.expect(std.mem.find(u8, typed.labelSlice()[0], provider_picker_catalog.key_field_placeholder) == null);

    // While the save thread works the row says so instead of rendering an
    // empty ready-looking field.
    app.auth.save_in_flight = true;
    var saving: ColumnBuffer = .{};
    fillColumn(&app, .api_key, "", &saving);
    try std.testing.expectEqual(@as(usize, 1), saving.count);
    try std.testing.expectEqualStrings("saving the key...", saving.labelSlice()[0]);
}

test "key source column offers only detected keys plus new" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    // Nothing detected: only `new` remains.
    const bare = columnFor(&app, .key_source, "");
    try std.testing.expectEqual(@as(usize, 1), bare.count);
    try std.testing.expectEqualStrings("new", bare.labelSlice()[0]);

    app.auth.available = auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .stored_key });
    app.auth.source = .ai_gateway_api_key;
    const full = columnFor(&app, .key_source, "");
    try std.testing.expectEqual(@as(usize, 3), full.count);
    try std.testing.expectEqualStrings("env", full.labelSlice()[0]);
    try std.testing.expect(std.mem.find(u8, full.annotationSlice()[0], "current") != null);
    try std.testing.expectEqualStrings("saved", full.labelSlice()[1]);
    try std.testing.expect(std.mem.find(u8, full.annotationSlice()[1], "current") == null);
}

test "provider column lists configured connections after built-ins with source and current state" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, 2);
    defs[0] = .{
        .id = "local",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11434/v1",
        .auth = .none,
    };
    defs[1] = .{
        .id = "gw-demo",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11435/v1",
        .auth = .none,
    };
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    var column: ColumnBuffer = .{};
    fillColumn(&app, .provider, "", &column);
    try std.testing.expectEqual(@as(usize, 6), column.count);
    try std.testing.expectEqualStrings("vercel", column.labelSlice()[0]);
    try std.testing.expectEqualStrings("local", column.labelSlice()[4]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[4]);
    try std.testing.expectEqualStrings("gw-demo", column.labelSlice()[5]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[5]);

    const demo_id = try model_provider.parse("gw-demo").?.bind(app.provider_selection.definitions);
    try app.provider_selection.replaceSelection(demo_id, "openai/gpt-4.1-mini");
    fillColumn(&app, .provider, "", &column);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[4]);
    try std.testing.expectEqualStrings("settings \u{00b7} current", column.annotationSlice()[5]);

    const local_id = try model_provider.parse("local").?.bind(app.provider_selection.definitions);
    try app.provider_selection.replaceSelection(local_id, "local-model");
    fillColumn(&app, .provider, "", &column);
    try std.testing.expectEqualStrings("settings \u{00b7} current", column.annotationSlice()[4]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[5]);

    fillColumn(&app, .provider, "gw-", &column);
    try std.testing.expectEqual(@as(usize, 1), column.count);
    try std.testing.expectEqualStrings("gw-demo", column.labelSlice()[0]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[0]);
}

test "provider column fits all built-ins plus max configured connections" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, configured_provider.max_providers);
    for (defs, 0..) |*def, i| {
        def.* = .{
            .id = try owned.print("conn-{d}", .{i}),
            .protocol = .@"openai-chat-completions",
            .base_url = "http://127.0.0.1:11434/v1",
            .auth = .none,
        };
    }
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    var column: ColumnBuffer = .{};
    fillColumn(&app, .provider, "", &column);
    try std.testing.expectEqual(@as(usize, 4 + configured_provider.max_providers), column.count);
    try std.testing.expectEqualStrings("conn-31", column.labelSlice()[column.count - 1]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[column.count - 1]);
}

test "configured rows keep their kind when a connection shares a built-in's name" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, 2);
    defs[0] = .{
        .id = "ai-gateway",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11434/v1",
        .auth = .none,
    };
    defs[1] = .{
        .id = "vercel",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11435/v1",
        .auth = .none,
    };
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    var column: ColumnBuffer = .{};
    fillColumn(&app, .provider, "", &column);
    try std.testing.expectEqual(@as(usize, 6), column.count);
    try std.testing.expectEqual(ProviderRow{ .builtin = .gateway }, column.provider_rows[0]);
    try std.testing.expectEqual(ProviderRow{ .configured = 0 }, column.provider_rows[4]);
    try std.testing.expectEqualStrings("ai-gateway", column.labelSlice()[4]);
    try std.testing.expectEqual(ProviderRow{ .configured = 1 }, column.provider_rows[5]);
    try std.testing.expectEqualStrings("vercel", column.labelSlice()[5]);

    // A filter keeps each connection's row with its own label and annotation.
    fillColumn(&app, .provider, "ai-gate", &column);
    try std.testing.expectEqual(@as(usize, 1), column.count);
    try std.testing.expectEqual(ProviderRow{ .configured = 0 }, column.provider_rows[0]);
    try std.testing.expectEqualStrings("ai-gateway", column.labelSlice()[0]);
    try std.testing.expectEqualStrings("settings", column.annotationSlice()[0]);

    // Typed text that matches a built-in row and a connection picks the built-in
    // row, because it comes first; the arrow keys reach the connection's row.
    fillColumn(&app, .provider, "vercel", &column);
    try std.testing.expectEqual(@as(usize, 2), column.count);
    try std.testing.expectEqual(@as(?usize, 0), exactIndex("vercel", &column));
    try std.testing.expectEqual(ProviderRow{ .builtin = .gateway }, column.provider_rows[0]);
    try std.testing.expectEqual(ProviderRow{ .configured = 1 }, column.provider_rows[1]);
}

test "only a built-in provider with methods opens a method column on Space" {
    try std.testing.expect(providerRowOpensMethods(.{ .builtin = .gateway }));
    try std.testing.expect(providerRowOpensMethods(.{ .builtin = .google }));
    try std.testing.expect(!providerRowOpensMethods(.{ .builtin = .codex }));
    try std.testing.expect(!providerRowOpensMethods(.{ .configured = 0 }));
}

test "the highlighted row wins when it has the typed label, else the first exact match does" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, 2);
    defs[0] = .{
        .id = "vercel",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11434/v1",
        .auth = .none,
    };
    defs[1] = .{
        .id = "my-vercel",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11435/v1",
        .auth = .none,
    };
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    var column: ColumnBuffer = .{};
    fillColumn(&app, .provider, "vercel", &column);
    try std.testing.expectEqual(@as(usize, 3), column.count);
    const query = Query{
        .stage = .provider,
        .prefix = "/provider ",
        .query = "vercel",
        .token_start = 0,
    };

    // The built-in and the connection both read `vercel`: the highlight decides,
    // for Enter and for Space alike, so Space on the connection opens nothing.
    const rt = Runtime(ColumnTestApp);
    app.input_runtime.picker.draft.provider_column_index = 0;
    try std.testing.expectEqual(@as(?usize, 0), rt.selectedIndex(&app, query, &column));
    try std.testing.expectEqual(@as(?usize, 0), rt.typedIndex(&app, query, &column));
    try std.testing.expect(providerRowOpensMethods(column.provider_rows[0]));
    app.input_runtime.picker.draft.provider_column_index = 1;
    try std.testing.expectEqual(@as(?usize, 1), rt.selectedIndex(&app, query, &column));
    try std.testing.expectEqual(@as(?usize, 1), rt.typedIndex(&app, query, &column));
    try std.testing.expect(!providerRowOpensMethods(column.provider_rows[1]));

    // The highlight rests on a row that does not read `vercel`, so the first exact match wins.
    app.input_runtime.picker.draft.provider_column_index = 2;
    try std.testing.expectEqual(@as(?usize, 0), rt.selectedIndex(&app, query, &column));
    try std.testing.expectEqual(@as(?usize, 0), rt.typedIndex(&app, query, &column));

    // With no exact match, Space names no row and Enter takes the highlighted one.
    const partial = Query{
        .stage = .provider,
        .prefix = "/provider ",
        .query = "verc",
        .token_start = 0,
    };
    fillColumn(&app, .provider, "verc", &column);
    app.input_runtime.picker.draft.provider_column_index = 1;
    try std.testing.expectEqual(@as(?usize, null), rt.typedIndex(&app, partial, &column));
    try std.testing.expectEqual(@as(?usize, 1), rt.selectedIndex(&app, partial, &column));
}

test "Tab and the arrows act on no row while the column shows a loading status" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    // The team list loads, then the credentials are checked: both show one
    // status line in place of the options. With both flags set, the credential
    // check owns the line.
    const Case = struct { teams_loading: bool, inventory_refresh: bool, label: []const u8 };
    const cases = [_]Case{
        .{ .teams_loading = true, .inventory_refresh = false, .label = auth_runtime.team_list_loading_label },
        .{ .teams_loading = false, .inventory_refresh = true, .label = "checking credentials..." },
        .{ .teams_loading = true, .inventory_refresh = true, .label = "checking credentials..." },
    };
    for (cases) |case| {
        app.auth.team_list_loading = case.teams_loading;
        app.auth.inventory_refresh_active = case.inventory_refresh;
        try app.input_runtime.textReplacementState().replace(alloc, "/provider ");
        app.input_runtime.picker.draft.provider_column_index = 0;

        var column: ColumnBuffer = .{};
        fillColumn(&app, .provider, "", &column);
        try std.testing.expectEqual(@as(usize, 1), column.count);
        try std.testing.expectEqualStrings(case.label, column.labelSlice()[0]);

        try rt.autocomplete(&app);
        try std.testing.expectEqualStrings("/provider ", app.input_runtime.edit_state.input.items);
        rt.navigate(&app, 1, list_window.default_max_picker_rows);
        try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.draft.provider_column_index);
    }
}

test "Space on a highlighted connection named vercel is consumed and keeps the text and the highlight" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, 1);
    defs[0] = .{
        .id = "vercel",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11434/v1",
        .auth = .none,
    };
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel");
    const picker = &app.input_runtime.picker;
    picker.draft.provider_column_index = 1;

    try std.testing.expectEqual(rt.SpaceAction.consumed, rt.spaceAction(&app));
    try std.testing.expectEqualStrings("/provider vercel", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 1), picker.draft.provider_column_index);
}

test "Tab on a highlighted connection named vercel keeps that connection highlighted" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    const arena = try alloc.create(std.heap.ArenaAllocator);
    arena.* = .init(alloc);
    const owned = arena.allocator();
    const defs = try owned.alloc(configured_provider.Definition, 1);
    defs[0] = .{
        .id = "vercel",
        .protocol = .@"openai-chat-completions",
        .base_url = "http://127.0.0.1:11434/v1",
        .auth = .none,
    };
    app.provider_selection.definitions = .{ .definitions = defs, .arena = arena };

    // `verc` matches the built-in Vercel row (0) and the connection (1). The
    // highlight rests on the connection.
    try app.input_runtime.textReplacementState().replace(alloc, "/provider verc");
    const picker = &app.input_runtime.picker;
    picker.draft.provider_column_index = 1;

    try rt.autocomplete(&app);
    try std.testing.expectEqualStrings("/provider vercel", app.input_runtime.edit_state.input.items);

    // The composer now reads `vercel`. The highlight must stay on the
    // connection, so Enter switches to it and does not open Vercel methods.
    var column: ColumnBuffer = .{};
    fillColumn(&app, .provider, "vercel", &column);
    try std.testing.expectEqual(@as(usize, 2), column.count);
    try std.testing.expectEqual(ProviderRow{ .configured = 0 }, column.provider_rows[1]);
    try std.testing.expectEqual(@as(usize, 1), picker.draft.provider_column_index);
}

/// `ColumnTestApp` on the libfx terminal's host profile, where the picker is
/// unsupported only because the host has no native sign-in.
const WasmColumnTestApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    provider_selection: provider_runtime.Runtime,
    auth: ColumnTestApp.TestAuth = .{},
    main_agent: ColumnTestApp.TestAgent = .{},

    pub const host_profile = runtime_profile.wasm;
};

test "a host without native sign-in shows no provider column for typed text" {
    const alloc = std.testing.allocator;
    comptime std.debug.assert(supported(ColumnTestApp));
    comptime std.debug.assert(!supported(WasmColumnTestApp));
    var native_app = ColumnTestApp.init(alloc);
    defer native_app.deinit();
    var wasm_app: WasmColumnTestApp = .{ .alloc = alloc, .provider_selection = .{ .alloc = alloc } };
    defer {
        wasm_app.input_runtime.deinit(alloc);
        wasm_app.provider_selection.deinit();
    }

    for ([_][]const u8{ "/provider ", "/provider gat", "/provider vercel ", "/login " }) |text| {
        try native_app.input_runtime.textReplacementState().replace(alloc, text);
        try std.testing.expect(Runtime(ColumnTestApp).columnQuery(&native_app) != null);
        try wasm_app.input_runtime.textReplacementState().replace(alloc, text);
        try std.testing.expect(Runtime(WasmColumnTestApp).columnQuery(&wasm_app) == null);
    }
}

fn expectColumnForTest(app: *ColumnTestApp, text: []const u8, stage: ProviderPickerStage, query: []const u8) !void {
    try app.input_runtime.textReplacementState().replace(app.alloc, text);
    const got = Runtime(ColumnTestApp).columnQuery(app).?;
    try std.testing.expectEqual(stage, got.stage);
    try std.testing.expectEqualStrings(query, got.query);
    try std.testing.expectEqual(text.len - query.len, got.token_start);
}

test "erasing from the team column shows the method column filtered by the word" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.teams = .{};
    const rt = Runtime(ColumnTestApp);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel oauth ");
    const team = rt.columnQuery(&app).?;
    try std.testing.expectEqual(ProviderPickerStage.team, team.stage);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, team.provider);
    try std.testing.expectEqual(provider_picker_catalog.Method.oauth, team.method.?);

    try std.testing.expect(app.input_runtime.deletionState(null).delete(alloc, .character_left));
    try std.testing.expect(app.input_runtime.deletionState(null).delete(alloc, .character_left));
    const method = rt.columnQuery(&app).?;
    try std.testing.expectEqual(ProviderPickerStage.method, method.stage);
    try std.testing.expectEqualStrings("oaut", method.query);
    try std.testing.expectEqual("/provider vercel ".len, method.token_start);
    try std.testing.expect(method.method == null);
    var column: ColumnBuffer = .{};
    try std.testing.expectEqual(@as(usize, 1), rt.columnOptions(&app, method, &column));
    try std.testing.expectEqualStrings("oauth", column.labelSlice()[0]);

    try std.testing.expect(try app.input_runtime.killRingState(null).delete(alloc, .whitespace_word_left));
    try std.testing.expectEqualStrings("/provider vercel ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(ProviderPickerStage.method, rt.columnQuery(&app).?.stage);
    try std.testing.expectEqualStrings("", rt.columnQuery(&app).?.query);
}

/// One way the team list can arrive: as a list, as a failure to list the
/// teams, or as no session while an ambient OIDC token stands in for one.
const TeamArrival = enum { ready, unavailable, needs_sign_in_with_ambient_token };

/// Enter on `/provider vercel oauth` starts the team list. `moved_to` is the
/// text the person leaves before it arrives.
fn arriveTeamsAfterEditForTest(alloc: std.mem.Allocator, arrival: TeamArrival, moved_to: []const u8) !ColumnTestApp {
    const rt = Runtime(ColumnTestApp);
    var app = ColumnTestApp.init(alloc);
    errdefer app.deinit();
    if (arrival == .needs_sign_in_with_ambient_token) app.auth.available.insert(.vercel_oidc_token);
    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel oauth");
    app.auth.team_outcome = .loading;
    try std.testing.expect(try rt.submit(&app));
    try std.testing.expect(app.auth.team_list_loading);
    try app.input_runtime.textReplacementState().replace(alloc, moved_to);
    app.auth.team_list_loading = false;
    app.auth.arrived_teams = switch (arrival) {
        .ready => fakeTeamsForTest(alloc),
        .unavailable => error.TeamRequestFailed,
        .needs_sign_in_with_ambient_token => error.NoSession,
    };
    try rt.collectProviderPickerTeams(&app);
    return app;
}

test "a team list that arrives after the text moved to another provider changes nothing" {
    const alloc = std.testing.allocator;
    const rt = Runtime(ColumnTestApp);
    for (std.enums.values(TeamArrival)) |arrival| {
        for ([_][]const u8{ "/provider google ", "/login google " }) |moved_to| {
            var app = try arriveTeamsAfterEditForTest(alloc, arrival, moved_to);
            defer app.deinit();
            try std.testing.expectEqualStrings(moved_to, app.input_runtime.edit_state.input.items);
            // No switch, sign-in, or credential reached the auth runtime.
            try std.testing.expectEqual(@as(usize, 0), app.auth.handoffs);
            try std.testing.expect(app.auth.teams == null);
            try std.testing.expect(app.auth.arrived_teams == null);
            const shown = rt.columnQuery(&app).?;
            try std.testing.expectEqual(ProviderPickerStage.method, shown.stage);
            try std.testing.expect(shown.provider.eql(.google));
        }
    }
    // The text still on the provider the list loaded for takes it, under
    // either prefix.
    for (std.enums.values(TeamArrival)) |arrival| {
        var app = try arriveTeamsAfterEditForTest(alloc, arrival, "/login vercel ");
        defer app.deinit();
        switch (arrival) {
            .ready => {
                try std.testing.expectEqualStrings("/login vercel oauth ", app.input_runtime.edit_state.input.items);
                try std.testing.expectEqual(ProviderPickerStage.team, rt.columnQuery(&app).?.stage);
            },
            else => {},
        }
        // A list that could not load keeps the login, with no sign-in; no
        // session switches to the ambient token, also with no sign-in.
        const switches: struct { oidc: usize, fx_login: usize } = switch (arrival) {
            .ready => .{ .oidc = 0, .fx_login = 0 },
            .unavailable => .{ .oidc = 0, .fx_login = 1 },
            .needs_sign_in_with_ambient_token => .{ .oidc = 1, .fx_login = 0 },
        };
        try std.testing.expectEqual(@as(usize, 0), app.auth.vercel_sign_ins);
        try std.testing.expectEqual(switches.oidc, app.auth.oidc_switches);
        try std.testing.expectEqual(switches.fx_login, app.auth.fx_login_switches);
    }
}

test "each /provider column shows only when its text and what it lists are there" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();

    try expectColumnForTest(&app, "/provider ", .provider, "");
    try expectColumnForTest(&app, "/provider vercel", .provider, "vercel");
    try expectColumnForTest(&app, "/provider vercel ", .method, "");
    // A provider without methods has no method column.
    try expectColumnForTest(&app, "/provider codex ", .provider, "codex ");

    // oauth lists teams only once they are loaded.
    try expectColumnForTest(&app, "/provider vercel oauth ", .method, "oauth ");
    app.auth.teams = .{};
    try expectColumnForTest(&app, "/provider vercel oauth ", .team, "");
    try expectColumnForTest(&app, "/provider vercel oauth acme", .team, "acme");

    // api-key asks which key only when fx detected one, and shows the key
    // field once the person opened it.
    try expectColumnForTest(&app, "/provider vercel api-key ", .method, "api-key ");
    app.auth.available = auth_runtime.SourceSet.initOne(.ai_gateway_api_key);
    try expectColumnForTest(&app, "/provider vercel api-key ", .key_source, "");
    try expectColumnForTest(&app, "/provider google api-key ", .method, "api-key ");
    app.input_runtime.picker.key_field_open = true;
    try expectColumnForTest(&app, "/provider vercel api-key ", .api_key, "");
    try expectColumnForTest(&app, "/provider google api-key ", .api_key, "");
    app.input_runtime.picker.key_field_open = false;

    // plan acts on Enter, so it never opens another column.
    try expectColumnForTest(&app, "/provider google plan ", .method, "plan ");
}

test "a provider or method word names its row whatever its case" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.teams = .{};

    try expectColumnForTest(&app, "/provider VERCEL OAuth ", .team, "");
    try expectColumnForTest(&app, "/login Vercel ", .method, "");
    try std.testing.expectEqualStrings("/login ", Runtime(ColumnTestApp).columnQuery(&app).?.prefix);
}

test "a word that only starts like a provider or method names none" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.teams = .{};

    try expectColumnForTest(&app, "/provider vercelfoo bar", .provider, "vercelfoo bar");
    try expectColumnForTest(&app, "/provider vercel oauthx ", .method, "oauthx ");
    // A method of another provider is not one of this provider's.
    try expectColumnForTest(&app, "/provider vercel plan ", .method, "plan ");
}

test "Left from a later column writes the provider and keeps the method highlighted" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);
    app.auth.available = auth_runtime.SourceSet.initOne(.ai_gateway_api_key);

    try app.input_runtime.textReplacementState().replace(alloc, "/login vercel api-key ");
    try std.testing.expectEqual(ProviderPickerStage.key_source, rt.columnQuery(&app).?.stage);
    try std.testing.expect(try rt.stepBack(&app));
    try std.testing.expectEqualStrings("/login vercel ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(ProviderPickerStage.method, rt.columnQuery(&app).?.stage);
    try std.testing.expectEqual(@as(usize, 1), app.input_runtime.picker.draft.method_column_index);

    try std.testing.expect(try rt.stepBack(&app));
    try std.testing.expectEqualStrings("/login ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqual(@as(usize, 0), app.input_runtime.picker.draft.provider_column_index);
}

test "the key column retires when its entry ends and leaves other text alone" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel api-key ");
    app.input_runtime.picker.key_field_open = true;
    rt.settleKeyColumn(&app);
    try std.testing.expectEqual(ProviderPickerStage.api_key, rt.columnQuery(&app).?.stage);

    app.auth.key_entry_active = false;
    app.auth.save_in_flight = true;
    rt.settleKeyColumn(&app);
    try std.testing.expect(app.input_runtime.picker.key_field_open);

    app.auth.save_in_flight = false;
    rt.settleKeyColumn(&app);
    try std.testing.expect(!app.input_runtime.picker.key_field_open);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);

    // Text typed while the key saved is the person's, so it stays, even when
    // it reads as a `/provider` command: the edit closed the column.
    for ([_][]const u8{ "hello", "/provider vercel", "/provider vercel api-key x", "/login vercel api-key" }) |typed| {
        try app.input_runtime.textReplacementState().replace(alloc, typed);
        app.input_runtime.picker.key_field_open = true;
        app.auth.save_in_flight = true;
        rt.settleKeyColumn(&app);
        try std.testing.expect(!app.input_runtime.picker.key_field_open);
        app.auth.save_in_flight = false;
        rt.settleKeyColumn(&app);
        try std.testing.expectEqualStrings(typed, app.input_runtime.edit_state.input.items);
    }
}

test "closing the key column while its key saves takes the line, and the save's end touches nothing" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider google api-key ");
    app.input_runtime.picker.key_field_open = true;
    app.auth.key_entry_active = false;
    app.auth.save_in_flight = true;

    try std.testing.expect(rt.closeKeyColumn(&app));
    try std.testing.expect(!app.input_runtime.picker.key_field_open);
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.auth.save_in_flight);

    // Another composer's text, once the save ends.
    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel api-key ");
    app.auth.save_in_flight = false;
    rt.settleKeyColumn(&app);
    try std.testing.expectEqualStrings("/provider vercel api-key ", app.input_runtime.edit_state.input.items);
}

test "the key line counts as the column's while Esc hides its list, so the close still takes it" {
    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    const rt = Runtime(ColumnTestApp);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel api-key ");
    app.input_runtime.picker.key_field_open = true;
    app.auth.key_entry_active = false;
    app.auth.save_in_flight = true;
    app.input_runtime.picker.dismissInlinePicker(&app.input_runtime.edit_state, .provider);
    try std.testing.expect(rt.columnQuery(&app) == null);

    // The hidden list keeps the column open while the key saves.
    rt.settleKeyColumn(&app);
    try std.testing.expect(app.input_runtime.picker.key_field_open);

    try std.testing.expect(rt.closeKeyColumn(&app));
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
}

fn expectSameProviderColumnForTest(expected: ?Query, actual: ?Query) !void {
    try std.testing.expectEqual(expected == null, actual == null);
    const want = expected orelse return;
    const got = actual.?;
    try std.testing.expectEqual(want.stage, got.stage);
    try std.testing.expectEqualStrings(want.prefix, got.prefix);
    try std.testing.expectEqualStrings(want.query, got.query);
    try std.testing.expectEqual(want.token_start, got.token_start);
    try std.testing.expectEqual(want.method, got.method);
    if (want.stage != .provider) try std.testing.expect(want.provider.eql(got.provider));
}

/// One key the person presses in the `/provider` picker, sent to the
/// runtime function that key reaches in `app_input_runtime.zig`. Enter and
/// Right at the end of the text go through `Runtime.submit`. Enter that
/// `submit` leaves sends the line, which clears the composer.
fn applyRandomPickerKeyForTest(app: *ColumnTestApp, random: std.Random) !void {
    const rt = Runtime(ColumnTestApp);
    const editor = &app.input_runtime.edit_state;
    const Key = enum { enter, right, left, tab, space, up, down, escape };
    switch (random.enumValue(Key)) {
        .enter => {
            // Enter on oauth gets one of the answers the team list gives, and
            // Enter on the Google plan one of the answers the plan gives.
            app.auth.team_outcome = random.enumValue(TeamOutcome);
            app.auth.plan_answer = random.enumValue(PlanAnswer);
            if (rt.hasQuery(app) and try rt.submit(app)) return;
            app.input_runtime.inputResetState().clearCurrent(app.alloc);
        },
        .right => {
            app.auth.team_outcome = random.enumValue(TeamOutcome);
            app.auth.plan_answer = random.enumValue(PlanAnswer);
            if (editor.cursor == editor.input.items.len and rt.hasQuery(app) and try rt.submit(app)) return;
            _ = editor.setCursor(@min(editor.cursor + 1, editor.input.items.len));
        },
        .left => {
            if (try rt.stepBack(app)) return;
            _ = editor.setCursor(editor.cursor -| 1);
        },
        .tab => if (rt.hasQuery(app)) try rt.autocomplete(app),
        .space => {
            app.auth.team_outcome = random.enumValue(TeamOutcome);
            app.auth.plan_answer = random.enumValue(PlanAnswer);
            if (rt.hasQuery(app) and try rt.advanceOnSpace(app)) return;
            try app.input_runtime.insertionState().insertSlice(app.alloc, " ");
        },
        .up => rt.navigate(app, -1, list_window.default_max_picker_rows),
        .down => rt.navigate(app, 1, list_window.default_max_picker_rows),
        // As `input_completion_runtime.dismissVisibleInlinePicker` does.
        .escape => if (rt.hasQuery(app)) {
            app.input_runtime.picker.dismissInlinePicker(editor, .provider);
            rt.abandon(app);
        },
    }
}

/// One key in the masked key field. While the field is open,
/// `app_auth_runtime.routeAuthPickerByte` takes every key and the field
/// takes every paste, so no key or paste reaches the composer or the picker.
fn applyRandomKeyFieldKeyForTest(app: *ColumnTestApp, random: std.Random) void {
    const Key = enum { byte, backspace, enter, escape };
    switch (random.enumValue(Key)) {
        .byte => app.auth.mask_count += 1,
        .backspace => app.auth.mask_count -|= 1,
        // `submitApiKeyEntry`: with a key typed, the entry ends and the save starts.
        .enter => if (app.auth.mask_count > 0) {
            app.auth.key_entry_active = false;
            app.auth.mask_count = 0;
            app.auth.save_in_flight = true;
        },
        .escape => {
            app.auth.key_entry_active = false;
            app.auth.mask_count = 0;
        },
    }
}

/// What the walk did in one step.
const WalkStep = enum { picker_key, composer_edit, key_field_key, teams_arrived, save_finished };

/// One step a person or fx can take: a key in the key field while it is open,
/// a team list or key save that finishes, a picker key, or a composer edit.
/// Then the settle that every key and tick runs, which retires a key column
/// whose entry ended or whose line left (`settleKeyColumn`).
fn applyRandomStepForTest(app: *ColumnTestApp, random: std.Random, pieces: []const []const u8) !WalkStep {
    const rt = Runtime(ColumnTestApp);
    defer rt.settleKeyColumn(app);
    if (app.auth.key_entry_active) {
        applyRandomKeyFieldKeyForTest(app, random);
        return .key_field_key;
    }
    if (app.auth.team_list_loading and random.uintLessThan(u8, 3) == 0) {
        app.auth.team_list_loading = false;
        app.auth.arrived_teams = if (random.boolean()) fakeTeamsForTest(app.alloc) else error.TeamRequestFailed;
        try rt.collectProviderPickerTeams(app);
        return .teams_arrived;
    }
    if (app.auth.save_in_flight and random.uintLessThan(u8, 3) == 0) {
        app.auth.save_in_flight = false;
        // A saved key is a detected key from then on; a refused one is not.
        if (random.boolean()) app.auth.available.insert(.stored_key);
        return .save_finished;
    }
    if (random.boolean()) {
        try applyRandomPickerKeyForTest(app, random);
        return .picker_key;
    }
    try input_completion_runtime.applyRandomComposerEditForTest(app, random, pieces);
    return .composer_edit;
}

/// The keys fx detected for one walk: none, the environment's, a saved
/// one, or both.
fn randomDetectedKeysForTest(random: std.Random) auth_runtime.SourceSet {
    return switch (random.uintLessThan(u8, 4)) {
        0 => .empty,
        1 => auth_runtime.SourceSet.initOne(.ai_gateway_api_key),
        2 => auth_runtime.SourceSet.initOne(.stored_key),
        else => auth_runtime.SourceSet.initMany(&.{ .ai_gateway_api_key, .stored_key }),
    };
}

/// A fresh app that holds only what the column may depend on: the text,
/// the cursor, the facts the column lists (loaded teams, detected keys),
/// and what the person did to the picker itself (Esc, the key field).
fn freshAppForTest(alloc: std.mem.Allocator, edited: *const ColumnTestApp) !ColumnTestApp {
    var fresh = ColumnTestApp.init(alloc);
    errdefer fresh.deinit();
    const editor = &edited.input_runtime.edit_state;
    try fresh.input_runtime.edit_state.setText(alloc, editor.input.items);
    _ = fresh.input_runtime.edit_state.setCursor(editor.cursor);
    if (editor.hiddenListReason()) |reason| fresh.input_runtime.edit_state.hideListUntilEdit(reason);
    fresh.auth.available = edited.auth.available;
    fresh.auth.teams = if (edited.auth.teams != null) .{} else null;
    fresh.auth.key_entry_active = edited.auth.key_entry_active;
    fresh.input_runtime.picker.key_field_open = edited.input_runtime.picker.key_field_open;
    return fresh;
}

fn hasDetectedKeyForTest(app: *const ColumnTestApp) bool {
    return app.auth.available.contains(.ai_gateway_api_key) or app.auth.available.contains(.stored_key);
}

test "a /provider column follows its text whatever edits and picker keys made it" {
    const alloc = std.testing.allocator;
    const rt = Runtime(ColumnTestApp);
    const pieces = [_][]const u8{ "/provider ", "/login ", "/prov", "vercel", "verc", "VERCEL", "google", "codex", "oauth", "oaut", "api-key", "plan", "new", " ", "  ", "x" };
    // Texts a walk starts from, as typed or pasted, so it reaches the later
    // columns often. The walk count grows with the start texts, so each one
    // keeps about as many walks as before.
    const starts = [_][]const u8{ "/provider ", "/provider vercel ", "/provider vercel oauth", "/provider vercel api-key", "/provider vercel api-key ", "/login google ", "/provider google ", "/provider google plan" };
    var prng = std.Random.DefaultPrng.init(0x7072_6f76_6964_6572);
    const random = prng.random();
    const sequence_count = 2700;
    const max_steps = 32;
    const stage_count = @typeInfo(ProviderPickerStage).@"enum".field_names.len;
    // How often an edit followed a picker key into each column, so the walk
    // is known to reach every column and edit it.
    var edited_in: [stage_count]usize = @splat(0);
    var team_outcomes_seen: [@typeInfo(TeamOutcome).@"enum".field_names.len]usize = @splat(0);
    var walk_steps: [@typeInfo(WalkStep).@"enum".field_names.len]usize = @splat(0);
    // `api-key` with no detected key: the method column stays open
    // (`columnAfterMethod`), and Enter opens the key field.
    var no_key_method_column: usize = 0;
    var no_key_field: usize = 0;
    var handoffs: usize = 0;
    // On the method column the list loaded for, or another provider's.
    var teams_on_their_provider: usize = 0;
    var teams_on_another_provider: usize = 0;
    var plan_answers_seen: [@typeInfo(PlanAnswer).@"enum".field_names.len]usize = @splat(0);
    var google_sign_ins: usize = 0;
    var sign_ins_by_answer: [@typeInfo(PlanAnswer).@"enum".field_names.len]usize = @splat(0);
    var plan_picks_with_no_saved_plan: usize = 0;
    var google_sign_ins_with_no_answer: usize = 0;
    // What began in the step of each answer to Enter on oauth, and what the
    // ambient OIDC token was then: there to switch to, already the
    // credential in use, or not there at all.
    var tally: OauthTally = .{};
    // A team list that arrives and could not load answers too, through
    // `continueOauthChoice`, in a step with no answer to Enter on oauth.
    var failed_lists_taken: usize = 0;
    var fx_login_switches_on_failed_lists: usize = 0;
    var vercel_sign_ins_with_no_outcome: usize = 0;
    var oidc_switches_with_no_outcome: usize = 0;
    var fx_login_switches_with_no_outcome: usize = 0;
    for (0..sequence_count) |walk| {
        var edited = ColumnTestApp.init(alloc);
        defer edited.deinit();
        edited.auth.key_entry_active = false;
        edited.auth.available = randomDetectedKeysForTest(random);
        // Half the walks have a saved Google plan to pick; the rest sign in.
        if (random.boolean()) edited.auth.available.insert(.google_subscription);
        // The walk's index picks how each walk starts, so the walk draws no
        // more random numbers than before. What each walk starts with in
        // use, in walks of 32, beside an ambient OIDC token that Enter on
        // oauth switches to in place of a sign-in: the token itself (4), the
        // fx login (8), a stored key (5), the AI Gateway key (4), the Google
        // plan (4), or nothing (2). The other 5 have no token and nothing in
        // use. Enter on oauth is rare in a walk, so each start's answers are
        // counted below with a minimum.
        const start = walk % 32;
        const in_use: ?credentials.Source = switch (start) {
            0...3 => .vercel_oidc_token,
            4...11 => .fx_login,
            12...16 => .stored_key,
            17...20 => .ai_gateway_api_key,
            21...24 => .google_subscription,
            else => null,
        };
        if (in_use) |source| {
            if (source != .vercel_oidc_token and source != .fx_login) edited.auth.available.insert(source);
            edited.auth.source = source;
        }
        if (start < 27) edited.auth.available.insert(.vercel_oidc_token);
        // The provider whose oauth Enter started the team list that loads.
        var teams_loading_for: ?model_provider.ProviderId = null;
        // Half the walks start after Enter on oauth began a team list, so the
        // list can arrive on whatever column the start text shows, another
        // provider's methods included.
        if (random.boolean()) {
            try edited.input_runtime.edit_state.setText(alloc, "/provider vercel oauth");
            teams_loading_for = rt.columnQuery(&edited).?.provider;
            edited.auth.team_outcome = .loading;
            try std.testing.expect(try rt.submit(&edited));
            // Setup, not the walk: a list that loads begins nothing.
            if (edited.auth.vercel_sign_ins != 0 or edited.auth.oidc_switches != 0 or edited.auth.fx_login_switches != 0) {
                std.debug.print("the setup's Enter on oauth began {d} Vercel sign-ins, {d} OIDC switches, and {d} switches to the login\n", .{ edited.auth.vercel_sign_ins, edited.auth.oidc_switches, edited.auth.fx_login_switches });
            }
            try std.testing.expectEqual(@as(usize, 0), edited.auth.vercel_sign_ins);
            try std.testing.expectEqual(@as(usize, 0), edited.auth.oidc_switches);
            try std.testing.expectEqual(@as(usize, 0), edited.auth.fx_login_switches);
        }
        try edited.input_runtime.edit_state.setText(alloc, starts[random.uintLessThan(usize, starts.len)]);
        var after_picker_key = false;
        for (0..random.intRangeAtMost(usize, 1, max_steps)) |_| {
            const before = rt.columnQuery(&edited);
            const text_before = try alloc.dupe(u8, edited.input_runtime.edit_state.input.items);
            defer alloc.free(text_before);
            const handoffs_before = edited.auth.handoffs;
            const loads_before = edited.auth.team_outcomes_seen[@backingInt(TeamOutcome.loading)];
            const answers_before = edited.auth.plan_answers_seen;
            const sign_ins_before = edited.auth.google_sign_ins;
            const outcomes_before = edited.auth.team_outcomes_seen;
            const vercel_sign_ins_before = edited.auth.vercel_sign_ins;
            const oidc_switches_before = edited.auth.oidc_switches;
            const fx_login_switches_before = edited.auth.fx_login_switches;
            const list_failures_before = edited.auth.team_list_failures;
            const refreshes_before = edited.auth.inventory_refreshes;
            const plan_selected = planSelectedForTest(&edited, before);
            const saved_plan = edited.auth.available.contains(.google_subscription);
            // From the walk's own facts, not from the code it checks: a token
            // is there, and whether it is the credential already.
            const token_there = edited.auth.available.contains(.vercel_oidc_token);
            const token_in_use = edited.auth.source == .vercel_oidc_token;
            const source_before = edited.auth.source;
            const step = try applyRandomStepForTest(&edited, random, &pieces);
            walk_steps[@backingInt(step)] += 1;
            // A step picks the Google plan at most once, so the sign-ins it
            // began belong to that pick's answer.
            const google_began = edited.auth.google_sign_ins - sign_ins_before;
            var plan_answered = false;
            for (edited.auth.plan_answers_seen, answers_before, 0..) |after, answers, answer| {
                if (after == answers) continue;
                try std.testing.expectEqual(answers + 1, after);
                sign_ins_by_answer[answer] += google_began;
                plan_answered = true;
            }
            if (!plan_answered) google_sign_ins_with_no_answer += google_began;
            // Enter on the plan refreshes the inventory before it asks for the
            // saved plan (`Runtime.submit`).
            if (plan_selected and !saved_plan and edited.auth.inventory_refreshes > refreshes_before) plan_picks_with_no_saved_plan += 1;
            // A step gets at most one answer to Enter on oauth, so the Vercel
            // sign-ins it began belong to that answer.
            const vercel_began = edited.auth.vercel_sign_ins - vercel_sign_ins_before;
            const oidc_switched = edited.auth.oidc_switches - oidc_switches_before;
            const fx_login_switched = edited.auth.fx_login_switches - fx_login_switches_before;
            var oauth_answered = false;
            for (edited.auth.team_outcomes_seen, outcomes_before, 0..) |after, outcomes, outcome| {
                if (after == outcomes) continue;
                try std.testing.expectEqual(outcomes + 1, after);
                team_outcomes_seen[outcome] += 1;
                tally.record(outcome, .{
                    .token_there = token_there,
                    .token_in_use = token_in_use,
                    .source_before = source_before,
                    .vercel_began = vercel_began,
                    .oidc_switched = oidc_switched,
                    .fx_login_switched = fx_login_switched,
                });
                oauth_answered = true;
            }
            const list_failed = edited.auth.team_list_failures - list_failures_before;
            if (!oauth_answered and list_failed > 0) {
                try std.testing.expectEqual(@as(usize, 1), list_failed);
                failed_lists_taken += 1;
                fx_login_switches_on_failed_lists += fx_login_switched;
                vercel_sign_ins_with_no_outcome += vercel_began;
                oidc_switches_with_no_outcome += oidc_switched;
            } else if (!oauth_answered) {
                vercel_sign_ins_with_no_outcome += vercel_began;
                oidc_switches_with_no_outcome += oidc_switched;
                fx_login_switches_with_no_outcome += fx_login_switched;
            }
            switch (step) {
                .picker_key => {
                    after_picker_key = true;
                    if (edited.auth.team_outcomes_seen[@backingInt(TeamOutcome.loading)] > loads_before) {
                        teams_loading_for = before.?.provider;
                    }
                },
                .composer_edit => if (after_picker_key) {
                    if (before) |query| edited_in[@backingInt(query.stage)] += 1;
                },
                .teams_arrived => {
                    const loaded_for = teams_loading_for.?;
                    teams_loading_for = null;
                    const on_method_column = if (before) |query| query.stage == .method else false;
                    if (on_method_column and before.?.provider.eql(loaded_for)) {
                        teams_on_their_provider += 1;
                    } else {
                        // A list the text left is dropped: it writes no text,
                        // hands nothing off, and lists no teams.
                        if (on_method_column) teams_on_another_provider += 1;
                        try std.testing.expectEqualStrings(text_before, edited.input_runtime.edit_state.input.items);
                        try std.testing.expectEqual(handoffs_before, edited.auth.handoffs);
                        try std.testing.expect(edited.auth.teams == null);
                    }
                },
                .key_field_key, .save_finished => {},
            }
            var fresh = try freshAppForTest(alloc, &edited);
            defer fresh.deinit();
            const shown = rt.columnQuery(&edited);
            try expectSameProviderColumnForTest(rt.columnQuery(&fresh), shown);
            if (shown) |query| if (!hasDetectedKeyForTest(&edited)) {
                const words = edited.input_runtime.edit_state.input.items[query.token_start..];
                if (query.stage == .method and std.ascii.startsWithIgnoreCase(words, "api-key ")) no_key_method_column += 1;
                if (query.stage == .api_key) no_key_field += 1;
            };
        }
        for (edited.auth.plan_answers_seen, 0..) |count, answer| plan_answers_seen[answer] += count;
        google_sign_ins += edited.auth.google_sign_ins;
        handoffs += edited.auth.handoffs;
    }
    const vercel_sign_ins_by_outcome = tally.vercel_sign_ins_by_outcome;
    const oidc_switches_by_outcome = tally.oidc_switches_by_outcome;
    const fx_login_switches_by_outcome = tally.fx_login_switches_by_outcome;
    const token_answers_by_outcome = tally.token_answers_by_outcome;
    const token_in_use_answers_by_outcome = tally.token_in_use_answers_by_outcome;
    const no_token_answers_by_outcome = tally.no_token_answers_by_outcome;
    const oidc_switches_with_token_in_use = tally.oidc_switches_with_token_in_use;
    const token_beside_login_answers = tally.token_beside_login_answers;
    const token_beside_key_answers = tally.token_beside_key_answers;
    const token_beside_gateway_key_answers = tally.token_beside_gateway_key_answers;
    const token_beside_plan_answers = tally.token_beside_plan_answers;
    const token_beside_other_answers = tally.token_beside_other_answers;
    const vercel_sign_ins_with_no_token = tally.vercel_sign_ins_with_no_token;
    const oidc_switches_beside_other = tally.oidc_switches_beside_other;
    // An edit reaches the key column only while its key saves: the open
    // field takes every key.
    for (edited_in, 0..) |count, stage| {
        if (count == 0) std.debug.print("no edit reached the {t} column\n", .{@as(ProviderPickerStage, @fromBackingInt(@intCast(stage)))});
        try std.testing.expect(count > 0);
    }
    for (team_outcomes_seen, 0..) |count, outcome| {
        if (count == 0) std.debug.print("no Enter on oauth got {t}\n", .{@as(TeamOutcome, @fromBackingInt(@intCast(outcome)))});
        try std.testing.expect(count > 0);
    }
    for (walk_steps, 0..) |count, step| {
        if (count == 0) std.debug.print("the walk never took a {t} step\n", .{@as(WalkStep, @fromBackingInt(@intCast(step)))});
        try std.testing.expect(count > 0);
    }
    try std.testing.expect(no_key_method_column > 0);
    try std.testing.expect(no_key_field > 0);
    try std.testing.expect(handoffs > 0);
    try std.testing.expect(teams_on_their_provider > 0);
    try std.testing.expect(teams_on_another_provider > 0);
    for (plan_answers_seen, 0..) |count, answer| {
        if (count == 0) std.debug.print("no pick of the Google plan got {t}\n", .{@as(PlanAnswer, @fromBackingInt(@intCast(answer)))});
        try std.testing.expect(count > 0);
    }
    try std.testing.expect(google_sign_ins > 0);
    // The plan opens one sign-in for each answer that leaves no plan to use:
    // it can't be used now, or there is no saved plan. A switch needs none,
    // and a refusal while work runs opens none, since a sign-in would change
    // the credential just as the choice would.
    for (sign_ins_by_answer, plan_answers_seen, 0..) |began, seen, index| {
        const answer: PlanAnswer = @fromBackingInt(@intCast(index));
        const expected: usize = switch (answer) {
            .switched, .busy => 0,
            .unavailable, .sign_in_required => seen,
        };
        if (began != expected) std.debug.print("{d} Google sign-ins began on {d} {t} answers\n", .{ began, seen, answer });
        try std.testing.expectEqual(expected, began);
    }
    // With no saved plan, Enter on the plan opens the Google sign-in at once,
    // without asking for the plan: one sign-in for each such pick.
    if (plan_picks_with_no_saved_plan == 0 or google_sign_ins_with_no_answer != plan_picks_with_no_saved_plan) {
        std.debug.print("{d} Google sign-ins began on {d} picks of the plan with no saved plan\n", .{ google_sign_ins_with_no_answer, plan_picks_with_no_saved_plan });
    }
    try std.testing.expect(plan_picks_with_no_saved_plan > 0);
    try std.testing.expectEqual(plan_picks_with_no_saved_plan, google_sign_ins_with_no_answer);
    // Enter on oauth with no session to list teams for (`needs_sign_in`), or
    // after credential preparation failed (`blocked`), switches to an ambient
    // OIDC token that is not the credential already. Else `needs_sign_in`
    // opens a Vercel sign-in and `blocked` does nothing. A list that cannot
    // load (`unavailable`) keeps the login: one switch to it. A list that
    // loads, at once or when it arrives later in this walk, does none of
    // these; a list that arrives later and cannot load keeps the login too,
    // checked below with the lists that could not load.
    for (vercel_sign_ins_by_outcome, oidc_switches_by_outcome, fx_login_switches_by_outcome, token_answers_by_outcome, team_outcomes_seen, 0..) |began, switched, kept_login, with_token, seen, index| {
        const outcome: TeamOutcome = @fromBackingInt(@intCast(index));
        const expected_sign_ins: usize = switch (outcome) {
            .ready, .loading, .blocked, .unavailable => 0,
            .needs_sign_in => seen - with_token,
        };
        const expected_switches: usize = switch (outcome) {
            .ready, .loading, .unavailable => 0,
            .needs_sign_in, .blocked => with_token,
        };
        const expected_logins: usize = switch (outcome) {
            .ready, .loading, .needs_sign_in, .blocked => 0,
            .unavailable => seen,
        };
        if (began != expected_sign_ins or switched != expected_switches or kept_login != expected_logins) {
            std.debug.print("{d} Vercel sign-ins, {d} OIDC switches, and {d} switches to the login began on {d} {t} answers, {d} with a token to switch to\n", .{ began, switched, kept_login, seen, outcome, with_token });
        }
        try std.testing.expectEqual(expected_sign_ins, began);
        try std.testing.expectEqual(expected_switches, switched);
        try std.testing.expectEqual(expected_logins, kept_login);
    }
    const sign_in_answers = team_outcomes_seen[@backingInt(TeamOutcome.needs_sign_in)];
    const sign_in_with_token = token_answers_by_outcome[@backingInt(TeamOutcome.needs_sign_in)];
    const blocked_with_token = token_answers_by_outcome[@backingInt(TeamOutcome.blocked)];
    const sign_in_token_in_use = token_in_use_answers_by_outcome[@backingInt(TeamOutcome.needs_sign_in)];
    const blocked_token_in_use = token_in_use_answers_by_outcome[@backingInt(TeamOutcome.blocked)];
    const blocked_no_token = no_token_answers_by_outcome[@backingInt(TeamOutcome.blocked)];
    if (sign_in_with_token == 0 or sign_in_with_token == sign_in_answers or blocked_with_token == 0 or
        sign_in_token_in_use == 0 or blocked_token_in_use == 0 or blocked_no_token == 0)
    {
        std.debug.print("needs_sign_in: {d} answers, {d} with a token to switch to, {d} with the token in use; blocked: {d} with a token to switch to, {d} with the token in use, {d} with no token\n", .{ sign_in_answers, sign_in_with_token, sign_in_token_in_use, blocked_with_token, blocked_token_in_use, blocked_no_token });
    }
    try std.testing.expect(sign_in_with_token > 0);
    try std.testing.expect(sign_in_with_token < sign_in_answers);
    try std.testing.expect(blocked_with_token > 0);
    try std.testing.expect(sign_in_token_in_use > 0);
    try std.testing.expect(blocked_token_in_use > 0);
    try std.testing.expect(blocked_no_token > 0);
    // A token there while another credential is in use is still the one to
    // switch to: the person's other credential is no reason to open a Vercel
    // sign-in. Enough answers in that state for each credential a walk starts
    // with in use that a guard on any of them fails by many: the fx login and
    // a stored key at least 15 each, the AI Gateway key and the Google plan
    // at least 5 each.
    const min_beside_other = 15;
    const min_beside_rare = 5;
    const beside_other_answers = token_beside_login_answers + token_beside_key_answers + token_beside_gateway_key_answers + token_beside_plan_answers + token_beside_other_answers;
    // The rest of the answers with a token to switch to had nothing in use.
    const token_beside_nothing = sign_in_with_token + blocked_with_token - beside_other_answers;
    if (token_beside_login_answers < min_beside_other or token_beside_key_answers < min_beside_other or
        token_beside_gateway_key_answers < min_beside_rare or token_beside_plan_answers < min_beside_rare or
        token_beside_nothing == 0 or oidc_switches_beside_other != beside_other_answers)
    {
        std.debug.print("{d} OIDC switches began on {d} needs_sign_in and blocked answers with a token to switch to and another credential in use: {d} with the fx login, {d} with a stored key, {d} with the AI Gateway key, {d} with the Google plan, {d} with another; {d} such answers had nothing in use\n", .{ oidc_switches_beside_other, beside_other_answers, token_beside_login_answers, token_beside_key_answers, token_beside_gateway_key_answers, token_beside_plan_answers, token_beside_other_answers, token_beside_nothing });
    }
    try std.testing.expect(token_beside_nothing > 0);
    try std.testing.expect(token_beside_login_answers >= min_beside_other);
    try std.testing.expect(token_beside_key_answers >= min_beside_other);
    try std.testing.expect(token_beside_gateway_key_answers >= min_beside_rare);
    try std.testing.expect(token_beside_plan_answers >= min_beside_rare);
    try std.testing.expectEqual(beside_other_answers, oidc_switches_beside_other);
    // With no token at all, `needs_sign_in` opens one Vercel sign-in, on
    // enough answers that a plant on that branch fails by many.
    const sign_in_no_token = no_token_answers_by_outcome[@backingInt(TeamOutcome.needs_sign_in)];
    if (sign_in_no_token < min_beside_rare or vercel_sign_ins_with_no_token != sign_in_no_token) {
        std.debug.print("{d} Vercel sign-ins began on {d} needs_sign_in answers with no token\n", .{ vercel_sign_ins_with_no_token, sign_in_no_token });
    }
    try std.testing.expect(sign_in_no_token >= min_beside_rare);
    try std.testing.expectEqual(sign_in_no_token, vercel_sign_ins_with_no_token);
    // A token that is the credential already is no reason to switch again.
    if (oidc_switches_with_token_in_use != 0) {
        std.debug.print("{d} OIDC switches began on {d} answers whose token was in use\n", .{ oidc_switches_with_token_in_use, sign_in_token_in_use + blocked_token_in_use });
    }
    try std.testing.expectEqual(@as(usize, 0), oidc_switches_with_token_in_use);
    // A list that arrives and could not load keeps the login, as Enter's
    // `unavailable` answer does: one switch to it for each such list.
    if (failed_lists_taken == 0 or fx_login_switches_on_failed_lists != failed_lists_taken) {
        std.debug.print("{d} switches to the login began on {d} team lists that could not load\n", .{ fx_login_switches_on_failed_lists, failed_lists_taken });
    }
    try std.testing.expect(failed_lists_taken > 0);
    try std.testing.expectEqual(failed_lists_taken, fx_login_switches_on_failed_lists);
    if (vercel_sign_ins_with_no_outcome != 0 or oidc_switches_with_no_outcome != 0 or fx_login_switches_with_no_outcome != 0) {
        std.debug.print("{d} Vercel sign-ins, {d} OIDC switches, and {d} switches to the login began with no answer to Enter on oauth\n", .{ vercel_sign_ins_with_no_outcome, oidc_switches_with_no_outcome, fx_login_switches_with_no_outcome });
    }
    try std.testing.expectEqual(@as(usize, 0), vercel_sign_ins_with_no_outcome);
    try std.testing.expectEqual(@as(usize, 0), oidc_switches_with_no_outcome);
    try std.testing.expectEqual(@as(usize, 0), fx_login_switches_with_no_outcome);
}

/// What the `/provider` walk counts for each answer to Enter on oauth: what
/// began in that step, by answer, and by what the ambient OIDC token was then:
/// there to switch to, already the credential in use, or not there at all.
const OauthTally = struct {
    const outcome_count = @typeInfo(TeamOutcome).@"enum".field_names.len;

    vercel_sign_ins_by_outcome: [outcome_count]usize = @splat(0),
    oidc_switches_by_outcome: [outcome_count]usize = @splat(0),
    fx_login_switches_by_outcome: [outcome_count]usize = @splat(0),
    token_answers_by_outcome: [outcome_count]usize = @splat(0),
    token_in_use_answers_by_outcome: [outcome_count]usize = @splat(0),
    no_token_answers_by_outcome: [outcome_count]usize = @splat(0),
    oidc_switches_with_token_in_use: usize = 0,
    /// Answers that switch to a token there (`needs_sign_in`, `blocked`)
    /// while another credential is in use, by that credential, and the
    /// switches they began.
    token_beside_login_answers: usize = 0,
    token_beside_key_answers: usize = 0,
    token_beside_gateway_key_answers: usize = 0,
    token_beside_plan_answers: usize = 0,
    token_beside_other_answers: usize = 0,
    oidc_switches_beside_other: usize = 0,
    /// Vercel sign-ins on `needs_sign_in` answers with no token at all.
    vercel_sign_ins_with_no_token: usize = 0,

    /// One step's facts, from the walk's own state before the step, and what
    /// the step began.
    const Step = struct {
        token_there: bool,
        token_in_use: bool,
        source_before: ?credentials.Source,
        vercel_began: usize,
        oidc_switched: usize,
        fx_login_switched: usize,
    };

    /// Counts one answer to Enter on oauth, `outcome`, and what its step began.
    fn record(self: *OauthTally, outcome: usize, step: Step) void {
        self.vercel_sign_ins_by_outcome[outcome] += step.vercel_began;
        self.oidc_switches_by_outcome[outcome] += step.oidc_switched;
        self.fx_login_switches_by_outcome[outcome] += step.fx_login_switched;
        if (!step.token_there) {
            self.no_token_answers_by_outcome[outcome] += 1;
            if (outcome == @backingInt(TeamOutcome.needs_sign_in)) self.vercel_sign_ins_with_no_token += step.vercel_began;
            return;
        }
        if (step.token_in_use) {
            self.token_in_use_answers_by_outcome[outcome] += 1;
            self.oidc_switches_with_token_in_use += step.oidc_switched;
            return;
        }
        self.token_answers_by_outcome[outcome] += 1;
        const switches_to_token = outcome == @backingInt(TeamOutcome.needs_sign_in) or outcome == @backingInt(TeamOutcome.blocked);
        if (!switches_to_token) return;
        const other = step.source_before orelse return;
        self.recordBeside(other);
        self.oidc_switches_beside_other += step.oidc_switched;
    }

    fn recordBeside(self: *OauthTally, other: credentials.Source) void {
        switch (other) {
            .fx_login => self.token_beside_login_answers += 1,
            .stored_key => self.token_beside_key_answers += 1,
            .ai_gateway_api_key => self.token_beside_gateway_key_answers += 1,
            .google_subscription => self.token_beside_plan_answers += 1,
            else => self.token_beside_other_answers += 1,
        }
    }
};

/// Whether Enter on `query` would pick the Google plan: the method column,
/// with `plan` as the row Enter acts on (`Runtime.selectedIndex`).
fn planSelectedForTest(app: *ColumnTestApp, query: ?Query) bool {
    const rt = Runtime(ColumnTestApp);
    const shown = query orelse return false;
    if (shown.stage != .method) return false;
    var column: ColumnBuffer = .{};
    _ = rt.columnOptions(app, shown, &column);
    const picked = rt.selectedIndex(app, shown, &column) orelse return false;
    return provider_picker_catalog.parseMethod(column.labelSlice()[picked]) == .plan;
}

test "team column supports 5,000 teams without embedding 5,000-element arrays on the stack" {
    try std.testing.expect(@sizeOf(ColumnBuffer) < 8192);

    const alloc = std.testing.allocator;
    var app = ColumnTestApp.init(alloc);
    defer app.deinit();
    app.auth.teams = .{};
    var slug_buf: [32]u8 = undefined;
    for (0..provider_picker_catalog.max_team_options) |i| {
        const slug = try std.mem.print(&slug_buf, "team-{d}", .{i});
        try appendColumnTestTeam(&app.auth.teams.?, alloc, slug);
    }

    var column: ColumnBuffer = .{};
    defer column.deinit(alloc);
    fillColumn(&app, .team, "", &column);
    try std.testing.expect(column.using_heap);
    try std.testing.expectEqual(@as(usize, 5_000), column.count);
    try std.testing.expectEqualStrings("team-350", column.labelSlice()[350]);
    try std.testing.expectEqualStrings("team-4999", column.labelSlice()[4999]);

    // Filtering stays readable from the heap backing even when narrowed below inline_option_cap.
    fillColumn(&app, .team, "team-350", &column);
    try std.testing.expect(column.count >= 1);
    try std.testing.expectEqual(@as(?usize, 0), exactIndex("team-350", &column));
    try std.testing.expectEqualStrings("team-350", column.labelSlice()[0]);

    fillColumn(&app, .team, "team-4999", &column);
    try std.testing.expectEqual(@as(usize, 1), column.count);
    try std.testing.expectEqualStrings("team-4999", column.labelSlice()[0]);

    const rt = Runtime(ColumnTestApp);
    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel oauth ");
    rt.navigate(&app, 1, list_window.default_max_picker_rows);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel oauth team-350");
    try std.testing.expect(try rt.submit(&app));
    try std.testing.expectEqual(@as(?usize, 350), app.auth.last_team_index);

    try app.input_runtime.textReplacementState().replace(alloc, "/provider vercel oauth team-4999");
    try std.testing.expect(try rt.submit(&app));
    try std.testing.expectEqual(@as(?usize, 4999), app.auth.last_team_index);
}
