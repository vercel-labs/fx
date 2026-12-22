//! Runs the Token Pass check (`src/core/gateway/token_pass_check.zig`) for
//! the terminal app: it starts the check when a session starts, applies the
//! answer to the app's start model, and notes Token Pass in the transcript.

const std = @import("std");
const builtin = @import("builtin");
const credentials = @import("../auth/credentials.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const io_mod = @import("../shared/io.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const gateway_provider = @import("../gateway/gateway_provider.zig");
const token_pass = @import("../gateway/token_pass.zig");
const token_pass_check = @import("../gateway/token_pass_check.zig");
const token_pass_memory = @import("../gateway/token_pass_memory.zig");
const token_pass_team = @import("../gateway/token_pass_team.zig");
const config_runtime = @import("../config/config_runtime.zig");
const output_contracts = @import("../output/output_contracts.zig");
const provider_runtime = @import("provider_runtime.zig");
const session_commands = @import("../session/session_commands.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");

const Allocator = std.mem.Allocator;
const State = token_pass_check.State;
const Readiness = token_pass_check.Readiness;
const first_prompt_wait_ms = token_pass_check.first_prompt_wait_ms;
const name = token_pass_check.name;
const answerOf = token_pass_check.answerOf;
const answerLabel = token_pass_check.answerLabel;

pub fn Runtime(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        /// Starts the check for the current credential, unless this run
        /// already asked about its team. Applies the saved answer at once.
        pub fn start(app: *App) void {
            if (comptime builtin.single_threaded or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            const credential = app.auth.queuedPromptCredential() orelse return;
            // A login due for renewal waits for it, as `/credits` does: its
            // renewal starts the warmup, and so the check, again.
            if (credentials.sourceRefreshable(credential.source) and app.auth.credentialNeedsRefresh()) {
                debug_trace.logf("token_pass", "check deferred reason=credential_refresh_required", .{});
                return;
            }
            const named = name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team) orelse return;
            const state = &app.token_pass_check;
            if (state.asked) |asked| if (std.mem.eql(u8, &asked, &named.asked)) {
                // A new sign-in to the same team resets the status; its
                // answer still holds.
                const has_pass = state.answer == .has_pass;
                if ((app.model_cache.tokenPassStatus() == .active) != has_pass) app.model_cache.adoptSavedTokenPass(state.answer);
                return;
            };

            // A check for an earlier credential answers for another team.
            if (state.lookup.task != null) debug_trace.logf("token_pass", "check dropped reason=credential_changed", .{});
            // Retired, not awaited: this runs on the input loop.
            state.lookup.cancel();
            state.asked = named.asked;
            state.saved_as = named.saved_as;
            state.started_ms = null;
            // Nothing in this run has answered for the new team yet.
            state.heard = false;
            state.credit = .{};
            const saved: ?token_pass.Answer = if (io_mod.homeDir()) |home|
                if (named.saved_as) |id| token_pass_memory.load(app.alloc, home, &id) else null
            else
                null;
            state.had_saved = saved != null;
            state.answer = saved;
            app.model_cache.adoptSavedTokenPass(saved);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=saved err={s}", .{@errorName(err)});
            };

            const input: gateway_provider.CreditsLookupInput = .{
                .credential = credential.api_key,
                .credential_source = credential.source,
                .account_id = credential.account orelse app.auth.accountId(),
                .tenant = credential.gateway_team,
            };
            _ = state.lookup.start(gatewayCredits(app), input, null, 0) catch |err| {
                debug_trace.logf("token_pass", "check start failed err={s}", .{@errorName(err)});
                settleStart(app);
                return;
            };
            state.started_ms = io_mod.awakeMilliTimestamp();
            debug_trace.logf("token_pass", "check started saved={s}", .{answerLabel(saved)});
        }

        /// Takes the check's answer once it arrives. Returns true when the
        /// screen shows something new.
        pub fn collect(app: *App) !bool {
            if (comptime !@hasField(App, "token_pass_check")) return false;
            const state = &app.token_pass_check;
            var result = state.lookup.take() orelse return false;
            defer result.deinit();
            state.started_ms = null;
            const answer = answerOf(result.snapshot);
            var trace_deferred = false;
            if (answer) |fresh| {
                state.credit = token_pass_check.creditOf(result.snapshot).status();
                trace_deferred = recordWithHome(app, fresh, "credits_check", io_mod.homeDir(), true);
            }
            if (!trace_deferred) {
                debug_trace.logf("token_pass", "check answered answer={s}", .{answerLabel(answer)});
            }
            try applyStartModel(app);
            // A saved answer the check confirms leaves the model as it was.
            try noteStartModel(app);
            // A check that failed leaves the start model open for another
            // answer, such as the catalog's, until the first prompt.
            if (answer != null) settleStart(app);
            return true;
        }

        /// Whether an instance that the Token Pass state serves runs on AI
        /// Gateway: the first instance, whose start model it decides, or the
        /// instance on show. The answer and the catalog marks belong to the
        /// whole process, so an AI Gateway instance needs them either way;
        /// `applyStartModel` moves only an AI Gateway first instance.
        fn gatewayInUse(app: *App) bool {
            const first_on_gateway = app_agents_runtime.Runtime(App).firstOpen(app) and
                provider_runtime.providerOf(app, &app.main_agent) == .gateway;
            return first_on_gateway or provider_runtime.provider(app) == .gateway;
        }

        /// AI Gateway's own credits lookup, whichever provider the first
        /// instance runs on: the check asks about the AI Gateway team.
        fn gatewayCredits(app: *App) gateway_provider.CreditsProvider {
            if (comptime @hasDecl(App, "providerCredits")) {
                return app.providerCredits(.gateway) orelse gateway_provider.unavailable_credits_provider;
            }
            return app.creditsProvider();
        }

        /// Settles the first instance's start model, which only an AI Gateway
        /// first instance has.
        fn settleStart(app: *App) void {
            if (provider_runtime.providerOf(app, &app.main_agent) == .gateway) app.token_pass_check.start_settled = true;
        }

        /// Adopts a Token Pass answer already fetched during team preparation,
        /// and the credit that reply named, so team selection does not wait
        /// for or repeat the background check.
        pub fn adoptPrepared(
            app: *App,
            credits_answer: ?token_pass.Answer,
            credit: token_pass.CreditStatus,
            catalog_has_marks: bool,
        ) !void {
            if (comptime !@hasField(App, "model_cache") or !@hasDecl(@FieldType(App, "model_cache"), "observeTokenPassAnswer")) return;
            if (!gatewayInUse(app)) return;

            if (credits_answer) |fresh| {
                if (comptime @hasField(App, "token_pass_check")) {
                    const state = &app.token_pass_check;
                    if (app.auth.queuedPromptCredential()) |credential| {
                        if (name(app.alloc, credential.source, credential.api_key, credential.account orelse app.auth.accountId(), credential.gateway_team)) |named| {
                            const same_team = if (state.asked) |asked| std.mem.eql(u8, &asked, &named.asked) else false;
                            state.lookup.cancel();
                            state.asked = named.asked;
                            state.saved_as = named.saved_as;
                            state.started_ms = null;
                            if (!same_team) {
                                state.had_saved = false;
                                state.answer = null;
                                state.heard = false;
                            }
                        }
                    }
                    state.credit = credit;
                    record(app, fresh, "credits_check");
                    try applyStartModel(app);
                    try noteStartModel(app);
                    settleStart(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(fresh, "credits_check");
                return;
            }

            if (catalog_has_marks) {
                if (comptime @hasField(App, "token_pass_check")) {
                    start(app);
                    record(app, .has_pass, token_pass_team.catalog_source);
                    try applyStartModel(app);
                    try noteStartModel(app);
                    return;
                }
                app.model_cache.observeTokenPassAnswer(.has_pass, token_pass_team.catalog_source);
                return;
            }

            if (comptime @hasField(App, "token_pass_check")) start(app);
        }

        /// Records what AI Gateway said about the team: the check's answer, a
        /// `/credits` reply, a response Token Pass served, or a Token Pass
        /// denial. fx saves each new answer for the team off the input loop.
        pub fn record(app: *App, answer: token_pass.Answer, source: []const u8) void {
            _ = recordWithHome(app, answer, source, io_mod.homeDir(), false);
        }

        fn recordWithHome(app: *App, answer: token_pass.Answer, source: []const u8, home_dir: ?[]const u8, log_check_answered: bool) bool {
            app.model_cache.observeTokenPassAnswer(answer, source);
            if (comptime !@hasField(App, "token_pass_check")) return false;
            const state = &app.token_pass_check;
            // Every source that records answers in this run; the saved answer
            // arrives through `start`.
            state.heard = true;
            if (state.answer == answer) {
                if (log_check_answered) {
                    if (state.saved_as) |id| if (home_dir) |home| {
                        return state.deferCheckAnsweredTrace(home, id, answer);
                    };
                }
                return false;
            }
            state.answer = answer;
            if (state.saved_as) |id| if (home_dir) |home| {
                return state.enqueueSave(home, id, answer, log_check_answered);
            };
            return false;
        }

        /// Routes a signed-out fx login's Token Pass cleanup through the TUI's
        /// ordered background queue so any queued or in-flight save for that
        /// team cannot resurrect the answer after `/logout vercel`.
        pub fn forgetSignedOut(app: *App, account: ?[]const u8, team: ?[]const u8) void {
            forgetSignedOutInHome(app, io_mod.homeDir(), account, team);
        }

        fn forgetSignedOutInHome(app: *App, home_dir: ?[]const u8, account: ?[]const u8, team: ?[]const u8) void {
            const home = home_dir orelse return;
            if (comptime !@hasField(App, "token_pass_check")) {
                token_pass_check.forgetSignedOut(app.alloc, home, .fx_login, null, account, team);
                return;
            }
            const named = name(app.alloc, .fx_login, null, account, team) orelse return;
            const id = named.saved_as orelse return;
            const state = &app.token_pass_check;
            if (state.saved_as) |current| if (std.mem.eql(u8, &current, &id)) {
                state.lookup.cancel();
                state.asked = null;
                state.saved_as = null;
                state.answer = null;
                state.started_ms = null;
            };
            state.enqueueForget(home, id);
        }

        /// A catalog that marks Token Pass models, which AI Gateway sends only
        /// to a team with an active pass: it answers for the team until AI
        /// Gateway answers in this run (`token_pass_team.catalogAnswers`).
        pub fn observeCatalog(app: *App) void {
            if (comptime !@hasField(App, "model_cache") or !@hasField(App, "token_pass_check")) return;
            if (!gatewayInUse(app)) return;
            if (app.model_cache.tokenPassStatus() == .active or !token_pass_team.catalogAnswers()) return;
            record(app, .has_pass, token_pass_team.catalog_source);
            applyStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model not applied source=catalog err={s}", .{@errorName(err)});
            };
            noteStartModel(app) catch |err| {
                debug_trace.logf("token_pass", "start model notice not written source=catalog err={s}", .{@errorName(err)});
            };
        }

        /// A response that names `token-pass` as the provider that served it.
        pub fn observeServedBy(app: *App, served_by: []const u8) void {
            if (token_pass.isTokenPassProvider(served_by)) record(app, .has_pass, "served_by");
        }

        /// AI Gateway's 403 for a team without an active Token Pass, as the
        /// reply's own error says (`SemanticNotice.gateway_no_active_token_pass`).
        pub fn observeNoActivePass(app: *App) void {
            record(app, .no_pass, "denied");
        }

        /// For the first prompt of a session: waits while the check that
        /// decides its model runs, up to `first_prompt_wait_ms`.
        pub fn collectPendingPrompt(app: *App, agent: *AppAgent) Readiness {
            if (comptime !@hasField(App, "token_pass_check")) return .current;
            const state = &app.token_pass_check;
            if (state.start_settled) return .current;
            // Another instance's prompt never settles the first instance's start model.
            if (agent != &app.main_agent) return .current;
            // A first instance on another provider has no Token Pass start model to wait for.
            if (provider_runtime.providerOf(app, agent) != .gateway) return .current;
            if (agent.session.agent.history.items.len != 0 or state.start_model_source != .compiled_default) {
                state.start_settled = true;
                return .current;
            }
            if (state.holdsFirstPrompt(io_mod.awakeMilliTimestamp())) return .pending;
            // The wait ran out with nothing known of the team; an answer from
            // another source, such as the catalog, needs no wait.
            if (state.started_ms != null and state.answer == null) {
                debug_trace.logf("token_pass", "first prompt sent before the check answered wait_ms={d}", .{first_prompt_wait_ms});
            }
            state.start_settled = true;
            return .current;
        }

        /// Puts a new session that nothing chose a model for on the start
        /// model for its team: the Token Pass default with Token Pass, the
        /// built-in default otherwise. The session saves it, and no setting
        /// changes (`session_commands.adoptStartModel`).
        fn applyStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (state.start_settled) return;
            if (state.start_model_source != .compiled_default) return;
            const agent = &app.main_agent;
            // Only an AI Gateway first instance has a Token Pass start model.
            if (provider_runtime.providerOf(app, agent) != .gateway) return;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                // The first instance closed before its start model was known.
                debug_trace.logf("token_pass", "start model dropped reason=first_instance_closed", .{});
                return;
            }
            const seed = &app.instances.seed;
            if (agent.session.agent.history.items.len != 0) return;
            const has_pass = app.model_cache.tokenPassStatus() == .active;
            const current = provider_runtime.modelOf(app, agent);
            const target = token_pass.startModelFor(current, seed.configured_model, has_pass) orelse return;
            if (std.mem.eql(u8, current, target)) return;
            debug_trace.logf("token_pass", "start model={s}", .{target});
            // The speeds follow the rule `fx ask` and `fx acp` follow: the
            // settings', then the launch's flags, and Token Pass turns off
            // each speed that no flag set.
            try session_commands.Commands(App).adoptStartModel(app, agent, target, token_pass.runSpeeds(startSpeedInputs(seed), has_pass));
            state.fx_moved_to_default = has_pass;
            if (!has_pass and state.default_noted) {
                // The transcript said Token Pass is active; say what changed.
                const body = try app.alloc.print(token_pass.not_active_notice_format, .{target});
                defer app.alloc.free(body);
                try pushFirstInstanceNotice(app, body);
                state.default_noted = false;
            }
            try noteStartModel(app);
        }

        /// What the start model's speeds come from: the settings' speeds as
        /// the launch read them, before its flags; the launch's
        /// `--fast` or `--no-fast` and `--ultrafast` or `--no-ultrafast`.
        /// The settings' ultrafast mode is FX_ULTRAFAST's, else the
        /// settings', and holds the `--ultrafast` flag too when one was
        /// given, which the flag overrides anyway.
        fn startSpeedInputs(seed: anytype) token_pass.SpeedInputs {
            return .{
                .settings = .{
                    .fast_mode = seed.fast_mode,
                    .ultrafast_mode = seed.ultrafast_process_override orelse seed.configured_ultrafast_mode,
                },
                .fast_flag = seed.fast_process_override,
                .ultrafast_flag = seed.launch_choices.ultrafast_mode,
            };
        }

        /// Queues a start-model notice on the first instance's own worker, so
        /// it shows in that instance's transcript and never on the screen of
        /// another instance. The queue holds it while the instance is hidden.
        fn pushFirstInstanceNotice(app: *App, body: []const u8) !void {
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, &app.main_agent, .{
                .topic = "",
                .tone = .neutral,
                .body = body,
            });
        }

        /// Counts the line after a reply that AI Gateway credit paid for
        /// (`token_pass.used_up_notice`) as shown in `agent`'s session, once
        /// its transcript said the Token Pass credit is used up: that line
        /// already told the person AI Gateway credit pays. A 5-hour window
        /// that runs out leaves the start line saying Token Pass is active,
        /// so the reply line still shows then. `fx ask` and ACP write no
        /// start line and keep the reply line.
        pub fn markCreditPaidReplyTold(app: *App, agent: *AppAgent) !void {
            if (comptime @hasField(AppAgent, "session") and @hasDecl(@FieldType(AppAgent, "session"), "claimContextNotice")) {
                _ = try agent.session.claimContextNotice(app.alloc, token_pass.used_up_notice);
            }
        }

        /// Says in the transcript that the session runs the Token Pass
        /// default because the team has Token Pass, once that is known to be
        /// true (`State.shouldNoteDefault`).
        fn noteStartModel(app: *App) !void {
            const state = &app.token_pass_check;
            if (!app_agents_runtime.Runtime(App).firstOpen(app)) {
                // A closed first instance has no transcript for the note. Its
                // model is still the one fx moved it to, since nothing can
                // change it any more.
                if (state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, true)) {
                    debug_trace.logf("token_pass", "start model note dropped reason=first_instance_closed", .{});
                }
                return;
            }
            const model_is_default = std.mem.eql(u8, provider_runtime.modelOf(app, &app.main_agent), token_pass.default_model);
            if (!state.shouldNoteDefault(state.lookup.task != null, app.model_cache.tokenPassStatus() == .active, model_is_default)) return;
            if (state.credit.used_up) {
                const body = try token_pass.usedUpModelNotice(app.alloc, state.credit.reset_day);
                defer app.alloc.free(body);
                try pushFirstInstanceNotice(app, body);
                try markCreditPaidReplyTold(app, &app.main_agent);
            } else {
                try pushFirstInstanceNotice(app, token_pass.default_model_notice);
            }
            // Marked only once written: a notice that failed is tried again,
            // and the "not active" line above never follows one the
            // transcript does not show.
            state.default_noted = true;
            debug_trace.logf("token_pass", "start model noted model={s}", .{token_pass.default_model});
        }
    };
}

test "token pass check: the start model's speed inputs take the settings, FX_ULTRAFAST, and the launch's flags" {
    const Seed = @FieldType(@FieldType(ClosedFirstStartFakeApp, "instances"), "seed");
    const Case = struct { name: []const u8, seed: Seed, expect: token_pass.SpeedInputs };
    const cases = [_]Case{
        .{ .name = "the settings alone", .seed = .{ .fast_mode = true, .configured_ultrafast_mode = true }, .expect = .{ .settings = .{ .fast_mode = true, .ultrafast_mode = true } } },
        .{ .name = "FX_ULTRAFAST over the settings", .seed = .{ .configured_ultrafast_mode = false, .ultrafast_process_override = true }, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = true } } },
        .{ .name = "--no-fast", .seed = .{ .fast_mode = true, .fast_process_override = false }, .expect = .{ .settings = .{ .fast_mode = true, .ultrafast_mode = false }, .fast_flag = false } },
        .{ .name = "--fast also sets --no-ultrafast", .seed = .{ .fast_process_override = true, .ultrafast_process_override = false, .launch_choices = .{ .ultrafast_mode = false } }, .expect = .{ .settings = .{ .fast_mode = false, .ultrafast_mode = false }, .fast_flag = true, .ultrafast_flag = false } },
        .{ .name = "--ultrafast also sets --no-fast", .seed = .{ .fast_mode = true, .fast_process_override = false, .ultrafast_process_override = true, .launch_choices = .{ .ultrafast_mode = true } }, .expect = .{ .settings = .{ .fast_mode = true, .ultrafast_mode = true }, .fast_flag = false, .ultrafast_flag = true } },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqualDeep(case.expect, Runtime(ClosedFirstStartFakeApp).startSpeedInputs(&case.seed));
    }
}

test "token pass check: a used-up Token Pass credit gets its own start notice with the reset day" {
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        token_pass_check: State = .{
            .heard = true,
            .fx_moved_to_default = true,
            .credit = .{ .used_up = true, .reset_day = "2027-01-14".* },
        },
        main_agent: struct {} = .{},
        selected_model: std.ArrayList(u8) = .empty,
        model_cache: struct {
            pub fn tokenPassStatus(_: *const @This()) token_pass.Status {
                return .active;
            }
        } = .{},
        bodies: std.ArrayList([]u8) = .empty,

        pub fn pushWorkerEvent(self: *@This(), event: anytype) !void {
            defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            try self.bodies.append(self.alloc, try self.alloc.dupe(u8, event.semantic_notice.body));
        }
    };
    var app: FakeApp = .{};
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(std.testing.allocator);
    defer {
        for (app.bodies.items) |body| std.testing.allocator.free(body);
        app.bodies.deinit(std.testing.allocator);
    }
    try app.selected_model.appendSlice(std.testing.allocator, token_pass.default_model);

    try Runtime(FakeApp).noteStartModel(&app);
    try Runtime(FakeApp).noteStartModel(&app);
    try std.testing.expectEqual(@as(usize, 1), app.bodies.items.len);
    try std.testing.expectEqualStrings(
        "Token Pass credit is used up until 2027-01-14, so AI Gateway credit pays for deepseek/deepseek-v4.1-flash. Change it with /model.",
        app.bodies.items[0],
    );
    try std.testing.expect(app.token_pass_check.default_noted);
}

test "token pass check: the used-up start notice counts the reply-on-credit line as shown, and the active one does not" {
    const FakeSession = struct {
        claimed: std.ArrayList([]u8) = .empty,

        pub fn claimContextNotice(self: *@This(), alloc: std.mem.Allocator, notice: []const u8) !bool {
            for (self.claimed.items) |seen| if (std.mem.eql(u8, seen, notice)) return false;
            try self.claimed.append(alloc, try alloc.dupe(u8, notice));
            return true;
        }
    };
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        token_pass_check: State = .{ .heard = true, .fx_moved_to_default = true },
        main_agent: struct { session: FakeSession = .{} } = .{},
        selected_model: std.ArrayList(u8) = .empty,
        model_cache: struct {
            pub fn tokenPassStatus(_: *const @This()) token_pass.Status {
                return .active;
            }
        } = .{},
        bodies: std.ArrayList([]u8) = .empty,

        pub fn pushWorkerEvent(self: *@This(), event: anytype) !void {
            defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            try self.bodies.append(self.alloc, try self.alloc.dupe(u8, event.semantic_notice.body));
        }

        fn deinit(self: *@This()) void {
            self.token_pass_check.deinit();
            self.selected_model.deinit(self.alloc);
            for (self.bodies.items) |body| self.alloc.free(body);
            self.bodies.deinit(self.alloc);
            for (self.main_agent.session.claimed.items) |text| self.alloc.free(text);
            self.main_agent.session.claimed.deinit(self.alloc);
        }
    };
    const Case = struct { name: []const u8, credit: token_pass.CreditStatus, claims_reply_line: bool };
    const cases = [_]Case{
        .{ .name = "credit used up for the month", .credit = .{ .used_up = true, .reset_day = "2027-01-14".* }, .claims_reply_line = true },
        // A 5-hour window that ran out leaves the monthly credit, so the
        // start says Token Pass is active and the reply line still shows.
        .{ .name = "credit left", .credit = .{}, .claims_reply_line = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        var app: FakeApp = .{};
        defer app.deinit();
        app.token_pass_check.credit = case.credit;
        try app.selected_model.appendSlice(app.alloc, token_pass.default_model);

        try Runtime(FakeApp).noteStartModel(&app);

        try std.testing.expectEqual(@as(usize, 1), app.bodies.items.len);
        try std.testing.expectEqual(case.claims_reply_line, std.mem.startsWith(u8, app.bodies.items[0], "Token Pass credit is used up"));
        // The session then drops the reply line as already shown.
        try std.testing.expectEqual(!case.claims_reply_line, try app.main_agent.session.claimContextNotice(app.alloc, token_pass.used_up_notice));
    }
}

test "token pass check: a Token Pass notice that could not be written counts as not shown" {
    const FakeApp = struct {
        alloc: std.mem.Allocator = std.testing.allocator,
        token_pass_check: State = .{ .heard = true, .fx_moved_to_default = true },
        main_agent: struct {} = .{},
        selected_model: std.ArrayList(u8) = .empty,
        model_cache: struct {
            pub fn tokenPassStatus(_: *const @This()) token_pass.Status {
                return .active;
            }
        } = .{},
        fail_notice: bool = true,
        notices: usize = 0,

        pub fn pushWorkerEvent(self: *@This(), event: anytype) !void {
            if (self.fail_notice) return error.InjectedNoticeFailure;
            defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
            const notice = event.semantic_notice;
            try std.testing.expectEqualStrings(token_pass.default_model_notice, notice.body);
            self.notices += 1;
        }
    };
    var app: FakeApp = .{};
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(std.testing.allocator);
    try app.selected_model.appendSlice(std.testing.allocator, token_pass.default_model);

    try std.testing.expectError(error.InjectedNoticeFailure, Runtime(FakeApp).noteStartModel(&app));
    try std.testing.expect(!app.token_pass_check.default_noted);

    app.fail_notice = false;
    try Runtime(FakeApp).noteStartModel(&app);
    try Runtime(FakeApp).noteStartModel(&app);
    try std.testing.expectEqual(@as(usize, 1), app.notices);
    try std.testing.expect(app.token_pass_check.default_noted);
}

/// Traces the token_pass scope into a temporary file while a test runs, and reads back what it wrote.
const TokenPassTrace = struct {
    tmp: std.testing.TmpDir,
    path: []u8,

    fn start(alloc: std.mem.Allocator) !TokenPassTrace {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir_path = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
        defer alloc.free(dir_path);
        const path = try std.Io.Dir.path.join(alloc, &.{ dir_path, "trace.log" });
        errdefer alloc.free(path);
        debug_trace.resetForTest();
        try debug_trace.configureForTestWithScopes(alloc, path, "token_pass");
        return .{ .tmp = tmp, .path = path };
    }

    /// Stops the trace and returns what it wrote, or empty text when it wrote nothing. The caller frees it.
    fn finish(self: *const TokenPassTrace, alloc: std.mem.Allocator) ![]u8 {
        debug_trace.shutdown();
        var file = std.Io.Dir.openFileAbsolute(io_mod.getIo(), self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return alloc.dupe(u8, ""),
            else => return err,
        };
        defer file.close(io_mod.getIo());
        return io_mod.readFileToEnd(alloc, &file, 4096);
    }

    fn deinit(self: *TokenPassTrace, alloc: std.mem.Allocator) void {
        debug_trace.resetForTest();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

const FakeCredential = struct {
    source: credentials.Source,
    api_key: []const u8,
    account: ?[]const u8 = null,
    gateway_team: ?[]const u8 = null,
};

const FakeAuth = struct {
    credential: ?FakeCredential = null,
    needs_refresh: bool = false,

    pub fn queuedPromptCredential(self: *const FakeAuth) ?FakeCredential {
        return self.credential;
    }

    pub fn credentialNeedsRefresh(self: *const FakeAuth) bool {
        return self.needs_refresh;
    }

    pub fn accountId(_: *const FakeAuth) ?[]const u8 {
        return null;
    }
};

const ClosedFirstStartFakeApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    workspace_root: []const u8 = "/Users/example/project",
    fast_mode: bool = false,
    auth: FakeAuth = .{},
    shell: struct {
        render_requests: struct {
            pub fn request(_: *@This(), _: anytype) void {}
        } = .{},
    } = .{},
    token_pass_check: State = .{ .heard = true },
    main_agent: @import("../agents/agents.zig").Agent = .{},
    screen_owner: ?*@import("../agents/agents.zig").Agent = null,
    instances: struct {
        first_open: bool = true,
        seed: struct {
            configured_model: []const u8 = "test/configured-model",
            fast_mode: bool = false,
            configured_ultrafast_mode: bool = false,
            ultrafast_process_override: ?bool = null,
            fast_process_override: ?bool = null,
            launch_choices: struct { ultrafast_mode: ?bool = null } = .{},
        } = .{},
    } = .{},
    selected_provider: @import("../config/model_provider.zig").ProviderId = .gateway,
    selected_model: std.ArrayList(u8) = .empty,
    model_cache: struct {
        status: token_pass.Status = .active,
        observed: usize = 0,

        pub fn tokenPassStatus(self: *const @This()) token_pass.Status {
            return self.status;
        }

        pub fn observeTokenPassAnswer(self: *@This(), answer: token_pass.Answer, _: []const u8) void {
            self.observed += 1;
            self.status = if (answer == .has_pass) .active else .unknown;
        }

        pub fn adoptSavedTokenPass(_: *@This(), _: ?token_pass.Answer) void {}
    } = .{},
    notices: usize = 0,
    /// AI Gateway's lookup, as the real app's `providerCredits(.gateway)`;
    /// null for any other provider.
    gateway_credits: ?gateway_provider.CreditsProvider = null,

    pub fn writeDomainNotice(self: *@This(), _: anytype, _: bool) !void {
        self.notices += 1;
    }

    /// As the real app's: the selected provider's lookup, so a Codex first
    /// instance has none.
    pub fn creditsProvider(self: *@This()) gateway_provider.CreditsProvider {
        if (self.selected_provider != .gateway) return gateway_provider.unavailable_credits_provider;
        return self.gateway_credits orelse .{ .fetch_fn = unusedCreditsFetch };
    }

    pub fn providerCredits(self: *const @This(), provider: @import("../config/model_provider.zig").ProviderId) ?gateway_provider.CreditsProvider {
        return if (provider == .gateway) self.gateway_credits else null;
    }

    fn unusedCreditsFetch(_: ?*anyopaque, _: std.mem.Allocator, _: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        @panic("the credits check must not start in this test");
    }
};

test "token pass check: a closed first instance takes no start model" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .instances = .{ .first_open = false } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, app.instances.seed.configured_model);

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqualStrings(app.instances.seed.configured_model, app.selected_model.items);
    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(!app.token_pass_check.fx_moved_to_default);
    try std.testing.expect(std.mem.find(u8, trace, "start model dropped reason=first_instance_closed") != null);
}

test "token pass check: a settled start traces no drop when the first instance has closed" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{
        .instances = .{ .first_open = false },
        .token_pass_check = .{ .heard = true, .start_settled = true },
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);
    try Runtime(ClosedFirstStartFakeApp).noteStartModel(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "dropped") == null);
}

test "token pass check: a closed first instance writes no start-model notice" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{
        .instances = .{ .first_open = false },
        .token_pass_check = .{ .heard = true, .fx_moved_to_default = true },
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, token_pass.default_model);

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    try Runtime(ClosedFirstStartFakeApp).noteStartModel(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(!app.token_pass_check.default_noted);
    try std.testing.expect(std.mem.find(u8, trace, "start model note dropped reason=first_instance_closed") != null);
}

test "token pass check: the start model goes to the first instance while another instance is on show" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .token_pass_check = .{ .heard = true } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, app.instances.seed.configured_model);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, "shown/model"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);

    // The first instance takes the start model and its notice; the instance on show keeps its own model and writes nothing.
    try std.testing.expectEqualStrings(token_pass.default_model, app.selected_model.items);
    try std.testing.expectEqualStrings("shown/model", shown.session_persistence.session_preferences.?.model);
    try std.testing.expectEqual(@as(usize, 0), app.notices);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings(token_pass.default_model_notice, events.items[0].semantic_notice.body);
}

test "token pass check: the revert notice goes to the first instance while another instance is on show" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{
        .token_pass_check = .{ .heard = true, .fx_moved_to_default = true, .default_noted = true },
        .model_cache = .{ .status = .unknown },
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, token_pass.default_model);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, "shown/model"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);

    // Token Pass is not active, so the first instance goes back to the built-in default and says so in its own transcript.
    try std.testing.expectEqualStrings(app.instances.seed.configured_model, app.selected_model.items);
    try std.testing.expectEqualStrings("shown/model", shown.session_persistence.session_preferences.?.model);
    try std.testing.expectEqual(@as(usize, 0), app.notices);
    try std.testing.expect(!app.token_pass_check.default_noted);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
    try std.testing.expectEqual(@as(usize, 1), events.items.len);
    try std.testing.expectEqualStrings(
        "Token Pass is not active, so fx uses test/configured-model. Change it with /model.",
        events.items[0].semantic_notice.body,
    );
}

test "token pass check: a catalog with Token Pass marks answers for a gateway first instance while a Codex instance is on show" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    defer token_pass_team.clear();
    token_pass_team.clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.publishCatalog(&entries);
    var app: ClosedFirstStartFakeApp = .{ .model_cache = .{ .status = .unknown } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, app.instances.seed.configured_model);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-5.4-mini"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    Runtime(ClosedFirstStartFakeApp).observeCatalog(&app);

    // The first instance runs on AI Gateway, so the marks answer for its team, whatever the instance on show runs on.
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
    try std.testing.expect(app.token_pass_check.heard);
}

test "token pass check: a prompt on another instance leaves the first instance's start model open" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .token_pass_check = .{ .started_ms = io_mod.awakeMilliTimestamp() } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, app.instances.seed.configured_model);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try alloc.dupe(u8, "shown/model"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    try std.testing.expectEqual(Readiness.current, Runtime(ClosedFirstStartFakeApp).collectPendingPrompt(&app, &shown));
    try std.testing.expect(!app.token_pass_check.start_settled);

    // The check answers has_pass after that prompt: the first instance still takes its start model.
    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);
    try std.testing.expectEqualStrings(token_pass.default_model, app.selected_model.items);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
}

test "token pass check: a credits answer from team preparation reaches the first instance while a Codex instance is on show" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{};
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, app.instances.seed.configured_model);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-5.4-mini"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    try Runtime(ClosedFirstStartFakeApp).adoptPrepared(&app, .has_pass, .{}, false);

    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
    try std.testing.expectEqualStrings(token_pass.default_model, app.selected_model.items);
    var events = app.main_agent.worker.takeEvents();
    defer events.deinit(std.heap.c_allocator);
    defer for (events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
}

test "token pass check: start checks the first instance's credential while a Codex instance is on show" {
    const alloc = std.testing.allocator;
    // A login due for renewal stops the check before its lookup starts, so
    // the trace shows that the start gate passed without a network call.
    var app: ClosedFirstStartFakeApp = .{ .auth = .{
        .credential = .{ .source = .fx_login, .api_key = "key" },
        .needs_refresh = true,
    } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-5.4-mini"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    Runtime(ClosedFirstStartFakeApp).start(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "check deferred reason=credential_refresh_required") != null);
}

test "token pass check: collectPendingPrompt settles at once when a model was already chosen" {
    const FakeApp = struct {
        token_pass_check: State = .{},
        selected_provider: @import("../config/model_provider.zig").ProviderId = .gateway,
        main_agent: struct {
            session: struct {
                agent: struct {
                    history: struct {
                        items: []const u8 = &.{},
                    } = .{},
                } = .{},
            } = .{},
        } = .{},
        instances: struct {
            seed: struct {
                model_source: config_runtime.ModelSource = .compiled_default,
            } = .{},
        } = .{},
    };
    const now = io_mod.awakeMilliTimestamp();

    for ([_]config_runtime.ModelSource{ .user_global, .user_workspace, .process_override }) |source| {
        var app: FakeApp = .{
            .token_pass_check = .{ .started_ms = now, .start_model_source = source },
            .instances = .{ .seed = .{ .model_source = source } },
        };
        try std.testing.expectEqual(Readiness.current, Runtime(FakeApp).collectPendingPrompt(&app, &app.main_agent));
        try std.testing.expect(app.token_pass_check.start_settled);
    }

    // A launch profile sets main's own start model while keeping the instance seed compiled_default.
    var profile_app: FakeApp = .{
        .token_pass_check = .{ .started_ms = now, .start_model_source = .process_override },
        .instances = .{ .seed = .{ .model_source = .compiled_default } },
    };
    try std.testing.expectEqual(Readiness.current, Runtime(FakeApp).collectPendingPrompt(&profile_app, &profile_app.main_agent));
    try std.testing.expect(profile_app.token_pass_check.start_settled);

    var default_app: FakeApp = .{
        .token_pass_check = .{ .started_ms = now, .start_model_source = .compiled_default },
        .instances = .{ .seed = .{ .model_source = .compiled_default } },
    };
    try std.testing.expectEqual(Readiness.pending, Runtime(FakeApp).collectPendingPrompt(&default_app, &default_app.main_agent));
    try std.testing.expect(!default_app.token_pass_check.start_settled);
}

/// A launched instance on AI Gateway, shown while the first instance runs on Codex.
fn showGatewayInstance(app: *ClosedFirstStartFakeApp, shown: *@import("../agents/agents.zig").Agent) !void {
    shown.session_persistence.session_preferences = .{
        .provider = .gateway,
        .model = try std.testing.allocator.dupe(u8, "google/gemini-4-neon"),
        .effort = .auto,
        .fast_mode = false,
    };
    app.screen_owner = shown;
}

test "token pass check: a credits answer from team preparation reaches an AI Gateway instance on show while the first instance is on Codex" {
    const alloc = std.testing.allocator;
    for ([_]bool{ true, false }) |first_open| {
        var app: ClosedFirstStartFakeApp = .{
            .selected_provider = .codex,
            .instances = .{ .first_open = first_open },
            .model_cache = .{ .status = .unknown },
        };
        defer app.token_pass_check.deinit();
        defer app.selected_model.deinit(alloc);
        try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
        var shown: @import("../agents/agents.zig").Agent = .{};
        try showGatewayInstance(&app, &shown);
        defer alloc.free(shown.session_persistence.session_preferences.?.model);

        try Runtime(ClosedFirstStartFakeApp).adoptPrepared(&app, .has_pass, .{}, false);

        try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
        try std.testing.expectEqual(token_pass.Status.active, app.model_cache.status);
        // The Codex first instance keeps its own model and its start stays open.
        try std.testing.expectEqualStrings("gpt-5.4-mini", app.selected_model.items);
        try std.testing.expect(!app.token_pass_check.start_settled);
    }
}

test "token pass check: catalog marks from team preparation reach an AI Gateway instance on show while the first instance is on Codex" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .selected_provider = .codex, .model_cache = .{ .status = .unknown } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    try Runtime(ClosedFirstStartFakeApp).adoptPrepared(&app, null, .{}, true);

    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
    try std.testing.expectEqual(token_pass.Status.active, app.model_cache.status);
    try std.testing.expectEqualStrings("gpt-5.4-mini", app.selected_model.items);
}

test "token pass check: start checks the credential for an AI Gateway instance on show while the first instance is on Codex" {
    const alloc = std.testing.allocator;
    // A login due for renewal stops the check before its lookup starts, so
    // the trace shows that the start gate passed without a network call.
    var app: ClosedFirstStartFakeApp = .{
        .selected_provider = .codex,
        .auth = .{ .credential = .{ .source = .fx_login, .api_key = "key" }, .needs_refresh = true },
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    Runtime(ClosedFirstStartFakeApp).start(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "check deferred reason=credential_refresh_required") != null);
}

test "token pass check: a catalog with Token Pass marks answers for an AI Gateway instance on show while the first instance is on Codex" {
    const alloc = std.testing.allocator;
    const model_catalog = @import("../gateway/model_catalog.zig");
    defer token_pass_team.clear();
    token_pass_team.clear();
    var entries = [_]model_catalog.ModelCatalogEntry{
        .{ .id = @constCast("zai/glm-5.3"), .model_type = @constCast("language"), .token_pass = true },
    };
    token_pass_team.publishCatalog(&entries);
    var app: ClosedFirstStartFakeApp = .{ .selected_provider = .codex, .model_cache = .{ .status = .unknown } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    Runtime(ClosedFirstStartFakeApp).observeCatalog(&app);

    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
    try std.testing.expectEqual(token_pass.Status.active, app.model_cache.status);
    try std.testing.expectEqualStrings("gpt-5.4-mini", app.selected_model.items);
}

test "token pass check: a first instance on Codex sends its first prompt without waiting for the check" {
    var app: ClosedFirstStartFakeApp = .{
        .selected_provider = .codex,
        .token_pass_check = .{ .started_ms = io_mod.awakeMilliTimestamp() },
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(std.testing.allocator);

    try std.testing.expectEqual(Readiness.current, Runtime(ClosedFirstStartFakeApp).collectPendingPrompt(&app, &app.main_agent));
    try std.testing.expect(!app.token_pass_check.start_settled);
}

/// AI Gateway's credits lookup in a test: it counts its calls and answers
/// that the team has Token Pass.
const GatewayCreditsFake = struct {
    calls: std.atomic.Value(u32) = .init(0),

    fn provider(self: *GatewayCreditsFake) gateway_provider.CreditsProvider {
        return .{ .context = self, .fetch_fn = fetch };
    }

    fn fetch(context: ?*anyopaque, _: std.mem.Allocator, _: gateway_provider.CreditsLookupInput) output_contracts.CreditsSnapshot {
        const self: *GatewayCreditsFake = @ptrCast(@alignCast(context.?));
        _ = self.calls.fetchAdd(1, .seq_cst);
        return .{ .token_pass = .{} };
    }
};

/// A temporary HOME, so a check reads and saves its answer there.
const TempHome = struct {
    tmp: std.testing.TmpDir,
    path: []u8,
    map: std.process.Environ.Map,

    fn install(self: *TempHome, alloc: std.mem.Allocator) !void {
        self.tmp = std.testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.path = try io_mod.dirRealpathAlloc(alloc, self.tmp.dir, "");
        errdefer alloc.free(self.path);
        self.map = std.process.Environ.Map.init(alloc);
        errdefer self.map.deinit();
        try self.map.put("HOME", self.path);
        io_mod.setEnvironMap(&self.map);
    }

    fn deinit(self: *TempHome, alloc: std.mem.Allocator) void {
        io_mod.resetEnvironForTest();
        self.map.deinit();
        alloc.free(self.path);
        self.tmp.cleanup();
    }
};

test "token pass check: start asks AI Gateway's own credits lookup while the first instance is on Codex" {
    const alloc = std.testing.allocator;
    var home: TempHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    var credits: GatewayCreditsFake = .{};
    var app: ClosedFirstStartFakeApp = .{
        .selected_provider = .codex,
        .model_cache = .{ .status = .unknown },
        .token_pass_check = .{},
        .auth = .{ .credential = .{ .source = .ai_gateway_api_key, .api_key = "vck_test", .gateway_team = "team_test" } },
        .gateway_credits = credits.provider(),
    };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    Runtime(ClosedFirstStartFakeApp).start(&app);
    try std.testing.expect(app.token_pass_check.lookup.task != null);
    var answered = false;
    for (0..200) |_| {
        const seen = app.token_pass_check.lookup.wakeCount();
        if (try Runtime(ClosedFirstStartFakeApp).collect(&app)) {
            answered = true;
            break;
        }
        try app.token_pass_check.lookup.awaitFinish(seen, 100);
    }

    try std.testing.expect(answered);
    try std.testing.expectEqual(@as(u32, 1), credits.calls.load(.seq_cst));
    try std.testing.expectEqual(token_pass.Status.active, app.model_cache.status);
    // The Codex first instance keeps its model, and its start stays open.
    try std.testing.expectEqualStrings("gpt-5.4-mini", app.selected_model.items);
    try std.testing.expect(!app.token_pass_check.start_settled);
}

test "token pass check: a credential change on the input loop retires the running check without waiting, and its late answer is never taken" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const HeldCredits = @import("../gateway/credits_lookup_testing.zig").HeldCredits;
    const input_loop_guard = @import("../shared/input_loop_guard.zig");
    var home: TempHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    // The old team's check answers only once released, however it is
    // cancelled, as a slow endpoint does.
    var old_team: HeldCredits = .{ .ignores_cancel = true, .has_pass = true };
    var new_team: HeldCredits = .{ .has_pass = true };
    var app: ClosedFirstStartFakeApp = .{
        .selected_provider = .codex,
        .model_cache = .{ .status = .unknown },
        .token_pass_check = .{},
        .auth = .{ .credential = .{ .source = .ai_gateway_api_key, .api_key = "vck_old", .gateway_team = "team_old" } },
        .gateway_credits = old_team.provider(),
    };
    defer app.token_pass_check.deinit();
    // Before the deinit, which awaits the old check, when a step fails before
    // the releaser starts.
    defer old_team.release();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    Runtime(ClosedFirstStartFakeApp).start(&app);
    const old_task = app.token_pass_check.lookup.task orelse return error.TestCheckNeverStarted;
    // A failed yield only spins once more.
    while (old_team.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};
    // Ends the old check after 2 s, or once the test sets `stop_holding`, so
    // a start that waits for it returns, late.
    var stop_holding: std.atomic.Value(u32) = .init(0);
    const releaser = try std.Thread.spawn(.{}, HeldCredits.releaseOnceWaiting, .{ &old_team, &stop_holding, 2_000 });
    defer releaser.join();
    defer stop_holding.store(1, .release);

    app.auth.credential = .{ .source = .ai_gateway_api_key, .api_key = "vck_new", .gateway_team = "team_new" };
    app.gateway_credits = new_team.provider();
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    Runtime(ClosedFirstStartFakeApp).start(&app);
    input_loop_guard.leave();
    try std.testing.expect(!old_team.released.load(.seq_cst));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(app.token_pass_check.lookup.task != null);
    try std.testing.expect(app.token_pass_check.lookup.task != old_task);

    new_team.release();
    var answered = false;
    for (0..200) |_| {
        const seen = app.token_pass_check.lookup.wakeCount();
        if (try Runtime(ClosedFirstStartFakeApp).collect(&app)) {
            answered = true;
            break;
        }
        try app.token_pass_check.lookup.awaitFinish(seen, 100);
    }
    try std.testing.expect(answered);
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);

    // The old check ends; the loop frees it and takes nothing from it.
    stop_holding.store(1, .release);
    old_task.done.waitUncancelable(io_mod.getIo());
    input_loop_guard.enter();
    const collected = Runtime(ClosedFirstStartFakeApp).collect(&app);
    input_loop_guard.leave();
    try std.testing.expect(!try collected);
    try std.testing.expect(app.token_pass_check.lookup.retired == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expectEqual(@as(usize, 1), app.model_cache.observed);
    try std.testing.expect(app.token_pass_check.answer == .has_pass);
}

test "token pass check: a credits answer from team preparation retires the running check on the input loop without waiting" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    const HeldCredits = @import("../gateway/credits_lookup_testing.zig").HeldCredits;
    const input_loop_guard = @import("../shared/input_loop_guard.zig");
    var home: TempHome = undefined;
    try home.install(alloc);
    defer home.deinit(alloc);
    // The old team's check answers only once released, however it is cancelled.
    var old_team: HeldCredits = .{ .ignores_cancel = true, .has_pass = false };
    var app: ClosedFirstStartFakeApp = .{
        .selected_provider = .codex,
        .model_cache = .{ .status = .unknown },
        .token_pass_check = .{},
        .auth = .{ .credential = .{ .source = .ai_gateway_api_key, .api_key = "vck_old", .gateway_team = "team_old" } },
        .gateway_credits = old_team.provider(),
    };
    defer app.token_pass_check.deinit();
    // Before the deinit, which awaits the old check, when a check fails first.
    defer old_team.release();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");
    var shown: @import("../agents/agents.zig").Agent = .{};
    try showGatewayInstance(&app, &shown);
    defer alloc.free(shown.session_persistence.session_preferences.?.model);

    Runtime(ClosedFirstStartFakeApp).start(&app);
    const old_task = app.token_pass_check.lookup.task orelse return error.TestCheckNeverStarted;
    // A failed yield only spins once more.
    while (old_team.calls.load(.seq_cst) == 0) std.Thread.yield() catch {};

    // Picking a Vercel team prepared the new team's credits answer.
    app.auth.credential = .{ .source = .ai_gateway_api_key, .api_key = "vck_new", .gateway_team = "team_new" };
    const reports = input_loop_guard.reportCountForTest();
    input_loop_guard.enter();
    const adopted = Runtime(ClosedFirstStartFakeApp).adoptPrepared(&app, .has_pass, .{}, false);
    input_loop_guard.leave();
    try adopted;
    try std.testing.expect(!old_team.released.load(.seq_cst));
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(app.token_pass_check.lookup.task == null);
    try std.testing.expect(app.token_pass_check.lookup.retired == old_task);
    try std.testing.expect(app.token_pass_check.answer == .has_pass);

    // The old check ends; the loop frees it and takes nothing from it.
    old_team.release();
    old_task.done.waitUncancelable(io_mod.getIo());
    input_loop_guard.enter();
    const collected = Runtime(ClosedFirstStartFakeApp).collect(&app);
    input_loop_guard.leave();
    try std.testing.expect(!try collected);
    try std.testing.expect(app.token_pass_check.lookup.retired == null);
    try std.testing.expectEqual(reports, input_loop_guard.reportCountForTest());
    try std.testing.expect(app.token_pass_check.answer == .has_pass);
}

test "token pass check: a closed Codex first instance traces no start model drop" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .selected_provider = .codex, .instances = .{ .first_open = false } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    try app.selected_model.appendSlice(alloc, "gpt-5.4-mini");

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);
    try Runtime(ClosedFirstStartFakeApp).applyStartModel(&app);
    const trace = try capture.finish(alloc);
    defer alloc.free(trace);

    try std.testing.expect(std.mem.find(u8, trace, "start model dropped") == null);
}

test "token pass check: a closed AI Gateway first instance with a Codex instance on show takes no Token Pass answer" {
    const alloc = std.testing.allocator;
    var app: ClosedFirstStartFakeApp = .{ .instances = .{ .first_open = false }, .model_cache = .{ .status = .unknown } };
    defer app.token_pass_check.deinit();
    defer app.selected_model.deinit(alloc);
    var shown: @import("../agents/agents.zig").Agent = .{};
    shown.session_persistence.session_preferences = .{
        .provider = .codex,
        .model = try alloc.dupe(u8, "gpt-5.4-mini"),
        .effort = .auto,
        .fast_mode = false,
    };
    defer alloc.free(shown.session_persistence.session_preferences.?.model);
    app.screen_owner = &shown;

    try Runtime(ClosedFirstStartFakeApp).adoptPrepared(&app, .has_pass, .{}, false);

    try std.testing.expectEqual(@as(usize, 0), app.model_cache.observed);
    try std.testing.expectEqual(token_pass.Status.unknown, app.model_cache.status);
}

test "token pass runtime: record does not block the TUI thread on a held lock and keeps two quick saves for different teams" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const team_a = name(alloc, .ai_gateway_api_key, "vck_example_tui_team_a", null, null).?.saved_as.?;
    const team_b = name(alloc, .ai_gateway_api_key, "vck_example_tui_team_b", null, null).?.saved_as.?;
    // Seed `.fx` so we can hold `token-pass.lock` before `recordWithHome`.
    try token_pass_memory.save(alloc, home, &team_a, .no_pass);
    var parent = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }) };
    defer parent.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&parent, ".fx");
    defer fx_dir.close();

    const FakeTuiApp = struct {
        alloc: Allocator = std.testing.allocator,
        token_pass_check: State = .{},
        model_cache: struct {
            observed: usize = 0,
            pub fn observeTokenPassAnswer(self: *@This(), _: token_pass.Answer, _: []const u8) void {
                self.observed += 1;
            }
        } = .{},
    };

    var app: FakeTuiApp = .{};
    defer app.token_pass_check.deinit();

    var held = try io_mod.acquireTimedAdvisoryLock(&fx_dir, "token-pass.lock", 0);
    var released = false;
    defer if (!released) held.release();

    const sleeps = io_mod.lockSleeps();
    const started_ms = io_mod.awakeMilliTimestamp();

    // Two quick saves for two different teams while `token-pass.lock` is held:
    // the TUI thread returns immediately instead of stalling for 2 s.
    app.token_pass_check.saved_as = team_a;
    app.token_pass_check.answer = null;
    _ = Runtime(FakeTuiApp).recordWithHome(&app, .has_pass, "credits_check", home, false);

    app.token_pass_check.saved_as = team_b;
    app.token_pass_check.answer = null;
    _ = Runtime(FakeTuiApp).recordWithHome(&app, .no_pass, "credits_check", home, false);

    const elapsed_ms = io_mod.awakeMilliTimestamp() - started_ms;
    try std.testing.expect(elapsed_ms < 100);
    try std.testing.expectEqual(@as(usize, 2), app.model_cache.observed);

    // Wait until the background task is actively contending on `token-pass.lock`.
    try std.testing.expect(io_mod.lockSleptSince(sleeps, 5_000));

    held.release();
    released = true;
    app.token_pass_check.flushSavesForTest();

    // Both teams' answers survived in order.
    try std.testing.expectEqual(token_pass.Answer.has_pass, token_pass_memory.load(alloc, home, &team_a).?);
    try std.testing.expectEqual(token_pass.Answer.no_pass, token_pass_memory.load(alloc, home, &team_b).?);
}

test "token pass runtime: repeated answer defers check answered trace until pending save finishes" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(home);

    const team = name(alloc, .ai_gateway_api_key, "vck_example_repeat_trace", null, null).?.saved_as.?;
    try token_pass_memory.save(alloc, home, &team, .no_pass);
    var parent = io_mod.VerifiedDir{ .dir = try std.Io.Dir.openDirAbsolute(io_mod.getIo(), home, .{ .iterate = true }) };
    defer parent.close();
    var fx_dir = try io_mod.openOrCreateVerifiedPrivateDir(&parent, ".fx");
    defer fx_dir.close();

    const FakeTuiApp = struct {
        alloc: Allocator = std.testing.allocator,
        token_pass_check: State = .{},
        model_cache: struct {
            pub fn observeTokenPassAnswer(_: *@This(), _: token_pass.Answer, _: []const u8) void {}
        } = .{},
    };

    var app: FakeTuiApp = .{};
    defer app.token_pass_check.deinit();
    app.token_pass_check.saved_as = team;

    var capture = try TokenPassTrace.start(alloc);
    defer capture.deinit(alloc);

    var held = try io_mod.acquireTimedAdvisoryLock(&fx_dir, "token-pass.lock", 0);
    var released = false;
    defer if (!released) held.release();

    const sleeps = io_mod.lockSleeps();
    // First source (e.g. catalog marks) records `.has_pass` and queues the save.
    try std.testing.expect(!Runtime(FakeTuiApp).recordWithHome(&app, .has_pass, token_pass_team.catalog_source, home, false));
    try std.testing.expect(io_mod.lockSleptSince(sleeps, 5_000));

    // Credits `collect()` then reports the same `.has_pass` while that save is
    // still waiting on `token-pass.lock`: it must defer `check answered` until
    // the file actually holds `.has_pass`.
    try std.testing.expect(Runtime(FakeTuiApp).recordWithHome(&app, .has_pass, "credits_check", home, true));
    try std.testing.expectEqual(token_pass.Answer.no_pass, token_pass_memory.load(alloc, home, &team).?);

    held.release();
    released = true;
    app.token_pass_check.flushSavesForTest();

    const trace = try capture.finish(alloc);
    defer alloc.free(trace);
    try std.testing.expectEqual(token_pass.Answer.has_pass, token_pass_memory.load(alloc, home, &team).?);
    try std.testing.expect(std.mem.find(u8, trace, "check answered answer=has_pass") != null);
}
