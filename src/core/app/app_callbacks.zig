const std = @import("std");
const builtin = @import("builtin");
const agents = @import("../agents/agents.zig");
const session_sink = @import("../session/session_sink.zig");
const session_callbacks = @import("../agent/runtime/session_callbacks.zig");
const app_agents_runtime = @import("app_agents_runtime.zig");
const composer_menu = @import("composer_menu.zig");
const testing_allocator = @import("../shared/testing_allocator.zig");
const config_runtime = @import("../config/config_runtime.zig");
const configured_provider = @import("../config/configured_provider.zig");
const profile_paths = @import("../shared/profile_paths.zig");
const agent_runtime = @import("../agent/agent_runtime.zig");
const tool_mcp_runtime = @import("../tooling/tool_mcp_runtime.zig");
const agent_stream_provider = @import("../agent/stream_provider.zig");
const command_admission = @import("../permissions/command_admission.zig");
const permission_auto_classifier = @import("../permissions/auto_classifier.zig");
const auth_runtime = @import("../auth/auth_runtime.zig");
const credentials = @import("../auth/credentials.zig");
const secret = @import("../auth/secret.zig");
const model_capabilities = @import("../config/model_capabilities.zig");
const model_catalog = @import("../gateway/model_catalog.zig");
const input_completion_runtime = @import("input_completion_runtime.zig");
const app_permission_runtime = @import("app_permission_runtime.zig");
const provider_picker_runtime = @import("provider_picker_runtime.zig");
const provider_runtime = @import("provider_runtime.zig");
const core_input_runtime = @import("../input/runtime.zig");
const app_worker_runtime = @import("app_worker_runtime.zig");
const turn_capture = @import("../workspace/turn_capture.zig");
const app_session_runtime = @import("app_session_runtime.zig");
const session_persistence = @import("../session/session_persistence.zig");
const runtime_profile = @import("../hosts/runtime_profile.zig");
const change_tracker_mod = @import("../workspace/change_tracker.zig");
const debug_trace = @import("../shared/debug_trace.zig");
const diagnostics = @import("../workspace/diagnostics.zig");
const diff_mod = @import("../output/diff.zig");
const file_mutation = @import("../tooling/file_mutation.zig");
const command_output_content = @import("../tooling/command_output_content.zig");
const tool_admission = @import("../tooling/tool_admission.zig");
const tool_presentation = @import("../tooling/tool_presentation.zig");
const gateway_error_format = @import("../shared/gateway_error_format.zig");
const login_flow = @import("../auth/login_flow.zig");
const billing_signal = @import("../billing_signal/billing_signal.zig");
const model_provider = @import("../config/model_provider.zig");
const execution_memory = @import("../agent/execution_memory.zig");
const io_mod = @import("../shared/io.zig");
const session_runtime = @import("../session/session.zig");
const subagent_tool_host = @import("../subagent/tool_host.zig");
const subagent_model_contract = @import("../subagent/model_contract.zig");
const types = @import("../shared/types.zig");
const worker_runtime = @import("../agent/worker_runtime.zig");
const assistant_presentation = @import("../agent/assistant_presentation.zig");
const activity_runtime = @import("../output/activity_runtime.zig");
const compaction_activity = @import("../output/compaction_activity.zig");
const activity_status = @import("../output/activity_status.zig");
const assistant_pacer = @import("../../ui/assistant/pacer.zig");
const ui_render = @import("../../ui/render.zig");
const render_request = @import("../../ui/render_request.zig");
const transcript_runtime = @import("../../ui/transcript/runtime.zig");

const Allocator = std.mem.Allocator;
const ChatMessage = types.ChatMessage;
const HistoryTurn = types.HistoryTurn;
const PermissionGrant = types.PermissionGrant;
const PermissionMode = types.PermissionMode;
const ToolCall = types.ToolCall;
const ToolExecutionResult = agent_runtime.ToolExecutionResult;
const WorkerEvent = worker_runtime.WorkerEvent;

const reset_style = ui_render.reset_style;

fn preparedDiffPayload(
    alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return preparedDiffPayloadWithFullAllocator(alloc, alloc, handoff);
}

fn preparedDiffPayloadWithFullAllocator(
    alloc: Allocator,
    full_alloc: Allocator,
    handoff: file_mutation.CommittedFileHandoff,
) !diff_mod.DiffEntryPayload {
    return diff_mod.formatFileChangePayload(
        alloc,
        full_alloc,
        handoff.preview,
        handoff.tracker.previous_content,
        if (handoff.full_view) |snapshot| .{
            .after_content = snapshot.after_content,
            .lifecycle_id = snapshot.lifecycle_id,
        } else null,
        .{
            .added_fg = ui_render.diff_added_style,
            .removed_fg = ui_render.diff_removed_style,
            .context_fg = ui_render.dim_style,
            .added_marker_fg = ui_render.diff_added_marker_style,
            .removed_marker_fg = ui_render.diff_removed_marker_style,
            .added_word = ui_render.diff_added_word_style,
            .removed_word = ui_render.diff_removed_word_style,
            .reset = ui_render.reset_style,
        },
    );
}

const credits_retry: types.QuestionOption = .{ .label = "I added credits, retry", .description = "Send the request again." };
const credits_switch_model: types.QuestionOption = .{ .label = "Switch to another model", .description = "Open the model picker with your message back in the composer." };
/// Shared by the out-of-credits and daily-limit pickers.
const switch_provider: types.QuestionOption = .{ .label = "Switch provider", .description = "Open /provider. Your message comes back after a switch." };
const credits_cancel: types.QuestionOption = .{ .label = "Cancel this turn", .description = "Stop this request." };

const out_of_credits_options = [_]types.QuestionOption{ credits_retry, credits_switch_model, switch_provider, credits_cancel };

/// A subagent's wait continues on its own pick, and no provider switch ends
/// it (`app_auth_runtime.zig` requestWaitsForAnswer), so its picker leaves
/// out "Switch provider".
const subagent_out_of_credits_options = [_]types.QuestionOption{ credits_retry, credits_switch_model, credits_cancel };

fn outOfCreditsOptions(subagent: bool) []const types.QuestionOption {
    return if (subagent) &subagent_out_of_credits_options else &out_of_credits_options;
}

test "a subagent's out-of-credits picker offers no provider switch" {
    for (outOfCreditsOptions(true)) |option| {
        try std.testing.expect(!std.mem.eql(u8, option.label, "Switch provider"));
    }
    try std.testing.expectEqual(@as(usize, 3), outOfCreditsOptions(true).len);
    try std.testing.expectEqualStrings("Switch provider", outOfCreditsOptions(false)[2].label);
}

const daily_limit_switch_model: types.QuestionOption = .{
    .label = "Switch to another model",
    .description = "Open the model picker with your message back in the composer.",
};
const daily_limit_api_key: types.QuestionOption = .{
    .label = "Use a Gemini API key",
    .description = "Enter a Gemini API key in /provider google api-key with your message kept in the composer.",
};
const daily_limit_cancel: types.QuestionOption = .{ .label = "Cancel this turn", .description = "Stop this request." };

/// The Google AI Ultra plan's monthly allowance covers every Gemini model, so
/// its picker offers a Gemini API key, not another model. Another provider
/// works on either route; a subagent's picker leaves it out, as for credits.
const plan_daily_limit_options = [_]types.QuestionOption{ daily_limit_api_key, switch_provider, daily_limit_cancel };
const key_daily_limit_options = [_]types.QuestionOption{ daily_limit_switch_model, switch_provider, daily_limit_cancel };
const subagent_plan_daily_limit_options = [_]types.QuestionOption{ daily_limit_api_key, daily_limit_cancel };
const subagent_key_daily_limit_options = [_]types.QuestionOption{ daily_limit_switch_model, daily_limit_cancel };

fn dailyLimitOptions(on_google_plan: bool, subagent: bool) []const types.QuestionOption {
    if (on_google_plan) return if (subagent) &subagent_plan_daily_limit_options else &plan_daily_limit_options;
    return if (subagent) &subagent_key_daily_limit_options else &key_daily_limit_options;
}

/// The daily-limit picker's question. A limit that resets by itself says
/// when fx sends again on its own; one that waits for the person, as a
/// Gemini daily limit does, keeps its words. The caller owns the text.
fn dailyLimitQuestion(alloc: Allocator, ask: agent_runtime.DailyLimitAsk) ![]u8 {
    if (ask.on_google_plan) return alloc.dupe(u8, "Monthly Google AI Ultra plan allowance used up. What should fx do?");
    const heals_in_ms = ask.heals_in_ms orelse {
        if (ask.model.len > 0) return alloc.print("Daily limit reached for {s}. What should fx do?", .{ask.model});
        return alloc.dupe(u8, "Daily limit reached. What should fx do?");
    };
    var when_buf: [32]u8 = undefined;
    const when = waitWords(&when_buf, heals_in_ms);
    const for_model: []const u8 = if (ask.model.len > 0) " for " else "";
    if (ask.reset_named) {
        return alloc.print("Usage limit reached{s}{s} · resets in {s}. fx continues by itself then. What should fx do now?", .{ for_model, ask.model, when });
    }
    return alloc.print("Usage limit reached{s}{s}. fx tries again by itself in {s}. What should fx do now?", .{ for_model, ask.model, when });
}

/// The switches a used-up budget's picker offers: only those the person
/// has, since each changes who pays.
const BudgetSwitches = struct {
    /// The Vercel sign-in lists another team.
    other_team: bool = false,
    /// Connected kinds the chat can switch to, in the picker's order.
    kinds: [budget_kinds.len]bool = @splat(false),
};

const budget_switch_team: types.QuestionOption = .{
    .label = "Switch team",
    .description = "Use another of your Vercel teams for this chat. That team pays.",
};

const BudgetKind = struct { provider: model_provider.ProviderId, option: types.QuestionOption };

const budget_kinds = [_]BudgetKind{
    .{ .provider = .codex, .option = .{ .label = "Switch to Codex", .description = "Your ChatGPT subscription pays for this chat." } },
    .{ .provider = .grok, .option = .{ .label = "Switch to Grok", .description = "Your Grok subscription pays for this chat." } },
    .{ .provider = .google, .option = .{ .label = "Switch to Google", .description = "Your Google plan or Gemini API key pays for this chat." } },
};

/// The picker's rows for `switches`, written into `buf`; Cancel is always last.
fn budgetOptions(buf: *[budget_kinds.len + 2]types.QuestionOption, switches: BudgetSwitches) []const types.QuestionOption {
    var count: usize = 0;
    if (switches.other_team) {
        buf[count] = budget_switch_team;
        count += 1;
    }
    for (budget_kinds, switches.kinds) |kind, present| {
        if (!present) continue;
        buf[count] = kind.option;
        count += 1;
    }
    buf[count] = credits_cancel;
    count += 1;
    return buf[0..count];
}

/// The used-up budget picker's choice for `label`; a label the picker did
/// not offer, or Esc, cancels.
fn budgetChoice(label: []const u8) agent_runtime.BudgetChoice {
    if (std.mem.eql(u8, label, budget_switch_team.label)) return .switch_team;
    for (budget_kinds) |kind| {
        if (std.mem.eql(u8, label, kind.option.label)) return .{ .switch_to = kind.provider };
    }
    return .cancel;
}

fn budgetQuestion(alloc: Allocator, ask: agent_runtime.BudgetAsk) ![]u8 {
    var every_buf: [32]u8 = undefined;
    return alloc.print("Your AI Gateway {s} is used up. fx tries again by itself every {s}. What should fx do now?", .{ ask.budget_words, pollWords(&every_buf, ask.poll_ms) });
}

/// `5 minutes`, `1 minute`, or `2 seconds`: how often a used-up budget's
/// wait sends again.
fn pollWords(buf: []u8, ms: u64) []const u8 {
    const minutes = ms / std.time.ms_per_min;
    if (minutes == 1) return "1 minute";
    if (minutes > 1) return std.mem.print(buf, "{d} minutes", .{minutes}) catch "few minutes";
    const seconds = @max(ms / std.time.ms_per_s, 1);
    if (seconds == 1) return "1 second";
    return std.mem.print(buf, "{d} seconds", .{seconds}) catch "few seconds";
}

test "a used-up budget's picker offers only the switches the person has, and says how often fx tries" {
    var buf: [budget_kinds.len + 2]types.QuestionOption = undefined;
    const bare = budgetOptions(&buf, .{});
    try std.testing.expectEqual(@as(usize, 1), bare.len);
    try std.testing.expectEqualStrings("Cancel this turn", bare[0].label);
    const full = budgetOptions(&buf, .{ .other_team = true, .kinds = .{ true, false, true } });
    try std.testing.expectEqual(@as(usize, 4), full.len);
    try std.testing.expectEqualStrings("Switch team", full[0].label);
    try std.testing.expectEqualStrings("Switch to Codex", full[1].label);
    try std.testing.expectEqualStrings("Switch to Google", full[2].label);
    try std.testing.expectEqualStrings("Cancel this turn", full[3].label);
    try std.testing.expectEqual(agent_runtime.BudgetChoice.switch_team, budgetChoice("Switch team"));
    try std.testing.expect(budgetChoice("Switch to Grok").switch_to.eql(.grok));
    try std.testing.expectEqual(agent_runtime.BudgetChoice.cancel, budgetChoice("Other words"));
    const alloc = std.testing.allocator;
    const question = try budgetQuestion(alloc, .{ .budget_words = "user budget", .poll_ms = 5 * std.time.ms_per_min });
    defer alloc.free(question);
    try std.testing.expectEqualStrings("Your AI Gateway user budget is used up. fx tries again by itself every 5 minutes. What should fx do now?", question);
    var words_buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("2 seconds", pollWords(&words_buf, 2_000));
    try std.testing.expectEqualStrings("1 minute", pollWords(&words_buf, 60_000));
}

/// `2 h`, `2 h 15 min`, `15 min`, or `under a minute`, as the usage limit's
/// status line says it.
fn waitWords(buf: []u8, ms: u64) []const u8 {
    const minutes_total = ms / std.time.ms_per_min;
    if (minutes_total == 0) return "under a minute";
    const hours = minutes_total / 60;
    const minutes = minutes_total % 60;
    if (hours > 0 and minutes > 0) return std.mem.print(buf, "{d} h {d} min", .{ hours, minutes }) catch "a while";
    if (hours > 0) return std.mem.print(buf, "{d} h", .{hours}) catch "a while";
    return std.mem.print(buf, "{d} min", .{minutes}) catch "a while";
}

test "the daily-limit question says when a limit that heals sends again, and keeps Gemini's words" {
    const alloc = std.testing.allocator;
    const Case = struct { ask: agent_runtime.DailyLimitAsk, want: []const u8 };
    const cases = [_]Case{
        .{ .ask = .{ .model = "gpt-5.6-sol", .heals_in_ms = 2 * std.time.ms_per_hour, .reset_named = true }, .want = "Usage limit reached for gpt-5.6-sol · resets in 2 h. fx continues by itself then. What should fx do now?" },
        .{ .ask = .{ .model = "grok-4.6", .heals_in_ms = 5 * std.time.ms_per_min }, .want = "Usage limit reached for grok-4.6. fx tries again by itself in 5 min. What should fx do now?" },
        .{ .ask = .{ .model = "gpt-5.6-sol", .heals_in_ms = 6_000, .reset_named = true }, .want = "Usage limit reached for gpt-5.6-sol · resets in under a minute. fx continues by itself then. What should fx do now?" },
        .{ .ask = .{ .model = "gemini-4-hydrogen" }, .want = "Daily limit reached for gemini-4-hydrogen. What should fx do?" },
        .{ .ask = .{ .model = "", .on_google_plan = true }, .want = "Monthly Google AI Ultra plan allowance used up. What should fx do?" },
    };
    for (cases) |case| {
        const got = try dailyLimitQuestion(alloc, case.ask);
        defer alloc.free(got);
        try std.testing.expectEqualStrings(case.want, got);
    }
}

/// The daily-limit picker's choice for `label`, the option picked; a label
/// the picker did not offer, or Esc, cancels.
fn dailyLimitChoice(on_google_plan: bool, subagent: bool, label: []const u8) agent_runtime.DailyLimitChoice {
    for (dailyLimitOptions(on_google_plan, subagent)) |option| {
        if (!std.mem.eql(u8, option.label, label)) continue;
        if (std.mem.eql(u8, label, daily_limit_switch_model.label)) return .switch_model;
        if (std.mem.eql(u8, label, daily_limit_api_key.label)) return .use_api_key;
        if (std.mem.eql(u8, label, switch_provider.label)) return .switch_provider;
    }
    return .cancel;
}

test "the daily-limit picker offers another provider to the main conversation only" {
    const Case = struct { plan: bool, subagent: bool, labels: []const []const u8 };
    const cases = [_]Case{
        .{ .plan = true, .subagent = false, .labels = &.{ "Use a Gemini API key", "Switch provider", "Cancel this turn" } },
        .{ .plan = false, .subagent = false, .labels = &.{ "Switch to another model", "Switch provider", "Cancel this turn" } },
        .{ .plan = true, .subagent = true, .labels = &.{ "Use a Gemini API key", "Cancel this turn" } },
        .{ .plan = false, .subagent = true, .labels = &.{ "Switch to another model", "Cancel this turn" } },
    };
    for (cases) |case| {
        const options = dailyLimitOptions(case.plan, case.subagent);
        try std.testing.expectEqual(case.labels.len, options.len);
        for (case.labels, options) |label, option| try std.testing.expectEqualStrings(label, option.label);
    }
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.switch_provider, dailyLimitChoice(true, false, "Switch provider"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.switch_provider, dailyLimitChoice(false, false, "Switch provider"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.cancel, dailyLimitChoice(true, true, "Switch provider"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.cancel, dailyLimitChoice(true, false, "Switch to another model"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.cancel, dailyLimitChoice(false, false, "Use a Gemini API key"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.use_api_key, dailyLimitChoice(true, false, "Use a Gemini API key"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.switch_model, dailyLimitChoice(false, true, "Switch to another model"));
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.cancel, dailyLimitChoice(true, false, ""));
}

/// The start of the "Retry all affected (N)" row's label.
const retry_all_prefix = "Retry all affected";

/// The words of "Retry all affected (N)" and its description.
const RetryAllText = struct {
    label: [48]u8 = undefined,
    description: [128]u8 = undefined,
};

/// The out-of-credits rows. When two or more requests wait on the billing
/// key, in every fx window, "Retry all affected (N)" follows the retry,
/// and the retry names this request.
fn outOfCreditsRows(
    buf: *[out_of_credits_options.len + 1]types.QuestionOption,
    text: *RetryAllText,
    subagent: bool,
    affected: usize,
) []const types.QuestionOption {
    const base = outOfCreditsOptions(subagent);
    if (affected < 2) return base;
    const label = std.mem.print(&text.label, "{s} ({d})", .{ retry_all_prefix, affected }) catch return base;
    const description = std.mem.print(&text.description, "I added credits. Send the {d} requests that wait on this login and team again, one time each.", .{affected}) catch return base;
    buf[0] = .{ .label = credits_retry.label, .description = "Send this request again." };
    buf[1] = .{ .label = label, .description = description };
    @memcpy(buf[2 .. base.len + 1], base[1..]);
    return buf[0 .. base.len + 1];
}

test "Retry all affected shows after the retry only when two or more requests wait" {
    var buf: [out_of_credits_options.len + 1]types.QuestionOption = undefined;
    var text: RetryAllText = .{};
    try std.testing.expectEqual(@as(usize, 4), outOfCreditsRows(&buf, &text, false, 1).len);
    const rows = outOfCreditsRows(&buf, &text, false, 3);
    try std.testing.expectEqual(@as(usize, 5), rows.len);
    try std.testing.expectEqualStrings("I added credits, retry", rows[0].label);
    try std.testing.expectEqualStrings("Send this request again.", rows[0].description.?);
    try std.testing.expectEqualStrings("Retry all affected (3)", rows[1].label);
    try std.testing.expectEqualStrings("I added credits. Send the 3 requests that wait on this login and team again, one time each.", rows[1].description.?);
    try std.testing.expectEqualStrings("Switch to another model", rows[2].label);
    try std.testing.expectEqualStrings("Cancel this turn", rows[4].label);
    const subagent_rows = outOfCreditsRows(&buf, &text, true, 2);
    try std.testing.expectEqual(@as(usize, 4), subagent_rows.len);
    try std.testing.expectEqualStrings("Retry all affected (2)", subagent_rows[1].label);
}

/// The out-of-credits picker's choice for `label`, the option picked; a
/// label the picker did not offer, or Esc, cancels. Only a retry, or a
/// retry of all, goes on with the turn, so only it marks `worker`'s work
/// for Herdr.
fn outOfCreditsChoice(worker: anytype, subagent: bool, label: []const u8) agent_runtime.OutOfCreditsChoice {
    if (std.mem.startsWith(u8, label, retry_all_prefix)) {
        worker.markBeganWork();
        return .retry_all;
    }
    for (outOfCreditsOptions(subagent)) |option| {
        if (!std.mem.eql(u8, option.label, label)) continue;
        if (std.mem.eql(u8, label, credits_retry.label)) {
            worker.markBeganWork();
            return .retry;
        }
        if (std.mem.eql(u8, label, credits_switch_model.label)) return .switch_model;
        if (std.mem.eql(u8, label, switch_provider.label)) return .switch_provider;
    }
    return .cancel;
}

test "only the out-of-credits retry marks the turn as working" {
    const alloc = std.testing.allocator;
    // The user's answer to the picker marks nothing by itself (the worker's
    // test "a turn's start, an accepted answer or approval, and a continued
    // request mark began work until it is taken"); the choice does.
    const expected = [_]agent_runtime.OutOfCreditsChoice{ .retry, .switch_model, .switch_provider, .cancel };
    for (out_of_credits_options, expected) |option, choice| {
        var worker = worker_runtime.WorkerRuntime{};
        defer worker.deinit(alloc);
        try std.testing.expectEqual(choice, outOfCreditsChoice(&worker, false, option.label));
        try std.testing.expectEqual(choice == .retry, worker.takeBeganWork());
    }
    // Esc on the picker answers nothing, which cancels.
    var worker = worker_runtime.WorkerRuntime{};
    defer worker.deinit(alloc);
    try std.testing.expectEqual(agent_runtime.OutOfCreditsChoice.cancel, outOfCreditsChoice(&worker, false, ""));
    try std.testing.expect(!worker.takeBeganWork());
    // A label the picker did not offer cancels too: a subagent's picker
    // has no provider switch, as the daily-limit picker reads its own.
    try std.testing.expectEqual(agent_runtime.OutOfCreditsChoice.cancel, outOfCreditsChoice(&worker, true, "Switch provider"));
    try std.testing.expectEqual(agent_runtime.OutOfCreditsChoice.switch_model, outOfCreditsChoice(&worker, true, "Switch to another model"));
}

test "prepared preview formatter preserves context and informative elision" {
    const preview: diff_mod.FileChangePreview = .{
        .path = "note.txt",
        .lines = &.{
            .{
                .op = .context,
                .old_line = 1,
                .new_line = 1,
                .text = "alpha",
            },
            .{
                .op = .deletion,
                .old_line = 2,
                .text = "before",
            },
            .{
                .op = .addition,
                .new_line = 2,
                .text = "after",
            },
            .{
                .op = .elision,
                .text = "⋯ +2 -1 omitted",
            },
        },
        .additions = 3,
        .deletions = 2,
        .truncated = true,
    };
    const formatted = try diff_mod.formatFileChangePreview(
        std.testing.allocator,
        preview,
        .{
            .added_fg = "",
            .removed_fg = "",
            .context_fg = "",
            .reset = "",
        },
    );
    defer std.testing.allocator.free(formatted);

    try std.testing.expect(std.mem.find(u8, formatted, "alpha") != null);
    try std.testing.expect(
        std.mem.find(u8, formatted, "⋯ +2 -1 omitted") != null,
    );
}

test "prepared diff payload keeps compact elision and retains the complete approved review" {
    const alloc = std.testing.allocator;
    var after: std.ArrayList(u8) = .empty;
    defer after.deinit(alloc);
    for (1..121) |line_number| {
        var line: [32]u8 = undefined;
        try after.appendSlice(
            alloc,
            try std.mem.print(&line, "full-review-{d:0>3}\n", .{line_number}),
        );
    }

    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .addition, .new_line = 1, .text = "full-review-001" },
        .{ .op = .elision, .text = "⋯ +118 omitted" },
        .{ .op = .addition, .new_line = 120, .text = "full-review-120" },
    };
    const handoff = file_mutation.CommittedFileHandoff.init(
        .{
            .path = "full-review.txt",
            .lines = &preview_lines,
            .additions = 120,
            .deletions = 0,
            .truncated = true,
        },
        .{
            .kind = .write,
            .raw_path = "/tmp/full-review.txt",
            .previous_content = null,
            .committed_at_ms = 0,
        },
    );
    var enriched_handoff = handoff;
    enriched_handoff.full_view = .{
        .after_content = after.items,
        .lifecycle_id = .{ .turn_id = 39, .call_id = "full-review" },
    };

    const payload = try preparedDiffPayload(alloc, enriched_handoff);
    defer diff_mod.freeDiffEntryPayload(alloc, payload);

    try std.testing.expect(std.mem.find(u8, payload.preview, "⋯ +118 omitted") != null);
    const full = payload.full orelse return error.TestExpectedFullDiff;
    try std.testing.expect(std.mem.find(u8, full.content, "full-review-001") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "full-review-120") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "⋯ +118 omitted") == null);
}

test "prepared diff payload keeps compact output when full formatting is unavailable" {
    const handoff = testCommittedFileHandoff();
    var enriched_handoff = handoff;
    enriched_handoff.full_view = .{
        .after_content = "after\n",
        .lifecycle_id = .{ .turn_id = 40, .call_id = "full-format-fallback" },
    };
    var failing = std.testing.FailingAllocator.init(
        testing_allocator.no_resize,
        .{ .fail_index = 0 },
    );

    const payload = try preparedDiffPayloadWithFullAllocator(
        std.testing.allocator,
        failing.allocator(),
        enriched_handoff,
    );
    defer diff_mod.freeDiffEntryPayload(std.testing.allocator, payload);

    try std.testing.expect(payload.full == null);
    try std.testing.expect(std.mem.find(u8, payload.preview, "after") != null);
}

test "full diff formatter renders unchanged review elisions" {
    const before =
        "same-01\n" ++
        "same-02\n" ++
        "same-03\n" ++
        "same-04\n" ++
        "same-05\n" ++
        "same-06\n" ++
        "same-07\n" ++
        "same-08\n" ++
        "same-09\n" ++
        "same-10\n" ++
        "old\n";
    const after =
        "same-01\n" ++
        "same-02\n" ++
        "same-03\n" ++
        "same-04\n" ++
        "same-05\n" ++
        "same-06\n" ++
        "same-07\n" ++
        "same-08\n" ++
        "same-09\n" ++
        "same-10\n" ++
        "new\n";
    const preview_lines = [_]diff_mod.PreviewLine{
        .{ .op = .deletion, .old_line = 11, .text = "old" },
        .{ .op = .addition, .new_line = 11, .text = "new" },
    };
    var handoff = file_mutation.CommittedFileHandoff.init(
        .{
            .path = "elision.txt",
            .lines = &preview_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
        },
        .{
            .kind = .edit,
            .raw_path = "/tmp/elision.txt",
            .previous_content = before,
            .committed_at_ms = 0,
        },
    );
    handoff.full_view = .{
        .after_content = after,
        .lifecycle_id = .{ .turn_id = 41, .call_id = "context-elision" },
    };

    const snapshot = handoff.full_view orelse return error.TestExpectedFullDiff;
    const full = (try diff_mod.formatFileChangeFullDiff(
        std.testing.allocator,
        handoff.tracker.previous_content,
        .{
            .after_content = snapshot.after_content,
            .lifecycle_id = snapshot.lifecycle_id,
        },
        .{},
    )) orelse
        return error.TestExpectedFullDiff;
    defer full.deinit(std.testing.allocator);
    try std.testing.expect(std.mem.find(u8, full.content, "5 unchanged lines ⋯") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "old") != null);
    try std.testing.expect(std.mem.find(u8, full.content, "new") != null);
}

pub fn Bindings(comptime App: type) type {
    return struct {
        const AppAgent = if (@hasField(App, "main_agent")) @FieldType(App, "main_agent") else struct {};

        /// The callbacks that save the turn's facts to the agent's session
        /// log as the runtime reaches them, as on every host.
        pub const SessionCallbacks = session_callbacks.SessionCallbacks(AppAgent, struct {
            pub fn writeMutex(agent: *AppAgent) ?*std.Io.Mutex {
                return if (comptime agents.hasAgentField(App, "session_persistence")) &agent.session_persistence.write_mutex else null;
            }

            pub fn sink(agent: *AppAgent) session_sink.SessionSink {
                if (comptime !agents.hasAgentField(App, "session_persistence")) return .none;
                return .ofLog(agent.session_persistence.v2);
            }
        });

        fn appOf(agent: *AppAgent) *App {
            return app_agents_runtime.appOf(App, agent);
        }

        pub fn finishPromptPresentation(app: *App, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
            if (presentation.save_failure) |failure| {
                app_session_runtime.Runtime(App).writeFinishedSaveFailureNotice(app, failure) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            if (presentation.summary) |summary| {
                _ = app.shell.appendTurnSummaryEntry(app.alloc, summary) catch |err| {
                    return .{ .presentation_failed = err };
                };
            }
            return .committed;
        }

        pub fn agentRuntimeDeps(app: *App, agent: *AppAgent) agent_runtime.AgentRuntimeDeps {
            var deps: agent_runtime.AgentRuntimeDeps = .{
                .ctx = @ptrCast(agent),
                .agent_stream_provider = if (comptime @hasDecl(App, "agentStreamProvider"))
                    app.agentStreamProvider(agent)
                else
                    agent_stream_provider.unavailable_provider,
                .cooperative_transport_pulse = cooperativePulse(agent),
                .tool_registry = if (comptime @hasDecl(App, "toolRegistry")) app.toolRegistry(agent) else .{},
                .context_registry = if (comptime @hasDecl(App, "contextRegistry")) app.contextRegistry() else null,
                .context_enabled = if (comptime @hasField(App, "context_enabled")) app.context_enabled else false,
                .image_folder_rules = comptime agents.hasAgentField(App, "pending_images"),
                .snapshot_root_permission_mode = if (comptime @hasField(App, "permission_engine"))
                    agentSnapshotRootPermissionMode
                else
                    null,
                .finalize_turn = agentFinalizeTurn,
                .take_steering_boundary = if (comptime @hasDecl(@TypeOf(agent.worker), "takeSteeringBoundary")) agentTakeSteeringBoundary else null,
                .admit_model_request = if (comptime @hasDecl(@TypeOf(agent.worker), "admitModelRequest")) agentAdmitModelRequest else null,
                .deliver_model_request = if (comptime @hasDecl(@TypeOf(agent.worker), "deliverModelRequest")) agentDeliverModelRequest else null,
                .withdraw_model_request = if (comptime @hasDecl(@TypeOf(agent.worker), "withdrawModelRequest")) agentWithdrawModelRequest else null,
                .confirm_model_request = if (comptime @hasDecl(@TypeOf(agent.worker), "confirmModelRequest")) agentConfirmModelRequest else null,
                .wait_for_handoff_mail = if (comptime @hasField(App, "child_handoffs") and @hasDecl(@TypeOf(agent.worker), "waitForJoinedMail")) agentWaitForHandoffMail else null,
                .append_runtime_context = agentAppendRuntimeContext,
                .append_static_context = agentAppendStaticContext,
                .snapshot_mcp_definition = agentSnapshotMcpDefinition,
                .resolve_unselected_mcp_tool = if (comptime @hasDecl(App, "resolveUnselectedMcpTool")) agentResolveUnselectedMcpTool else null,
                .check_tool_availability = agentCheckToolAvailability,
                .validate_tool_call_texts = agentValidateToolCallTexts,
                .request_tool_permission = agentRequestToolPermission,
                .instruction_read_allowed = if (comptime @hasDecl(App, "instructionReadAllowed")) agentInstructionReadAllowed else null,
                .request_prepared_file_mutation_permission = agentRequestPreparedFileMutationPermission,
                .resolve_tool_action_display_target = if (comptime @hasDecl(App, "resolveToolActionDisplayTarget"))
                    agentResolveToolActionDisplayTarget
                else
                    null,
                .resolve_command_placement = if (comptime @hasDecl(App, "resolveCommandPlacement"))
                    agentResolveCommandPlacement
                else
                    null,
                .describe_tool_action = agentDescribeToolAction,
                .describe_tool_action_completed = agentDescribeToolActionCompleted,
                .describe_tool_action_denied = agentDescribeToolActionDenied,
                .subagent_status_renderer = subagentStatusRenderer(agent),
                .permission_target_for_call = agentPermissionTargetForCall,
                .mcp_permission_for_call = if (comptime @hasDecl(App, "mcpPermissionForCallWithAdvertised")) agentMcpPermissionForCall else null,
                .execute_tool_call = agentExecuteToolCall,
                .publish_committed_file_handoff = agentPublishCommittedFileHandoff,
                .propagate_history_turn = agentPropagateHistoryTurn,
                .commit_context_compaction = .{ .commit = agentCommitContextCompaction },
                .compaction_activity = if (comptime @hasDecl(@TypeOf(agent.worker), "beginCompactionActivity")) .{
                    .begin = beginCompactionActivity,
                    .running = runCompactionActivity,
                    .settle = settleCompactionActivity,
                    .written = if (comptime @hasDecl(@TypeOf(agent.worker), "writtenCompactionActivity")) writtenCompactionActivity else null,
                    .asked = if (comptime @hasDecl(@TypeOf(agent.worker), "askedCompactionActivity")) askedCompactionActivity else null,
                } else null,
                .append_turn_piece = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null)
                        SessionCallbacks.turnProgress
                    else if (comptime runtime_profile.allows(App, .js_host_sessions))
                        agentSaveJsHostTurnPiece
                    else
                        null
                else
                    null,
                .record_usage = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) SessionCallbacks.replyUsage else null
                else
                    null,
                .save_prompt_images = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) SessionCallbacks.promptImages else null
                else
                    null,
                .start_workspace_capture = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentStartWorkspaceCapture else null
                else
                    null,
                .reach_workspace = if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported)
                    if (agent.session_persistence.v2 != null and agent.session_persistence.workspace_capture) agentReachWorkspace else null
                else
                    null,
                .save_recovery_record = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) SessionCallbacks.requestRecord else null
                else
                    null,
                .sync_session_log = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) SessionCallbacks.syncWritten else null
                else
                    null,
                .session_log_turns = if (comptime agents.hasAgentField(App, "session_persistence"))
                    agent.session_persistence.v2 != null
                else
                    false,
                .mark_turn_yielded = if (comptime agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentMarkTurnYielded else null
                else
                    null,
                // Only a host that upgrades itself restarts, so only it holds a turn.
                .hold_for_restart = if (comptime agents.hasAgentField(App, "session_persistence") and runtime_profile.allows(App, .auto_upgrade))
                    if (agent.session_persistence.v2 != null) agentHoldForRestart else null
                else
                    null,
                .propagate_grant = agentPropagateGrant,
                .push_event = agentPushEvent,
                .push_text = agentPushText,
                .push_tool_lifecycle = agentPushToolLifecycle,
                .push_diff_block = agentPushDiffBlock,
                .push_system_notice = agentPushSystemNotice,
                .push_turn_failure_notice = agentPushTurnFailureNotice,
                .turn_failure_told = if (comptime agents.hasAgentField(App, "turn_failure_told")) &agent.turn_failure_told else null,
                .push_hook_notice = agentPushHookNotice,
                .push_interactive_notice = agentPushInteractiveNotice,
                .push_context_notice = agentPushContextNotice,
                .push_session_notice = agentPushSessionNotice,
                .push_route_recovery_status = agentPushRouteRecoveryStatus,
                .save_route_recovery_status = SessionCallbacks.routeRecoveryStatus,
                .restore_failed_prompt = agentRestoreFailedPrompt,
                .withdraw_accepted_input = if (comptime runtime_profile.allows(App, .durable_sessions) and agents.hasAgentField(App, "session_persistence"))
                    if (agent.session_persistence.v2 != null) agentWithdrawAcceptedInput else null
                else
                    null,
                .push_command_output_complete = agentPushCommandOutputComplete,
                .push_http_error = agentPushHttpError,
                .refresh_gateway_credential = if (comptime @hasField(App, "auth"))
                    refreshGatewayCredential
                else
                    null,
                .ask_out_of_credits = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerUntil"))
                    agentAskOutOfCredits
                else
                    null,
                .billing_request_worked = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerUntil"))
                    agentBillingRequestWorked
                else
                    null,
                .ask_daily_limit = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerUntil"))
                    agentAskDailyLimit
                else
                    null,
                .ask_budget = if (comptime @hasDecl(@TypeOf(agent.worker), "requestRouteRecoveryAnswerUntil"))
                    agentAskBudget
                else
                    null,
                .continue_selection = if (comptime provider_runtime.supported(App)) agentContinueSelection else null,
                .stored_sign_in_resumed = if (comptime @hasDecl(@TypeOf(agent.worker), "markBeganWork"))
                    agentStoredSignInResumed
                else
                    null,
                .available_model_capabilities = agentAvailableModelCapabilities,
                .resolve_model_capabilities = agentResolveModelCapabilities,
                .read_capabilities_for_launch_effort = if (comptime @hasDecl(App, "resolveModelCapabilitiesForLaunchEffort"))
                    agentReadCapabilitiesForLaunchEffort
                else
                    null,
                .settle_launch_effort = if (comptime @hasDecl(@TypeOf(agent.worker), "settleLaunchEffort"))
                    agentSettleLaunchEffort
                else
                    null,
                .model_catalog_failure = agentModelCatalogFailure,
                .format_tool_execution_error = agentFormatToolExecutionError,
                .record_tool_call_rejected = agentRecordToolCallRejected,
                .record_tool_call_failed = agentRecordToolCallFailed,
                .report_usage = agentReportUsage,
                .report_inner_tool_usage = agentReportInnerToolUsage,
                .diff_marker_styles = .{
                    .added = ui_render.diff_added_marker_style,
                    .removed = ui_render.diff_removed_marker_style,
                },
            };
            if (comptime @hasDecl(App, "releaseAgentTerminalLease")) {
                deps.release_agent_terminal_lease = agentReleaseTerminalLease;
            }
            if (comptime @hasDecl(App, "stopSteeringDetachedCommands")) {
                deps.turn_ends_by_explicit_cancel = agentTurnEndsByExplicitCancel;
                deps.stop_steering_detached_commands = agentStopSteeringDetachedCommands;
            }
            if (comptime @hasDecl(@TypeOf(agent.worker), "handedOff")) deps.turn_handed_off = agentTurnHandedOff;
            if (comptime @hasDecl(@TypeOf(agent.worker), "cancelQuestion")) deps.cancel_question = agentCancelQuestion;
            return deps;
        }

        fn agentReleaseTerminalLease(ctx: *anyopaque, session_id: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.releaseAgentTerminalLease(agent, session_id);
        }

        /// Main's and each subagent's turns end here. Only an explicit
        /// cancel stops what steering detached; a turn steering ended keeps
        /// its commands.
        fn agentTurnEndsByExplicitCancel(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.turnEndsByExplicitCancel(turn_id);
        }

        fn agentTurnHandedOff(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.handedOff(turn_id);
        }

        fn agentCancelQuestion(ctx: *anyopaque, turn_id: u64) types.CancelQuestion {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.cancelQuestion(turn_id);
        }

        fn agentStopSteeringDetachedCommands(ctx: *anyopaque, turn_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return appOf(agent).stopSteeringDetachedCommands(agent, turn_id);
        }

        fn refreshGatewayCredential(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            source: credentials.Source,
            mode: auth_runtime.CredentialRefreshMode,
            expected_account_id: ?[]const u8,
            rejected_token: ?[]const u8,
        ) !?agent_runtime.RefreshedGatewayCredential {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            if (mode == .if_needed and auth_runtime.requestPathCredentialVerifiedRecently(source)) {
                debug_trace.logf("auth", "credential refresh skipped source={t} reason=verified_recently", .{source});
                return null;
            }
            var refreshed = (try auth_runtime.refreshCredentialForAccount(
                app.auth.oauthTransport(),
                std.heap.c_allocator,
                source,
                mode,
                expected_account_id,
                rejected_token,
            )) orelse return null;
            var owns_refreshed = true;
            defer if (owns_refreshed) refreshed.deinit(std.heap.c_allocator);
            // This session's own sign-in saved this login before its team is
            // chosen; that sign-in continues the request with the team.
            if (comptime @hasField(@TypeOf(app.auth), "sign_in_flow")) {
                if (mode == .stored and app.auth.sign_in_flow.savedToken(refreshed.token)) {
                    debug_trace.logf("auth", "stored login skipped source={t} reason=saved_by_this_session", .{source});
                    return null;
                }
            }
            // The refreshed login must be the request's own source and account.
            // The app's selection, read under its lock, also decides when it
            // is on the same provider; a hidden agent's own provider can
            // differ from the fork on screen's (R4.8).
            const decision = app.auth.workerRefreshDecision(.{ .source = source, .account_id = expected_account_id }, refreshed);
            if (decision == .refuse) return error.CredentialAuthorityChanged;

            const worker_token = try alloc.dupe(u8, refreshed.token);
            errdefer secret.zeroAndFree(alloc, worker_token);
            // The selection is on another provider, such as the fork on
            // screen's, or there is none, such as after a sign-out there:
            // only this request sends the login, and the selection stays as
            // it is. Such a login has the request's own account and names no
            // team, so the request keeps its own team.
            if (decision == .worker_only) return .{ .token = worker_token };
            // The login matches the app's current choice, which can be a team
            // the user picked after the request started, so the request sends
            // this team from now on.
            const worker_team = if (refreshed.gatewayTeam()) |team| try alloc.dupe(u8, team) else null;
            errdefer if (worker_team) |team| alloc.free(team);
            const worker_team_label = if (refreshed.team_slug) |slug| try alloc.dupe(u8, slug) else null;
            errdefer if (worker_team_label) |label| alloc.free(label);
            const boxed = try worker_runtime.box(std.heap.c_allocator, refreshed);
            errdefer std.heap.c_allocator.destroy(boxed);
            try app_worker_runtime.Runtime(App).pushOwnedEvent(app, agent, .{ .credential_refreshed = boxed });
            owns_refreshed = false;
            return .{
                .token = worker_token,
                .gateway_team = worker_team,
                .gateway_team_label = worker_team_label,
            };
        }

        /// Resolves models for `agent`, under its own turn settings.
        pub fn modelCapabilityResolver(agent: *AppAgent) model_capabilities.Resolver {
            return .{
                .ctx = @ptrCast(agent),
                .resolve_fn = agentResolveModelCapabilities,
            };
        }

        /// Resolves a subagent's model override for the agent starting it.
        pub fn modelOverrideResolver(agent: *AppAgent) subagent_tool_host.ModelOverrideResolver {
            return .{
                .context = @ptrCast(agent),
                .resolve_fn = resolveSubagentModelOverride,
            };
        }

        pub fn semanticPresentationSink(agent: *AppAgent) agent_runtime.SemanticPresentationSink {
            return .{
                .ctx = @ptrCast(agent),
                .table = agentPushTable,
                .code_block = agentPushCodeBlock,
                .thematic_rule = agentPushThematicRule,
                .assistant_tail = agentPushAssistantTail,
                .open_line_preview = .live,
            };
        }

        pub fn pacerPausedByPrompt(app: *App, agent: *const AppAgent) bool {
            const approval = if (comptime agents.hasAgentField(App, "approval_prompt"))
                agent.approval_prompt.isActive()
            else
                false;
            const question = if (comptime agents.hasAgentField(App, "question_prompt"))
                agent.question_prompt.isActive()
            else
                false;
            // A key entry that a turn or the full transcript hides takes no
            // keys, so the turn's text goes on.
            const api_key = if (comptime @hasField(App, "auth") and @hasDecl(@TypeOf(app.auth), "apiKeyEntryActive"))
                app.auth.apiKeyEntryActive() and composer_menu.Menus(App).signInPlace(app, agent) != .hidden
            else
                false;
            return approval or question or api_key;
        }

        pub fn workerEventHandlers(agent: *AppAgent) app_worker_runtime.WorkerEventHandlers {
            return .{
                .ctx = @ptrCast(agent),
                .tool_lifecycle = worker_tool_lifecycle_presenter(agent),
                .write_user_prompt = workerBridgeWriteUserPrompt,
                .write_user_prompt_with_skill_bindings = workerBridgeWriteUserPromptWithSkillBindings,
                .append_text = workerBridgeAppendText,
                .append_table = workerBridgeAppendTable,
                .append_code_block = workerBridgeAppendCodeBlock,
                .append_thematic_rule = workerBridgeAppendThematicRule,
                .append_assistant_tail = workerBridgeAppendAssistantTail,
                .drain_assistant_text = workerBridgeDrainAssistantText,
                .hold_model_call = workerBridgeHoldModelCall,
                .open_model_picker = workerBridgeOpenModelPicker,
                .open_google_api_key_picker = workerBridgeOpenGoogleApiKeyPicker,
                .open_provider_picker = workerBridgeOpenProviderPicker,
                .open_team_switch = workerBridgeOpenTeamSwitch,
                .switch_provider_for_wait = workerBridgeSwitchProviderForWait,
                .semantic_notice = workerBridgeSemanticNotice,
                .credential_refreshed = workerBridgeCredentialRefreshed,
                .command_output = workerBridgeCommandOutput,
                .command_output_complete = workerBridgeCommandOutputComplete,
                .diff_block = workerBridgeDiffBlock,
                .context_compaction = workerBridgeContextCompaction,
                .append_history_turn = workerBridgeAppendHistoryTurn,
                .session_grant = workerBridgeSessionGrant,
                .error_text = workerBridgeErrorText,
            };
        }

        pub fn worker_tool_lifecycle_presenter(
            agent: *AppAgent,
        ) activity_runtime.LifecyclePresenter {
            return .{
                .ctx = @ptrCast(agent),
                .snapshot_fn = worker_tool_lifecycle_snapshot,
                .record_fn = worker_tool_lifecycle_record,
                .apply_fn = worker_apply_tool_lifecycle,
                .finish_batch_fn = worker_finish_tool_lifecycle_batch,
            };
        }

        fn worker_tool_lifecycle_snapshot(
            raw_ctx: *anyopaque,
        ) activity_runtime.LifecycleSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return .{
                .finalized_turn_watermark = app.shell.finalizedToolTurnWatermark(),
                .active_tool_count = app.shell.activeToolActivityCount(),
                .focused_entry_id = app.shell.focusedToolEntryId(),
                .focused_activity_kind = app.shell.focusedToolActivityKind(),
                .activity = app.shell.activityProjection(),
            };
        }

        fn worker_tool_lifecycle_record(
            raw_ctx: *anyopaque,
            id: types.ToolLifecycleId,
        ) ?activity_runtime.ToolPresentationRecord {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            return app.shell.toolActivityRecord(id);
        }

        fn worker_apply_tool_lifecycle(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
            event: types.ToolLifecycleEvent,
        ) !activity_runtime.LifecycleTransition {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            const previous_focused_entry_id = app.shell.focusedToolEntryId();
            const preserve_normal_buffer_anchor = if (comptime @hasField(App, "terminal"))
                app.terminal.alternate_screen_owner != .none
            else
                false;
            const applied_activity_kind = if (preserve_normal_buffer_anchor)
                try app.shell.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event)
            else
                try app.shell.applyToolLifecycle(alloc, event);
            if (comptime @hasField(App, "workspace_root")) switch (event) {
                .authoritative_started => |started| {
                    const workspace_root = if (comptime @hasDecl(App, "workspaceHostInfo"))
                        if (app.workspaceHostInfo()) |info| info.root() else app.workspace_root
                    else
                        app.workspace_root;
                    const sessions: ?tool_presentation.LiveSessions = if (comptime @hasField(App, "terminal_client") and agents.hasAgentField(App, "managed_executions"))
                        .{ .terminal_client = &app.terminal_client, .managed_executions = &agent.managed_executions }
                    else
                        null;
                    app.shell.nameStartedCommand(alloc, app.toolRegistry(agent), workspace_root, sessions, started);
                },
                else => {},
            };
            return .{
                .previous_focused_entry_id = previous_focused_entry_id,
                .snapshot = worker_tool_lifecycle_snapshot(raw_ctx),
                .applied_activity_kind = applied_activity_kind,
                .terminal_record = switch (event) {
                    .terminal => |terminal| app.shell.toolActivityRecord(terminal.id),
                    .provisional, .authoritative_started, .progress, .turn_finished => null,
                },
            };
        }

        fn worker_finish_tool_lifecycle_batch(
            raw_ctx: *anyopaque,
            alloc: std.mem.Allocator,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(raw_ctx));
            const app = appOf(agent);
            try app.shell.finishLifecycleBatch(alloc);
        }

        pub fn onCommandOutputChunk(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, chunk: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (agent.worker.worker_cancel_requested.load(.seq_cst)) return;
            try app_worker_runtime.Runtime(App).pushCommandOutput(app, agent, lifecycle_id, stream, chunk);
        }

        pub fn onMcpProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var label_buf: [512]u8 = undefined;
            const label = std.mem.print(
                &label_buf,
                "{s}● {s}{s}",
                .{ ui_render.bold_style, text, reset_style },
            ) catch ui_render.bold_style ++ "● MCP progress" ++ reset_style;
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = label,
            } }) catch |err| {
                debug_trace.logf("mcp", "failed to publish MCP tool progress err={s}", .{@errorName(err)});
                return;
            };
            debug_trace.logf("mcp", "queued MCP tool progress turn_id={d}", .{lifecycle_id.turn_id});
        }

        pub fn onToolProgress(ctx: *anyopaque, lifecycle_id: types.ToolLifecycleId, text: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, .{ .progress = .{
                .id = lifecycle_id,
                .text = text,
            } }) catch |err| {
                debug_trace.logf("subagent", "failed to publish subagent progress err={s}", .{@errorName(err)});
            };
        }

        /// Shows a row a running tool call adds for a call of its own
        /// (`tool_runtime` `nested_tool_lifecycle`).
        pub fn pushNestedToolLifecycle(ctx: *anyopaque, event: types.ToolLifecycleEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_worker_runtime.Runtime(App).pushToolLifecycle(appOf(agent), agent, event);
        }

        /// Keeps the row of a call made through `fx mcp call` in the
        /// agent's session, so a resume shows it again
        /// (`tool_runtime.ToolLifecyclePublisher`).
        pub fn saveNestedBridgeCall(ctx: *anyopaque, record: types.BridgeCallRecord) !void {
            if (comptime !agents.hasAgentField(App, "session_persistence")) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).saveBridgeCall(agent, record);
        }

        fn renderSubagentStatusLine(ctx: *anyopaque, buf: []u8, status: types.SubagentStatus) []const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const show_context = if (comptime @hasField(App, "statusline_context")) app.statusline_context else false;
            const show_session = if (comptime @hasField(App, "statusline_session")) app.statusline_session else false;
            var items: ui_render.StatuslineItems = .{
                .context_used = if (show_context) status.input_tokens else 0,
                .context_total = if (show_context) status.context_window else null,
                .session_title = if (show_session) status.session_title else null,
            };
            if (comptime @hasField(App, "workspace_identity")) {
                if (app.workspace_identity.enabled) {
                    const identity = app.workspace_identity.snapshot();
                    items.workspace_label = identity.workspace_label;
                    items.git_branch = identity.git_branch;
                }
            }
            // Under the provider of the agent whose subagent this is.
            const caps = if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf"))
                app.resolvedModelCapabilitiesOf(agent, status.model)
            else
                model_capabilities.resolveForApp(App, app, status.model);
            // The level the subagent's model runs at, as every status line shows it.
            return ui_render.buildSessionStatusLine(
                status.model,
                model_capabilities.effectiveEffort(caps, status.effort),
                caps.supports_reasoning,
                items,
                ui_render.subagent_status_width,
                buf,
            );
        }

        /// Renders a subagent's status line for the agent whose subagent it is.
        pub fn subagentStatusRenderer(agent: *AppAgent) types.SubagentStatusRenderer {
            return .{ .ctx = agent, .render_fn = renderSubagentStatusLine };
        }

        pub fn onWebSearchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebSearchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushWebSearchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onWebFetchProgress(ctx: *anyopaque, call_id: []const u8, progress: types.WebFetchProgress) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app_worker_runtime.Runtime(App).pushWebFetchProgress(app, agent, call_id, progress) catch {};
        }

        pub fn onInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            agentReportInnerToolUsage(ctx, tool_name, usage);
        }

        fn agentAppendRuntimeContext(ctx: *anyopaque, arena: Allocator, model: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.appendRuntimeContextMessage(agent, arena, model, messages);
        }

        fn cooperativeTransportPulse(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.cooperativeTransportPulse(agent);
        }

        /// The app's pulse for `agent`, which a cooperative host runs while
        /// `agent`'s turn waits: on its transport, and on its worker.
        fn cooperativePulse(agent: *AppAgent) ?agent_stream_provider.CooperativePulse {
            if (comptime !@hasDecl(App, "cooperativeTransportPulse")) return null;
            return .{ .ctx = @ptrCast(agent), .run = cooperativeTransportPulse };
        }

        /// Gives `agent`'s worker the app's pulse on a cooperative host, so
        /// every wait on it runs the app's loop (`WorkerRuntime.waitForChange`).
        /// The app calls it once, when the agent comes to exist at its final
        /// address.
        pub fn installCooperativePulse(agent: *AppAgent) void {
            if (comptime !runtime_profile.allows(App, .cooperative_agent)) return;
            agent.worker.installCooperativePulse(cooperativePulse(agent));
        }

        fn agentFinalizeTurn(ctx: *anyopaque, turn_id: u64, outcome: types.TurnPresentationOutcome, disposition: ?types.ProviderCompletionDisposition) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try agent.worker.pushTurnFinished(std.heap.c_allocator, .{
                .turn_id = turn_id,
                .outcome = outcome,
                .disposition = disposition,
            });
        }

        /// While the hand-off holds a report or message for this agent, waits on
        /// the worker's condition until the main loop has given it to the
        /// worker, at most `bound_ms` in all. Holds no lock between the peek
        /// and the wait.
        fn agentWaitForHandoffMail(ctx: *anyopaque, turn_id: u64, bound_ms: i64) agent_runtime.AgentRuntimeDeps.HandoffMailWait {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const io = io_mod.getIo();
            const until: std.Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(bound_ms) });
            var waited = false;
            while (app_agents_runtime.Runtime(App).handoffMailWaiting(app, agent)) {
                if (!std.Io.Clock.Timestamp.now(io, .awake).compare(.lt, until)) return .timed_out;
                waited = true;
                switch (agent.worker.waitForJoinedMail(turn_id, .{ .deadline = until })) {
                    .joined => return .joined,
                    .behind => return .delivered,
                    .closed => return .closed,
                    .interrupted => return .interrupted,
                    .timed_out => return .timed_out,
                    .woken => {},
                }
            }
            return if (waited) .delivered else .none;
        }

        fn agentAdmitModelRequest(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.admitModelRequest(turn_id);
        }

        fn agentDeliverModelRequest(ctx: *anyopaque, turn_id: u64) bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.deliverModelRequest(turn_id);
        }

        fn agentWithdrawModelRequest(ctx: *anyopaque, turn_id: u64) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.withdrawModelRequest(turn_id);
        }

        fn agentConfirmModelRequest(ctx: *anyopaque, turn_id: u64) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.confirmModelRequest(turn_id);
        }

        fn agentTakeSteeringBoundary(
            ctx: *anyopaque,
            arena: std.mem.Allocator,
            turn_id: u64,
            kind: worker_runtime.SteeringBoundaryKind,
        ) !worker_runtime.SteeringBoundaryResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const result = try agent.worker.takeSteeringBoundary(
                std.heap.c_allocator,
                turn_id,
                kind,
            );
            return switch (result) {
                .continue_turn => |owned| .{
                    .continue_turn = try copyOwnedSteering(arena, owned),
                },
                .none => .none,
                .handoff => .handoff,
                .interrupt => .interrupt,
            };
        }

        fn copyOwnedSteering(arena: std.mem.Allocator, owned: []worker_runtime.SteeringMessage) ![]worker_runtime.SteeringMessage {
            if (owned.len == 0) return &.{};
            defer worker_runtime.freeSteeringMessages(std.heap.c_allocator, owned);
            const result = try arena.alloc(worker_runtime.SteeringMessage, owned.len);
            for (owned, result) |message, *dest| dest.* = .{ .text = try arena.dupe(u8, message.text), .author = message.author, .input_id = message.input_id };
            return result;
        }

        fn agentAppendStaticContext(ctx: *anyopaque, arena: Allocator, messages: *std.ArrayList(ChatMessage)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "appendStaticContextMessage")) {
                try app.appendStaticContextMessage(agent, arena, messages);
            }
        }

        fn agentModelCatalogFailure(ctx: *anyopaque) ?model_catalog.FailureCategory {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "modelCacheFailure")) {
                return app.modelCacheFailure();
            }
            return null;
        }

        fn resolveSubagentModelOverride(ctx: ?*anyopaque, alloc: Allocator, raw_model: []const u8) Allocator.Error!subagent_model_contract.ModelCatalogMatch {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx.?));
            const app = appOf(agent);
            // Checked before any cached list is read, so a provider whose catalog
            // is not authoritative never rejects an override.
            if (comptime !@hasDecl(App, "providerSet")) return .no_catalog;
            if (!app.providerSet().select(provider_runtime.providerOf(app, agent)).capabilities.authoritative_model_catalog) return .no_catalog;
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                // Wait a moment for a still-loading catalog so early delegation
                // does not skip matching. Cancellation, and a catalog still
                // loading after the wait, pass the override through unchecked,
                // as a failed catalog does.
                _ = app.resolveModelCapabilitiesForRequest(agent, raw_model) catch return .no_catalog;
            }
            if (comptime @hasDecl(App, "snapshotCachedModelIds")) {
                var ids = (try app.snapshotCachedModelIds(alloc)) orelse return .no_catalog;
                defer {
                    for (ids.items) |id| alloc.free(id);
                    ids.deinit(alloc);
                }
                return subagent_model_contract.matchCatalogModel(alloc, ids.items, raw_model);
            }
            return .no_catalog;
        }

        fn agentReadCapabilitiesForLaunchEffort(ctx: *anyopaque, model: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // A launch `--effort` check always needs the catalog.
            try beginCapabilityRead(app, agent, true);
            return app.resolveModelCapabilitiesForLaunchEffort(agent, model);
        }

        /// The step every capability read of a turn takes first, the turn's
        /// own (`agentResolveModelCapabilities`) and a launch `--effort`
        /// check's (`agentReadCapabilitiesForLaunchEffort`). On cooperative
        /// WebAssembly the transport moves only when the loop pulses it, so a
        /// read that needs the catalog warms the cache and pulses once first;
        /// elsewhere it does nothing.
        fn beginCapabilityRead(app: *App, agent: *AppAgent, needs_catalog: bool) model_capabilities.ResolveError!void {
            if (comptime !runtime_profile.allows(App, .cooperative_agent)) return;
            if (!needs_catalog) return;
            if (agent.worker.isCancelRequested()) return error.Cancelled;
            app.ensureModelCache();
            // A host abort can settle the fetch before queued input reaches the worker.
            app.cooperativeTransportPulse(agent) catch |err| {
                debug_trace.logf("gateway", "model catalog transport pulse failed err={s}", .{@errorName(err)});
                return error.Cancelled;
            };
            if (agent.worker.isCancelRequested()) return error.Cancelled;
        }

        /// The worker's next turns run at the settled effort at once; the
        /// screen learns it from the event, on its own thread.
        fn agentSettleLaunchEffort(ctx: *anyopaque, settled: model_capabilities.SettledLaunchEffort) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.settleLaunchEffort(settled.effort);
            app_worker_runtime.Runtime(App).pushEvent(appOf(agent), agent, .{ .launch_effort_settled = &settled }) catch |err|
                debug_trace.logf("effort", "launch effort settle event dropped effort={s} refused={} err={s}", .{ settled.effort.label(), settled.refused, @errorName(err) });
        }

        fn agentResolveModelCapabilities(ctx: *anyopaque, _: Allocator, model: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                // Only Fast and Ultrafast need the catalog for a turn's read.
                const settings = agent.worker.effectiveAgentTurnSettings();
                try beginCapabilityRead(app, agent, settings.fast_mode or settings.ultrafast_mode);
            }
            if (comptime @hasDecl(App, "resolveModelCapabilitiesForRequest")) {
                return app.resolveModelCapabilitiesForRequest(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        /// The provider and model a continuing request uses, taken from the
        /// worker's own copy once (`ViewWaits.tla` PickForItsWaitOnly).
        fn agentContinueSelection(ctx: *anyopaque, alloc: std.mem.Allocator) anyerror!?agent_runtime.CurrentSelection {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            // A test fake may keep no worker copy: it has none to take.
            if (comptime !@hasDecl(@TypeOf(agent.worker), "takeContinueSelection")) return null;
            const selection = agent.worker.takeContinueSelection() orelse return null;
            return .{ .provider = selection.provider, .model = try alloc.dupe(u8, selection.modelText()) };
        }

        pub fn agentAvailableModelCapabilities(ctx: *anyopaque, model: []const u8) model_capabilities.Capabilities {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "resolvedModelCapabilitiesOf")) {
                return app.resolvedModelCapabilitiesOf(agent, model);
            }
            if (comptime @hasDecl(App, "resolvedModelCapabilities")) {
                return app.resolvedModelCapabilities(model);
            }
            if (comptime @hasDecl(App, "providerSet")) {
                return app.providerSet().select(provider_runtime.providerOf(app, agent)).fallbackModelCapabilities(model);
            }
            return model_capabilities.capabilitiesForModel(model);
        }

        fn agentRequestToolPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, revalidation: ?agent_runtime.LivePermissionRevalidation, advertised_dynamic_tool_names: []const []const u8, mcp_review_schema_json: ?[]const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestToolPermissionSyncWithAdvertised(agent, arena, call, review_turn, permission_mode, local_grants, live_authority, revalidation, advertised_dynamic_tool_names, mcp_review_schema_json);
        }

        fn agentInstructionReadAllowed(ctx: *anyopaque, arena: Allocator, path: []const u8, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority) !bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.instructionReadAllowed(agent, arena, path, permission_mode, local_grants, live_authority);
        }

        fn agentSnapshotRootPermissionMode(ctx: *anyopaque) PermissionMode {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app_permission_runtime.Runtime(App).livePermissionSnapshot(app, agent).mode;
        }

        fn agentRequestPreparedFileMutationPermission(ctx: *anyopaque, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, live_authority: ?agent_runtime.LiveToolAuthority, advertised_dynamic_tool_names: []const []const u8) !command_admission.PermissionOutcome {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.requestPreparedFileMutationPermissionSyncWithAdvertised(agent, arena, call, prepared, review_turn, permission_mode, local_grants, live_authority, advertised_dynamic_tool_names);
        }

        fn agentSnapshotMcpDefinition(ctx: *anyopaque, arena: Allocator, name: []const u8, known: tool_mcp_runtime.Binding) !tool_mcp_runtime.DefinitionSnapshot {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "snapshotMcpDefinition")) {
                return app.snapshotMcpDefinition(agent, arena, name, known);
            }
            return .unavailable;
        }

        fn agentResolveUnselectedMcpTool(ctx: *anyopaque, arena: Allocator, name: []const u8) !?tool_mcp_runtime.SelectedTool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveUnselectedMcpTool(agent, arena, name);
        }

        fn agentValidateToolCallTexts(ctx: *anyopaque, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.validateToolCallTexts(agent, arena, call);
        }

        fn agentCheckToolAvailability(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.checkToolAvailability(agent, arena, call);
        }

        fn agentResolveToolActionDisplayTarget(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?[]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveToolActionDisplayTarget(agent, arena, call);
        }

        fn agentResolveCommandPlacement(ctx: *anyopaque, arena: Allocator, call: ToolCall) !?types.CommandPlacement {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.resolveCommandPlacement(agent, arena, call);
        }

        fn agentDescribeToolAction(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionWithAdvertised(agent, arena, call, display_target, advertised_dynamic_tool_names);
        }

        fn agentDescribeToolActionCompleted(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionCompletedWithAdvertised(agent, arena, call, display_target, advertised_dynamic_tool_names);
        }

        fn agentDescribeToolActionDenied(ctx: *anyopaque, arena: Allocator, call: ToolCall, display_target: ?[]const u8, label: []const u8, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.describeToolActionDeniedWithAdvertised(agent, arena, call, display_target, label, advertised_dynamic_tool_names);
        }

        fn agentMcpPermissionForCall(ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) !?types.McpPermission {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.mcpPermissionForCallWithAdvertised(agent, arena, call, advertised_dynamic_tool_names);
        }

        fn agentPermissionTargetForCall(ctx: *anyopaque, arena: Allocator, call: ToolCall, advertised_dynamic_tool_names: []const []const u8) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.permissionTargetForCallWithAdvertised(agent, arena, call, advertised_dynamic_tool_names);
        }

        fn agentExecuteToolCall(
            ctx: *anyopaque,
            request: agent_runtime.ToolExecutionRequest,
        ) !ToolExecutionResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.executeToolCallWithAdvertised(agent, request);
        }

        fn agentRecordToolCallRejected(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            _: ?[]const u8,
            _: ?[]const u8,
            trace: debug_trace.TraceContext,
        ) !void {
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .rejected,
                .started_at_ms = io_mod.milliTimestamp(),
                .subagent_id = trace.subagent_id,
                .turn_id = trace.turn_id,
                .step_id = trace.step_id,
                .chat = traceChatOfContext(ctx),
                .call_id = call.id,
            });
        }

        fn agentRecordToolCallFailed(
            ctx: *anyopaque,
            _: Allocator,
            call: ToolCall,
            model_output: []const u8,
            _: ?[]const u8,
            _: ?[]const u8,
            trace: debug_trace.TraceContext,
        ) !void {
            diagnostics.recordToolCallResult(.{
                .name = call.name,
                .arguments_json = call.arguments_json,
                .model_output = model_output,
                .outcome = .tool_failed,
                .started_at_ms = io_mod.milliTimestamp(),
                .subagent_id = trace.subagent_id,
                .turn_id = trace.turn_id,
                .step_id = trace.step_id,
                .chat = traceChatOfContext(ctx),
                .call_id = call.id,
            });
        }

        /// The chat of the agent behind `ctx`, for a tool call's trace record.
        fn traceChatOfContext(ctx: *anyopaque) u64 {
            if (comptime !agents.hasAgentField(App, "trace_chat")) return 0;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agents.traceChatOf(agent, &appOf(agent).main_agent);
        }

        fn agentPublishCommittedFileHandoff(
            ctx: *anyopaque,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondaryPublicationReport {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return .{
                .diff = publishCommittedDiff(app, agent, handoff),
                .tracker = publishCommittedTracker(app, agent, handoff),
            };
        }

        fn publishCommittedDiff(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            const payload = preparedDiffPayload(
                std.heap.c_allocator,
                handoff,
            ) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file diff projection failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            app_worker_runtime.Runtime(App).pushDiffBlock(app, agent, payload) catch |err| {
                diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
                debug_trace.logf(
                    "tool",
                    "committed file diff publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn publishCommittedTracker(
            app: *App,
            agent: *AppAgent,
            handoff: file_mutation.CommittedFileHandoff,
        ) agent_runtime.SecondarySinkOutcome {
            if (comptime !agents.hasAgentField(App, "change_tracker")) return .skipped;

            const path = app.alloc.dupe(u8, handoff.tracker.raw_path) catch |err| {
                debug_trace.logf(
                    "tool",
                    "committed file tracker path clone failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            const previous_content = if (handoff.tracker.previous_content) |content|
                app.alloc.dupe(u8, content) catch |err| {
                    app.alloc.free(path);
                    debug_trace.logf(
                        "tool",
                        "committed file tracker preimage clone failed err={s}",
                        .{@errorName(err)},
                    );
                    return .failed;
                }
            else
                null;
            agent.change_tracker.pushOperation(app.alloc, .{
                .kind = switch (handoff.tracker.kind) {
                    .write => change_tracker_mod.OperationKind.write,
                    .edit => change_tracker_mod.OperationKind.edit,
                },
                .path = path,
                .previous_content = previous_content,
                .timestamp_ms = handoff.tracker.committed_at_ms,
            }) catch |err| {
                app.alloc.free(path);
                if (previous_content) |content| app.alloc.free(content);
                debug_trace.logf(
                    "tool",
                    "committed file tracker publication failed err={s}",
                    .{@errorName(err)},
                );
                return .failed;
            };
            return .published;
        }

        fn agentPropagateHistoryTurn(ctx: *anyopaque, turn: HistoryTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateHistoryTurn(app, agent, turn, agent.session.max_history_turns);
        }

        fn beginCompactionActivity(ctx: *anyopaque, origin: compaction_activity.Origin, turn_id: ?u64) compaction_activity.OperationId {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.beginCompactionActivity(origin, turn_id);
        }

        fn runCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, stage: compaction_activity.Stage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.runCompactionActivity(id, stage);
        }

        fn askedCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.askedCompactionActivity(id);
        }

        fn writtenCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, percent: u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.writtenCompactionActivity(id, percent);
        }

        fn settleCompactionActivity(ctx: *anyopaque, id: compaction_activity.OperationId, feedback: compaction_activity.Feedback) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.settleCompactionActivity(id, feedback);
            if (feedback.outcome == .succeeded) pushCompactionDoneNotice(agent, id);
        }

        /// Leaves `Context compacted (2m10s)` in the transcript once the
        /// compaction `id` has succeeded, with the time its row showed last.
        fn pushCompactionDoneNotice(agent: *AppAgent, id: compaction_activity.OperationId) void {
            if (comptime !@hasDecl(@TypeOf(agent.worker), "compactionActivitySnapshot")) return;
            const op = agent.worker.compactionActivitySnapshot().operation orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_operation", .{});
                return;
            };
            if (op.id != id) {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=superseded", .{});
                return;
            }
            var buf: [64]u8 = undefined;
            const body = activity_status.compactionDoneNotice(&buf, op) orelse {
                debug_trace.logf("compaction", "event=compaction_notice_dropped reason=no_line", .{});
                return;
            };
            // No topic, so the line reads `✓ Context compacted (2m10s)`.
            app_worker_runtime.Runtime(App).pushSemanticNotice(appOf(agent), agent, .{
                .topic = "",
                .tone = .success,
                .body = body,
            }) catch |err| debug_trace.logf("compaction", "event=compaction_notice_dropped reason={t}", .{err});
        }

        fn agentCommitContextCompaction(
            ctx: *anyopaque,
            summary: types.CompactedSummaryHistoryTurn,
            active_prefix: ?types.AssistantHistoryTurn,
            retained_from: ?types.ContextHistoryCut,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (comptime runtime_profile.allows(App, .cooperative_agent)) {
                // The bridge's context is the agent, as for every other
                // worker bridge callback.
                try agent.worker.publishContextCompaction(std.heap.c_allocator, .{
                    .summary = summary,
                    .active_prefix = active_prefix,
                    .retained_from = retained_from,
                    .max_history_turns = agent.session.max_history_turns,
                }, @ptrCast(agent), workerBridgeContextCompaction);
                return;
            }
            try app_worker_runtime.Runtime(App).commitContextCompaction(
                agent,
                summary,
                active_prefix,
                retained_from,
                agent.session.max_history_turns,
            );
        }

        fn agentSaveJsHostTurnPiece(ctx: *anyopaque, progress: agent_runtime.TurnProgress) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            // The piece is saved on the turn's own stack, so it waits behind an
            // earlier turn's commit as a compaction does.
            if (comptime runtime_profile.allows(App, .cooperative_agent)) try agent.worker.holdTurnPiece();
            app_session_runtime.Runtime(App).saveJsHostTurnPiece(appOf(agent), agent, progress);
        }

        fn agentMarkTurnYielded(ctx: *anyopaque) anyerror!void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).markTurnYielded(agent);
        }

        fn agentHoldForRestart(ctx: *anyopaque) agent_runtime.AgentRuntimeDeps.RestartHoldEnd {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            return agent.worker.holdForRestart();
        }

        fn agentStartWorkspaceCapture(ctx: *anyopaque, fresh: bool, step: agent_runtime.AgentRuntimeDeps.WorkspaceCaptureStep) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).startWorkspaceCapture(appOf(agent), agent, fresh, step);
        }

        fn agentReachWorkspace(ctx: *anyopaque, dir: []const u8, tool_name: []const u8) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            app_session_runtime.Runtime(App).reachWorkspace(appOf(agent), agent, dir, tool_name);
        }

        fn agentPropagateGrant(ctx: *anyopaque, tool_name: []const u8, target_path: []const u8, shell_epoch: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).propagateGrant(app, agent, tool_name, target_path, shell_epoch);
        }

        fn agentPushEvent(ctx: *anyopaque, event: WorkerEvent) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const owned_event = event;
            // push_event takes the event, so it frees it on every return.
            defer worker_runtime.freeWorkerEvent(std.heap.c_allocator, owned_event);
            if (event == .finish_prompt) {
                // push_event hands the event over, so its box is ours to change.
                const finished: *types.FinishedPrompt = @constCast(event.finish_prompt);
                // The turn's end capture runs here, on the agent's worker,
                // before the finished prompt reaches the UI that commits it,
                // and the prompt carries the turn's token so that commit
                // writes only this turn's captures, however late (D98).
                if (comptime agents.hasAgentField(App, "session_persistence") and turn_capture.supported) {
                    if (app_session_runtime.Runtime(App).endWorkspaceCapture(app, agent)) |token| finished.capture_turn = @backingInt(token);
                }
                if (comptime @hasDecl(@TypeOf(agent.worker), "handoffActivePromptSnapshots")) {
                    finished.snapshot_file_ownership =
                        try agent.worker.handoffActivePromptSnapshots(std.heap.c_allocator);
                }
            }
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, owned_event);
        }

        fn agentPushText(ctx: *anyopaque, emission: agent_runtime.TextEmission) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            switch (emission) {
                .assistant_started => try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .attempt_start,
                }),
                // Every reply ends with an answer break. The TUI ends a reply's
                // open line with the `.assistant_rendered` "\n" that comes with
                // it, and shows each reply as a block of its own. After a tool
                // with no row, the text after it brings its own paragraph break.
                .assistant_source, .answer_break => {},
                .assistant_rendered => |text| try app_worker_runtime.Runtime(App).pushText(app, agent, text),
                // pushEvent copies the payload into the queue's ownership.
                .assistant_restarted => |text| try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                    .assistant_presentation = .{ .attempt_restart = @constCast(text) },
                }),
                // The same text, marked once it shows, so the main screen
                // draws the turn's later calls below it.
                .operational, .turn_failure, .saved_reply => |text| {
                    try app_worker_runtime.Runtime(App).pushText(app, agent, text);
                    try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{
                        .assistant_presentation = .operational_text_shown,
                    });
                },
            }
        }

        fn agentPushTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushTable(app, agent, table);
            var owned = table;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushCodeBlock(app, agent, block);
            var owned = block;
            owned.deinit(std.heap.c_allocator);
        }

        fn agentPushThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushThematicRule(app, agent);
        }

        fn agentPushAssistantTail(ctx: *anyopaque, alloc: std.mem.Allocator, update: assistant_presentation.AssistantTailUpdate) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushAssistantTail(app, agent, update);
            update.deinit(alloc);
        }

        fn agentPushToolLifecycle(
            ctx: *anyopaque,
            event: types.ToolLifecycleEvent,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushToolLifecycle(app, agent, event);
        }

        fn agentPushDiffBlock(ctx: *anyopaque, payload: agent_runtime.DiffEntryPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            errdefer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
            try app_worker_runtime.Runtime(App).pushDiffBlock(app, agent, payload);
        }

        fn agentPushSystemNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "",
                .tone = .neutral,
                .body = text,
            });
        }

        /// The text that ends a turn on an error is the turn's closing error
        /// line, so the worker adds no "Request failed" line after it
        /// (`AgentRuntimeDeps.turn_failure_told`).
        fn agentPushTurnFailureNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "",
                .tone = .@"error",
                .body = text,
            });
        }

        fn agentPushHookNotice(ctx: *anyopaque, tone: agent_runtime.HookNoticeTone, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // The hook's text is escaped where the notice is built (user_hooks.zig), so it is safe to draw here (R4.6).
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "hooks",
                .tone = switch (tone) {
                    .neutral => .neutral,
                    .warning => .warning,
                },
                .body = text,
            });
        }

        fn agentPushInteractiveNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, notice);
        }

        fn agentPushContextNotice(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            const body = try types.renderContextNoticeBody(std.heap.c_allocator, text);
            defer std.heap.c_allocator.free(body);
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = "context",
                .tone = .warning,
                .body = body,
                .visibility = .full_only,
            });
        }

        fn agentPushSessionNotice(ctx: *anyopaque, topic: []const u8, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(agent.session), "claimContextNotice")) {
                if (!try agent.session.claimContextNotice(std.heap.c_allocator, text)) return;
            }
            try app_worker_runtime.Runtime(App).pushSemanticNotice(app, agent, .{
                .topic = topic,
                .tone = .neutral,
                .body = text,
            });
        }

        fn agentPushRouteRecoveryStatus(ctx: *anyopaque, status: types.RouteRecoveryStatus) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .route_recovery_status = &status });
        }

        fn agentRestoreFailedPrompt(ctx: *anyopaque, prompt: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            // pushEvent copies the payload into the queue's ownership.
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .restore_failed_prompt = @constCast(prompt) });
        }

        fn agentWithdrawAcceptedInput(ctx: *anyopaque, input_id: u64) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            try app_session_runtime.Runtime(App).withdrawAcceptedInput(agent, input_id);
        }

        fn agentPushCommandOutputComplete(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_worker_runtime.Runtime(App).pushCommandOutputComplete(app, agent, lifecycle_id);
        }

        fn agentPushHttpError(ctx: *anyopaque, status: std.http.Status, detail: []const u8, credential_source: ?types.CredentialSource) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            const auth_failure = auth_runtime.FailureSnapshot.fromHttp(status, credential_source);
            const message = if (auth_failure) |failure|
                try failure.renderText(std.heap.c_allocator)
            else
                try gateway_error_format.formatHttpErrorMessage(std.heap.c_allocator, status, detail);
            defer std.heap.c_allocator.free(message);
            // A subagent's parent is told why its turn failed. This runs on
            // the subagent's worker before its turn finishes, and the slot
            // thread reads it only after the main loop ends the run.
            if (comptime agents.hasAgentField(App, "child_run")) {
                if (agent.child_run) |*run| if (run.turn) |turn| {
                    const masked = try execution_memory.maskTextForDisplay(std.heap.c_allocator, message);
                    defer std.heap.c_allocator.free(masked);
                    turn.setFailureDiagnostic("provider_http_error", masked);
                };
            }
            var configured_repair: ?[]u8 = null;
            defer if (configured_repair) |note| std.heap.c_allocator.free(note);
            if (auth_failure) |failure| {
                if (failure.source == .configured) {
                    configured_repair = try configuredRepairNote(std.heap.c_allocator, provider_runtime.configuredDefinition(app, provider_runtime.providerOf(app, agent)));
                }
            }
            const label = if (auth_failure) |failure|
                try std.heap.c_allocator.print(
                    "⚠ {s} · {s}",
                    .{
                        message,
                        switch (failure.source) {
                            .fx_login => "Run /login to repair this source.",
                            .chatgpt_subscription => "Reconnect Codex through /login to repair this source.",
                            .grok_subscription => "Reconnect Grok through /login to repair this source.",
                            .google_subscription => "Reconnect Google through /login to repair this source.",
                            .vercel_oidc_token, .ai_gateway_api_key, .stored_key, .gemini_api_key => "Run /provider to repair this source.",
                            .host_managed => credentials.host_managed_auth_message,
                            .configured => configured_repair.?,
                        },
                    },
                )
            else
                try std.heap.c_allocator.print("⚠ {s}", .{message});
            defer std.heap.c_allocator.free(label);
            try app_worker_runtime.Runtime(App).pushEvent(app, agent, .{ .api_status_text = label });
        }

        /// Asks what to do when the account is out of credits. Esc on the
        /// picker cancels.
        /// Runs on `agent`'s worker while its request waits. The wait
        /// registers under its billing key, so every fx window counts it for
        /// "Retry all affected (N)", and it wakes at its poll or when a
        /// request on the key works (`tests/tla/billing_wait/BillingWait.tla`
        /// TimerFires, SignalSeen, PersonRetryAll).
        fn agentAskOutOfCredits(ctx: *anyopaque, ask: agent_runtime.OutOfCreditsAsk) !agent_runtime.OutOfCreditsChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const subagent = if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false;
            var watch = beginBillingWatch(ask.billing);
            defer watch.deinit();
            var rows: [out_of_credits_options.len + 1]types.QuestionOption = undefined;
            var retry_all_text: RetryAllText = .{};
            const entry = types.QuestionBatchEntry{
                .question = "Out of credits. What should fx do?",
                .options = outOfCreditsRows(&rows, &retry_all_text, subagent, watch.waiting()),
            };
            const answer = try agent.worker.requestRouteRecoveryAnswerUntil(std.heap.c_allocator, &.{entry}, ask.heals_in_ms, billingWakeCheck(&watch));
            const labels: ?[][]u8 = switch (answer) {
                .answered => |owned| owned,
                .cancelled => null,
                .woke => return if (watch.signalled()) .signal else .woke,
            };
            defer if (labels) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (labels) |owned| (if (owned.len > 0) owned[0] else "") else "";
            const choice = outOfCreditsChoice(&agent.worker, subagent, label);
            if (choice == .retry_all) watch.raise();
            return choice;
        }

        fn beginBillingWatch(billing: ?agent_runtime.BillingFacts) billing_signal.Watch {
            const facts = billing orelse return .{};
            return billing_signal.Watch.begin(std.heap.c_allocator, .{
                .provider = facts.provider,
                .credential_source = facts.credential_source,
                .account = facts.accountText(),
                .team = facts.team,
            });
        }

        fn billingWakeCheck(watch: *billing_signal.Watch) ?worker_runtime.WorkerRuntime.WakeCheck {
            if (watch.store == null) return null;
            const Check = struct {
                fn fired(raw: *anyopaque) bool {
                    const held: *billing_signal.Watch = @ptrCast(@alignCast(raw));
                    return held.signalled();
                }

                fn ended(raw: *anyopaque) void {
                    const held: *billing_signal.Watch = @ptrCast(@alignCast(raw));
                    held.end();
                }
            };
            return .{ .ctx = @ptrCast(watch), .fired = Check.fired, .ended = Check.ended };
        }

        fn agentBillingRequestWorked(_: *anyopaque, billing: agent_runtime.BillingFacts) void {
            billing_signal.requestWorked(std.heap.c_allocator, .{
                .provider = billing.provider,
                .credential_source = billing.credential_source,
                .account = billing.accountText(),
                .team = billing.team,
            });
        }

        fn agentStoredSignInResumed(ctx: *anyopaque) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agent.worker.markBeganWork();
        }

        /// Runs on `agent`'s worker while its request waits, as the other
        /// pickers' asks do. It reads only what the worker may read: the
        /// saved logins through the secret store, and the Vercel sign-in's
        /// teams through the OAuth transport, never the app's own state.
        fn agentAskBudget(ctx: *anyopaque, ask: agent_runtime.BudgetAsk) !agent_runtime.BudgetChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            // A subagent switches nothing for its parent's chat, as its
            // out-of-credits picker offers no provider switch.
            const subagent = if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false;
            const switches: BudgetSwitches = if (subagent) .{} else budgetSwitches(appOf(agent), ask);
            const question = try budgetQuestion(std.heap.c_allocator, ask);
            defer std.heap.c_allocator.free(question);
            var options: [budget_kinds.len + 2]types.QuestionOption = undefined;
            const entry = types.QuestionBatchEntry{ .question = question, .options = budgetOptions(&options, switches) };
            var watch = beginBillingWatch(ask.billing);
            defer watch.deinit();
            // The wait's poll, or a request on its billing key that works,
            // wakes the picker (`tests/tla/billing_wait/BillingWait.tla`
            // TimerFires, SignalSeen).
            const answer = try agent.worker.requestRouteRecoveryAnswerUntil(std.heap.c_allocator, &.{entry}, ask.heals_in_ms, billingWakeCheck(&watch));
            const labels: ?[][]u8 = switch (answer) {
                .answered => |owned| owned,
                .cancelled => null,
                .woke => return if (watch.signalled()) .signal else .woke,
            };
            defer if (labels) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (labels) |owned| (if (owned.len > 0) owned[0] else "") else "";
            return budgetChoice(label);
        }

        /// The switches the person has: each connected kind with a saved
        /// login, and another team on the Vercel sign-in. A team list that
        /// cannot load offers no team switch.
        fn budgetSwitches(app: *App, ask: agent_runtime.BudgetAsk) BudgetSwitches {
            var switches: BudgetSwitches = .{};
            if (comptime !@hasField(App, "auth")) return switches;
            const store = app.auth.secretStore();
            const saved = struct {
                fn present(secrets: anytype, source: credentials.Source) bool {
                    return credentials.sourcePresence(secrets, source) == .present;
                }
            }.present;
            for (budget_kinds, &switches.kinds) |kind, *present| {
                present.* = switch (kind.provider) {
                    .codex => saved(store, .chatgpt_subscription),
                    .grok => saved(store, .grok_subscription),
                    .google => saved(store, .google_subscription) or saved(store, .gemini_api_key),
                    else => false,
                };
            }
            const source = ask.credential_source orelse return switches;
            if (source != .fx_login) return switches;
            var selection = login_flow.loadTeamSelection(std.heap.c_allocator, app.auth.oauthTransport()) catch |err| {
                debug_trace.logf("recovery", "budget picker team list unavailable err={s}", .{@errorName(err)});
                return switches;
            };
            defer selection.deinit(std.heap.c_allocator);
            switches.other_team = selection.teams.items.len > 1;
            return switches;
        }

        /// Asks what to do when a provider's daily limit is reached. On the
        /// Google AI Ultra plan every Gemini model shares one monthly
        /// allowance, so it offers a Gemini API key instead of another model.
        /// Esc on the picker cancels.
        fn agentAskDailyLimit(ctx: *anyopaque, ask: agent_runtime.DailyLimitAsk) !agent_runtime.DailyLimitChoice {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const subagent = if (comptime agents.hasAgentField(App, "role")) agent.role == .subagent else false;
            const question = try dailyLimitQuestion(std.heap.c_allocator, ask);
            defer std.heap.c_allocator.free(question);
            const entry = types.QuestionBatchEntry{
                .question = question,
                .options = dailyLimitOptions(ask.on_google_plan, subagent),
            };
            // A limit that resets by itself wakes the picker at its reset
            // (`tests/tla/billing_wait/BillingWait.tla` TimerFires).
            const answer = try agent.worker.requestRouteRecoveryAnswerUntil(std.heap.c_allocator, &.{entry}, ask.heals_in_ms, null);
            const labels: ?[][]u8 = switch (answer) {
                .answered => |owned| owned,
                .cancelled => null,
                .woke => return .woke,
            };
            defer if (labels) |owned| {
                for (owned) |label| std.heap.c_allocator.free(label);
                std.heap.c_allocator.free(owned);
            };
            const label = if (labels) |owned| (if (owned.len > 0) owned[0] else "") else "";
            return dailyLimitChoice(ask.on_google_plan, subagent, label);
        }

        fn agentFormatToolExecutionError(ctx: *anyopaque, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            return app.formatToolExecutionErrorForAgent(arena, tool_name, err);
        }

        fn agentReportUsage(ctx: *anyopaque, usage: types.Usage) void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            if (usage.input_tokens) |input| agents.storeTotal(&agent.total_input_tokens, input);
            if (usage.output_tokens) |output| agents.storeTotal(&agent.total_output_tokens, output);
        }

        fn agentReportInnerToolUsage(ctx: *anyopaque, tool_name: []const u8, usage: types.ToolUsage) void {
            if (!std.mem.eql(u8, tool_name, "web_search") and
                !tool_presentation.isProviderSearchAlias(tool_name)) return;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            agents.addTotal(&agent.total_web_search_requests, @as(u64, usage.web_search_requests));
        }

        fn workerBridgeWriteUserPrompt(ctx: *anyopaque, prompt: types.UserTurn) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeUserPromptCard(agent, prompt);
        }

        fn workerBridgeWriteUserPromptWithSkillBindings(
            ctx: *anyopaque,
            prompt: types.UserTurn,
            skill_bindings: []const worker_runtime.SkillBinding,
            skill_display_spans: []const worker_runtime.SkillDisplaySpan,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeUserPromptCardWithSkillBindings")) {
                try app.writeUserPromptCardWithSkillBindings(agent, prompt, skill_bindings, skill_display_spans);
            } else {
                try app.writeUserPromptCard(agent, prompt);
            }
        }

        fn workerBridgeAppendText(ctx: *anyopaque, text: []const u8) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.pacer.enqueue(app.alloc, text);
        }

        fn workerBridgeAppendTable(ctx: *anyopaque, table: assistant_presentation.TablePayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = table;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantTable")) {
                try app.appendAssistantTable(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendCodeBlock(ctx: *anyopaque, block: assistant_presentation.CodeBlockPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            var owned = block;
            var handed_off = false;
            errdefer if (!handed_off) owned.deinit(app.alloc);
            if (comptime @hasDecl(App, "appendAssistantCodeBlock")) {
                try app.appendAssistantCodeBlock(owned);
                handed_off = true;
                return;
            }
            owned.deinit(app.alloc);
            handed_off = true;
        }

        fn workerBridgeAppendThematicRule(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            app.pacer.dropTail();
            if (comptime @hasDecl(App, "appendAssistantThematicRule")) {
                try app.appendAssistantThematicRule();
            }
        }

        /// The tail goes to the screen's transcript; its id is the pacer's tail.
        fn workerBridgeAppendAssistantTail(ctx: *anyopaque, update: assistant_presentation.AssistantTailUpdate, _: i128) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (update.mode == .replace and update.events.len == 0 and !app.pacer.hasPendingText()) {
                update.deinit(std.heap.c_allocator);
                app.pacer.dropTail();
                app.shell.discardStagedAssistantTail();
                app.shell.clearAssistantTail(app.alloc);
                return;
            }
            const id = app.shell.stageAssistantTailUpdate(
                std.heap.c_allocator,
                update.mode,
                update.prefix_delta,
                update.events,
            );
            try app.pacer.setTail(app.alloc, id);
        }

        fn workerBridgeDrainAssistantText(ctx: *anyopaque) !app_worker_runtime.AssistantTextDrainResult {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.pacer.flushPresentationAtBoundary(app.alloc, io_mod.nanoTimestamp(), app.pacerCallbacks());
            return .drained;
        }

        fn workerBridgeHoldModelCall(ctx: *anyopaque, record: types.ModelCallRecord) !bool {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(@TypeOf(app.pacer), "holdModelCall")) {
                return app.pacer.holdModelCall(app.alloc, record);
            }
            return false;
        }

        fn workerBridgeOpenModelPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                provider_runtime.supported(App) and
                @hasDecl(App, "modelCompletions"))
            {
                // A card's picker owns the borrowed composer while a draft is
                // stashed; seeding the inline "/model " flow there would
                // overwrite its query or the effort and fast stages. A Ctrl+P
                // picker already picks the screen agent's model for its worker. A
                // worker's key prompt gives way, as its close below gives back
                // its draft.
                if (workerPickerStaysOut(app, agent)) return;
                // A picker this agent's own worker opened changes that agent's
                // model, whichever agent is on screen, so the picker names it
                // (`tests/tla/subagent/ViewWaits.tla` ActionReachesOwner); a
                // picker with no target would change the screen's. The first
                // instance's model is the app's selection
                // (`provider_runtime.replaceModelFor`). A Ctrl+P picker gives
                // its draft back first, as it does for a card's "Change model".
                try input_completion_runtime.CompletionRuntime(App).openModelPickerForAgent(app, agent, "worker_model_picker");
            }
        }

        fn workerBridgeOpenGoogleApiKeyPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasField(App, "input_runtime") and
                @hasField(App, "auth") and
                provider_picker_runtime.supported(App))
            {
                const reason = "worker_google_api_key_prompt";
                // A picker opened for an agent's model holds the composer,
                // and a Ctrl+P picker already serves the screen agent's worker.
                if (workerPickerStaysOut(app, agent)) return;
                // A hidden subagent's prompt takes the composer, so a Ctrl+P
                // flow or an earlier key prompt gives its draft back as its
                // menus close, and the prompt sets that draft aside.
                input_completion_runtime.CompletionRuntime(App).closeComposerMenusForPicker(app, reason);
                try provider_picker_runtime.Runtime(App).openGoogleApiKeyPrompt(app);
            }
        }

        /// The out-of-credits picker's "Switch provider" opens `/provider`
        /// as typing it would. The picker takes the composer as its query,
        /// so a draft there, or one a picker set aside, stays and the notice
        /// says what to run.
        /// A used-up budget's "Switch team": the Vercel sign-in's team list
        /// opens in the composer, unless the person's own text is there.
        fn workerBridgeOpenTeamSwitch(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime !@hasField(App, "input_runtime")) return;
            if (workerPickerStaysOut(app, agent) or app.input_runtime.composerHoldsInput()) {
                debug_trace.logf("provider", "team list not opened reason=composer_occupied", .{});
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .neutral,
                    .body = "Clear the composer and run /provider vercel oauth to switch team.",
                }, true);
                return;
            }
            try provider_picker_runtime.Runtime(App).openTeamSwitch(app);
        }

        /// A used-up budget's "Switch to Codex" and the like.
        fn workerBridgeSwitchProviderForWait(ctx: *anyopaque, kind: std.meta.Tag(model_provider.ProviderId)) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime !@hasDecl(App, "switchProviderForWait")) return;
            // The budget picker offers built-in providers only.
            const provider: model_provider.ProviderId = switch (kind) {
                .gateway => .gateway,
                .codex => .codex,
                .grok => .grok,
                .google => .google,
                .configured => return debug_trace.logf("recovery", "budget switch ignored kind=configured", .{}),
            };
            try app.switchProviderForWait(agent, provider);
        }

        fn workerBridgeOpenProviderPicker(ctx: *anyopaque) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime !@hasDecl(App, "runProviderCommand") or !@hasField(App, "input_runtime")) return;
            if (workerPickerStaysOut(app, agent) or app.input_runtime.composerHoldsInput()) {
                debug_trace.logf("provider", "provider picker not opened reason=composer_occupied", .{});
                try app.writeDomainNotice(.{
                    .topic = "provider",
                    .tone = .neutral,
                    .body = "Clear the composer and run /provider to switch provider.",
                }, true);
                return;
            }
            try app.runProviderCommand(agent);
        }

        /// Whether a picker that set the person's draft aside keeps the
        /// composer from a picker or key prompt `agent`'s worker asks for. A
        /// Ctrl+P picker changes the model of the agent the person sees, so
        /// it already serves that agent's worker, and no other's, also while
        /// a hidden agent's events run in its visit.
        fn workerPickerStaysOut(app: *App, agent: *AppAgent) bool {
            const InputRuntime = @TypeOf(app.input_runtime);
            if (comptime !@hasField(InputRuntime, "model_picker_draft")) return false;
            const picker = app.input_runtime.modelPickerHoldingDraft() orelse return false;
            return switch (picker) {
                .agent_choice => true,
                .ctrl_p => agent == input_completion_runtime.CompletionRuntime(App).composerAgentOf(app),
                .google_api_key => false,
            };
        }

        fn workerBridgeSemanticNotice(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        /// Applies a worker's refreshed credential event, and says whether
        /// the app took it or dropped it as stale, so a dropped one closes
        /// no sign-in.
        fn workerBridgeCredentialRefreshed(
            ctx: *anyopaque,
            credential: credentials.Credential,
        ) !app_worker_runtime.CredentialEvent {
            if (comptime !@hasField(App, "auth")) return .taken;
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var owned = try credential.clone(app.alloc);
            defer owned.deinit(app.alloc);
            switch (app.auth.adoptWorkerRefresh(app.alloc, &owned)) {
                .adopted => return .taken,
                // The selection moved to another provider after the worker
                // read it, such as a switch that applied since; the request
                // already sends its own login.
                .other_provider => {
                    debug_trace.logf("auth", "refreshed login kept by its request only source={t} reason=selection_on_another_provider", .{owned.source});
                    return .taken;
                },
                // The person signed out, which left no selection, or chose
                // another team or source on the same provider after the
                // worker read the selection. The event is stale: the
                // selection stays as the person left it, a sign-in the person
                // opened since stays open, and the event loop goes on (R3.1).
                .authority_changed => {
                    debug_trace.logf("auth", "refreshed login dropped source={t} reason=selection_changed", .{owned.source});
                    return .dropped;
                },
            }
        }

        fn workerBridgeCommandOutput(
            ctx: *anyopaque,
            lifecycle_id: ?types.ToolLifecycleId,
            stream: command_output_content.Stream,
            text: []const u8,
        ) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "writeCommandOutputChunkForLifecycle")) {
                try app.writeCommandOutputChunkForLifecycle(lifecycle_id, stream, text, true);
                return;
            }
            try app.writeCommandOutputChunk(stream, text, true);
        }

        fn workerBridgeCommandOutputComplete(ctx: *anyopaque, lifecycle_id: ?types.ToolLifecycleId) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            if (comptime @hasDecl(App, "flushCommandOutputSummaryForLifecycle")) {
                try app.flushCommandOutputSummaryForLifecycle(lifecycle_id, true);
                return;
            }
            try app.flushCommandOutputSummary(true);
        }

        fn workerBridgeDiffBlock(ctx: *anyopaque, payload: diff_mod.DiffEntryPayload) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.registerAndEmitDiffBlock(agent, payload);
        }

        fn workerBridgeContextCompaction(ctx: *anyopaque, value: worker_runtime.ContextCompaction) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app_session_runtime.Runtime(App).commitContextCompaction(app, agent, value.summary, value.active_prefix, value.retained_from);
        }

        fn workerBridgeAppendHistoryTurn(ctx: *anyopaque, finished: types.FinishedPrompt) !app_worker_runtime.HistoryDelivery {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            var presentation = assistant_pacer.DeferredPresentation.fromFinishedPrompt(finished);
            presentation.save_failure = commitFinishedPrompt(app, agent, finished) catch |err| {
                return .{ .commit_failed = err };
            };
            if (app.pacer.hasPendingText() or app.pacer.hasTail()) {
                if (app.pacer.takeDeferredSaveFailure()) |dropped_failure| {
                    app_session_runtime.Runtime(App).writeDroppedSaveFailureNotice(app, dropped_failure, "superseded");
                }
            }
            if (app.pacer.deferFinish(presentation)) return .retained;
            if (comptime @hasDecl(App, "finishPromptPresentation")) {
                switch (app.finishPromptPresentation(presentation)) {
                    .committed => app.pacer.noteImmediateFinish(presentation),
                    .presentation_failed => |err| debug_trace.logf(
                        "worker",
                        "immediate finish presentation failed kind=turn_summary size=1 reason={s}",
                        .{@errorName(err)},
                    ),
                }
            }
            return .{ .settled = .committed };
        }

        fn workerBridgeSessionGrant(ctx: *anyopaque, grant: types.PermissionGrant) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.allowToolForSession(agent, grant.tool_name, grant.target_path, grant.shell_epoch);
        }

        fn workerBridgeErrorText(ctx: *anyopaque, notice: types.SemanticNotice) !void {
            const agent: *AppAgent = @ptrCast(@alignCast(ctx));
            const app = appOf(agent);
            try app.writeDomainNotice(notice, true);
        }

        fn commitFinishedPrompt(app: *App, agent: *AppAgent, finished: types.FinishedPrompt) !?anyerror {
            if (comptime @hasDecl(App, "appendFinishedPromptDeferringNotice")) {
                return try app.appendFinishedPromptDeferringNotice(finished);
            }
            if (comptime @hasDecl(App, "appendFinishedPrompt")) {
                try app.appendFinishedPrompt(finished);
                return null;
            }
            return try app_session_runtime.Runtime(App).appendFinishedPromptDeferringNotice(app, agent, finished);
        }
    };
}

const FakeWorker = struct {
    worker_cancel_requested: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    events: std.ArrayList(WorkerEvent) = .empty,
    propagated_history_turns: usize = 0,
    propagated_grants: usize = 0,
    active_snapshot_transfers: usize = 0,
    active_turn_id: u64 = 1,
    fail_diff_push: bool = false,
    fail_semantic_push: bool = false,
    fail_command_output_push: bool = false,
    fail_snapshot_handoff: bool = false,
    recovery_question: std.ArrayList(u8) = .empty,
    recovery_options: std.ArrayList([]u8) = .empty,
    recovery_reply: []const u8 = "",

    fn deinit(self: *FakeWorker) void {
        for (self.events.items) |event| worker_runtime.freeWorkerEvent(std.heap.c_allocator, event);
        self.events.deinit(std.heap.c_allocator);
        self.recovery_question.deinit(std.heap.c_allocator);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.deinit(std.heap.c_allocator);
    }

    pub fn handoffActivePromptSnapshots(self: *FakeWorker, _: std.mem.Allocator) !?types.SnapshotFileOwnership {
        if (self.fail_snapshot_handoff) return error.OutOfMemory;
        return null;
    }

    pub fn requestRouteRecoveryAnswerBlocking(
        self: *FakeWorker,
        a: std.mem.Allocator,
        entries: []const types.QuestionBatchEntry,
    ) !?[][]u8 {
        self.recovery_question.clearRetainingCapacity();
        try self.recovery_question.appendSlice(std.heap.c_allocator, entries[0].question);
        for (self.recovery_options.items) |label| std.heap.c_allocator.free(label);
        self.recovery_options.clearRetainingCapacity();
        for (entries[0].options) |option| {
            try self.recovery_options.append(std.heap.c_allocator, try std.heap.c_allocator.dupe(u8, option.label));
        }
        const out = try a.alloc([]u8, 1);
        out[0] = try a.dupe(u8, self.recovery_reply);
        return out;
    }

    pub fn requestRouteRecoveryAnswerUntil(
        self: *FakeWorker,
        a: std.mem.Allocator,
        entries: []const types.QuestionBatchEntry,
        _: ?u64,
        _: ?worker_runtime.WorkerRuntime.WakeCheck,
    ) !worker_runtime.WorkerRuntime.RouteRecoveryAnswer {
        const labels = (try self.requestRouteRecoveryAnswerBlocking(a, entries)) orelse return .cancelled;
        return .{ .answered = labels };
    }

    pub fn markBeganWork(_: *FakeWorker) void {}

    pub fn pushEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        const owned = try worker_runtime.dupeWorkerEvent(alloc, event);
        errdefer worker_runtime.freeWorkerEvent(alloc, owned);
        try self.pushOwnedEvent(alloc, owned);
    }

    pub fn pushOwnedEvent(self: *FakeWorker, alloc: std.mem.Allocator, event: WorkerEvent) !void {
        if (self.fail_diff_push) {
            switch (event) {
                .diff_block => return error.TestDiffPublicationFailure,
                else => {},
            }
        }
        if (self.fail_semantic_push) {
            switch (event) {
                .assistant_presentation => |presentation| switch (presentation) {
                    .table, .code_block => return error.TestSemanticPresentationPublicationFailure,
                    .text, .thematic_rule, .attempt_start, .operational_text_shown, .attempt_restart, .assistant_tail, .staged_assistant_tail => {},
                },
                else => {},
            }
        }
        if (self.fail_command_output_push) {
            switch (event) {
                .command_output => return error.OutOfMemory,
                else => {},
            }
        }
        try self.events.append(alloc, event);
    }

    pub fn pushTurnFinished(self: *FakeWorker, alloc: std.mem.Allocator, event: types.TurnFinished) !void {
        const lifecycle = try worker_runtime.box(alloc, types.ToolLifecycleEvent{ .turn_finished = event });
        errdefer alloc.destroy(lifecycle);
        try self.events.append(alloc, .{ .tool_lifecycle = lifecycle });
    }

    pub fn propagateHistoryTurn(self: *FakeWorker, alloc: std.mem.Allocator, turn: HistoryTurn, max_history_turns: usize) !void {
        _ = alloc;
        _ = turn;
        _ = max_history_turns;
        self.propagated_history_turns += 1;
    }

    pub fn propagateGrant(self: *FakeWorker, alloc: std.mem.Allocator, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = alloc;
        _ = tool_name;
        _ = target_path;
        self.propagated_grants += 1;
    }

    pub fn transferActivePromptSnapshots(self: *FakeWorker) void {
        self.active_snapshot_transfers += 1;
    }

    pub fn activeTurnId(self: *FakeWorker) u64 {
        return self.active_turn_id;
    }
};

const FakeSession = struct {
    max_history_turns: usize = 8,
    history_appends: usize = 0,
    agent: struct { history: std.ArrayList(types.HistoryTurn) = .empty } = .{},

    pub fn commitCompactedHistory(self: *FakeSession, alloc: std.mem.Allocator, history: []types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurnSlice(alloc, history);
    }

    pub fn unversionedHistoryEnd(_: *FakeSession) usize {
        return 0;
    }

    pub fn prepareHistoryEntry(_: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !types.HistoryTurn {
        return types.dupeHistoryTurn(alloc, turn);
    }

    pub fn commitPreparedHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) void {
        self.history_appends += 1;
        types.freeHistoryTurn(alloc, turn);
    }

    fn languageSnapshot(self: *FakeSession) types.ConversationLanguage {
        _ = self;
        return types.ConversationLanguage.default();
    }

    pub fn appendHistoryEntry(self: *FakeSession, alloc: std.mem.Allocator, turn: types.HistoryTurn) !void {
        _ = alloc;
        _ = turn;
        self.history_appends += 1;
    }
};

const FakePacer = struct {
    text: std.ArrayList(u8) = .empty,
    defer_history: bool = false,
    enqueue_count: usize = 0,
    flush_count: usize = 0,
    tail_id: ?u64 = null,

    pub fn hasPending(self: *const FakePacer) bool {
        return self.text.items.len > 0 or self.tail_id != null;
    }

    pub fn hasPendingText(self: *const FakePacer) bool {
        return self.text.items.len > 0;
    }

    pub fn hasTail(self: *const FakePacer) bool {
        return self.tail_id != null;
    }

    fn deinit(self: *FakePacer, alloc: std.mem.Allocator) void {
        self.text.deinit(alloc);
    }

    fn enqueue(self: *FakePacer, alloc: std.mem.Allocator, text: []const u8) !void {
        self.enqueue_count += 1;
        try self.text.appendSlice(alloc, text);
    }

    fn dropTail(self: *FakePacer) void {
        self.tail_id = null;
    }

    pub fn setTail(self: *FakePacer, alloc: std.mem.Allocator, id: u64) !void {
        _ = alloc;
        self.tail_id = id;
    }

    pub fn deferFinish(self: *FakePacer, presentation: assistant_pacer.DeferredPresentation) bool {
        _ = presentation;
        return self.defer_history;
    }

    pub fn noteImmediateFinish(_: *FakePacer, _: assistant_pacer.DeferredPresentation) void {}

    pub fn takeDeferredSaveFailure(_: *FakePacer) ?anyerror {
        return null;
    }

    pub fn flushPresentationAtBoundary(
        self: *FakePacer,
        alloc: std.mem.Allocator,
        now_ns: i128,
        callbacks: anytype,
    ) !void {
        _ = alloc;
        _ = now_ns;
        _ = callbacks;
        self.flush_count += 1;
        self.text.clearRetainingCapacity();
    }
};

const FakeShell = struct {
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    render_requests: render_request.RenderRequestState = .{},
    lifecycle: transcript_runtime.TranscriptRuntime = .{},
    preserved_anchor_apply_count: usize = 0,

    fn stageAssistantTail(_: *FakeShell, alloc: std.mem.Allocator, events: []assistant_presentation.Event) u64 {
        assistant_presentation.freeEventSlice(alloc, events);
        return 0;
    }

    fn stageAssistantTailUpdate(
        _: *FakeShell,
        alloc: std.mem.Allocator,
        _: assistant_presentation.AssistantTailMode,
        prefix_delta: []u8,
        events: []assistant_presentation.Event,
    ) u64 {
        if (prefix_delta.len > 0) alloc.free(prefix_delta);
        assistant_presentation.freeEventSlice(alloc, events);
        return 0;
    }

    pub fn clearAssistantTail(_: *FakeShell, _: std.mem.Allocator) void {}
    pub fn discardStagedAssistantTail(_: *FakeShell) void {}

    pub fn replaceableEntryId(self: *FakeShell) ?u32 {
        _ = self;
        return null;
    }

    pub fn setRawEntryClass(self: *FakeShell, entry_id: u32, class: transcript_runtime.RawEntryClass) bool {
        _ = entry_id;
        self.last_class = class;
        return true;
    }

    pub fn applyToolLifecycle(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        return self.lifecycle.applyToolLifecycle(alloc, event);
    }

    pub fn applyToolLifecyclePreservingNormalBufferAnchor(
        self: *FakeShell,
        alloc: std.mem.Allocator,
        event: types.ToolLifecycleEvent,
    ) !?types.ToolActivityKind {
        self.preserved_anchor_apply_count += 1;
        return self.lifecycle.applyToolLifecyclePreservingNormalBufferAnchor(alloc, event);
    }

    pub fn finishLifecycleBatch(
        self: *FakeShell,
        alloc: std.mem.Allocator,
    ) !void {
        return self.lifecycle.finishLifecycleBatch(alloc);
    }

    pub fn activityProjection(
        self: *const FakeShell,
    ) activity_runtime.ActivityProjection {
        return self.lifecycle.activityProjection();
    }

    pub fn focusedToolEntryId(self: *const FakeShell) ?u32 {
        return self.lifecycle.focusedToolEntryId();
    }

    pub fn focusedToolActivityKind(
        self: *const FakeShell,
    ) ?types.ToolActivityKind {
        return self.lifecycle.focusedToolActivityKind();
    }

    pub fn activeToolActivityCount(self: *const FakeShell) usize {
        return self.lifecycle.activeToolActivityCount();
    }

    pub fn toolActivityRecord(
        self: *const FakeShell,
        id: types.ToolLifecycleId,
    ) ?activity_runtime.ToolPresentationRecord {
        return self.lifecycle.toolActivityRecord(id);
    }

    pub fn finalizedToolTurnWatermark(self: *const FakeShell) u64 {
        return self.lifecycle.finalizedToolTurnWatermark();
    }
};

const FakeAgent = struct {
    /// The app of an agent that is not the app's `main_agent`
    /// (`app_agents_runtime.appOf`).
    app: ?*anyopaque = null,
    role: agents.Role = .instance,
    change_tracker: change_tracker_mod.ChangeTracker = .{},
    total_input_tokens: u64 = 0,
    total_output_tokens: u64 = 0,
    total_web_search_requests: u64 = 0,
    session: FakeSession = .{},
    worker: FakeWorker = .{},
};

/// The end of a custom connection's auth-failure label: where its auth is set.
/// Caller owns the text.
fn configuredRepairNote(alloc: std.mem.Allocator, definition: ?*const configured_provider.Definition) ![]u8 {
    const where = try config_runtime.connectionAuthHome(alloc, definition);
    defer alloc.free(where);
    return alloc.print("Check the connection's auth in {s}.", .{where});
}

test "a custom connection's auth-failure label names its mod, or settings.json, by where the connection came from" {
    const alloc = std.testing.allocator;
    var mod_parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"vault\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"}}}", .{});
    defer mod_parsed.deinit();
    var mod_registry = try configured_provider.Registry.parse_located_for_mod(alloc, mod_parsed.value, null, .{ .name = "demo-kit", .dir = "/Users/example/mods/demo-kit" });
    defer mod_registry.deinit(alloc);
    var settings_parsed = try std.json.parseFromSlice(std.json.Value, alloc, "{\"vault\":{\"protocol\":\"openai-chat-completions\",\"base_url\":\"https://example.com/v1\",\"auth\":{\"type\":\"none\"}}}", .{});
    defer settings_parsed.deinit();
    var settings_registry = try configured_provider.Registry.parse_located(alloc, settings_parsed.value, null);
    defer settings_registry.deinit(alloc);

    const from_mod = try configuredRepairNote(alloc, mod_registry.get("vault"));
    defer alloc.free(from_mod);
    try std.testing.expectEqualStrings("Check the connection's auth in mod demo-kit.", from_mod);
    const from_settings = try configuredRepairNote(alloc, settings_registry.get("vault"));
    defer alloc.free(from_settings);
    try std.testing.expectEqualStrings("Check the connection's auth in ~/.fx/settings.json.", from_settings);
    const unknown = try configuredRepairNote(alloc, null);
    defer alloc.free(unknown);
    try std.testing.expectEqualStrings("Check the connection's auth in ~/.fx/settings.json or its mod.", unknown);

    try profile_paths.useFxHome("/Users/example/fx-home", "/Users/example");
    defer profile_paths.resetFxHomeForTest();
    const moved = try configuredRepairNote(alloc, null);
    defer alloc.free(moved);
    try std.testing.expectEqualStrings("Check the connection's auth in $FX_HOME/settings.json or its mod.", moved);
}

const FakeApp = struct {
    alloc: std.mem.Allocator,
    input_runtime: core_input_runtime.Runtime = .{},
    selected_model: std.ArrayList(u8) = .empty,
    model_completion_values: []const []const u8 = &.{},
    main_agent: FakeAgent = .{},
    /// A hosted agent: a subagent, or a later instance. `hosted` points it at
    /// its app.
    hosted_agent: FakeAgent = .{},
    model_choice_target: ?*FakeAgent = null,
    shell: FakeShell = .{},
    terminal: struct {
        alternate_screen_owner: enum { none, active } = .none,
    } = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    user_prompt_count: usize = 0,
    command_output_count: usize = 0,
    command_output_complete_count: usize = 0,
    last_command_output_lifecycle_turn_id: ?u64 = null,
    last_command_output_lifecycle_call_id: []const u8 = "",
    last_command_output_complete_lifecycle_turn_id: ?u64 = null,
    last_command_output_complete_lifecycle_call_id: []const u8 = "",
    history_append_count: usize = 0,
    summary_append_count: usize = 0,
    last_summary: ?types.TurnSummary = null,
    grant_count: usize = 0,
    diff_register_count: usize = 0,
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    last_class: transcript_runtime.RawEntryClass = .unknown_raw,
    last_notice_topic: std.ArrayList(u8) = .empty,
    last_notice_tone: types.NoticeTone = .information,
    last_notice_visibility: types.NoticeVisibility = .compact_and_full,
    last_notice_record: bool = false,
    capability_request_count: usize = 0,

    fn init(alloc: std.mem.Allocator) FakeApp {
        return .{ .alloc = alloc };
    }

    fn deinit(self: *FakeApp) void {
        self.agent().worker.deinit();
        self.hosted_agent.worker.deinit();
        self.hosted_agent.change_tracker.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.selected_model.deinit(self.alloc);
        self.agent().change_tracker.deinit(self.alloc);
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.last_notice_topic.deinit(self.alloc);
    }

    /// The hosted agent, as `role`, once the app is in place.
    fn hosted(self: *FakeApp, role: agents.Role) *FakeAgent {
        self.hosted_agent.app = self;
        self.hosted_agent.role = role;
        return &self.hosted_agent;
    }

    pub fn modelCompletions(self: *FakeApp, _: []const u8, out: *[32][]const u8) usize {
        const count = @min(self.model_completion_values.len, out.len);
        for (self.model_completion_values[0..count], 0..) |value, index| {
            out[index] = value;
        }
        return count;
    }

    pub fn resolveModelCapabilitiesForRequest(
        self: *FakeApp,
        _: anytype,
        model: []const u8,
    ) !model_capabilities.Capabilities {
        self.capability_request_count += 1;
        const efforts = [_]types.ReasoningEffort{types.ReasoningEffort.literal("future-tier")};
        return model_capabilities.resolveCapabilities(
            model,
            .{ .reasoning_efforts = .fromSlice(&efforts) },
        );
    }

    fn storeLifecycleId(
        turn_id: *?u64,
        call_id: *[]const u8,
        lifecycle_id: ?types.ToolLifecycleId,
    ) void {
        if (lifecycle_id) |id| {
            turn_id.* = id.turn_id;
            call_id.* = id.call_id;
        } else {
            turn_id.* = null;
            call_id.* = "";
        }
    }

    fn appendRuntimeContextMessage(self: *FakeApp, _: anytype, arena: Allocator, _: []const u8, messages: *std.ArrayList(ChatMessage)) !void {
        _ = self;
        try messages.append(arena, .{ .role = .system, .content = "runtime" });
    }

    fn requestToolPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = arena;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    fn requestPreparedFileMutationPermissionSyncWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, prepared: *tool_admission.PreparedFileMutationCall, review_turn: permission_auto_classifier.ReviewTurnContext, permission_mode: PermissionMode, local_grants: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
        _ = self;
        _ = call;
        _ = review_turn;
        _ = permission_mode;
        _ = local_grants;
        prepared.deinit(arena);
        return .{
            .decision = .once,
            .execution_authority = .ordinary,
        };
    }

    pub fn validateToolCallTexts(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
        _ = self;
        return .{ .result = .{ .failure = try arena.print("invalid {s}", .{call.name}) } };
    }

    fn checkToolAvailability(self: *FakeApp, _: anytype, _: Allocator, _: ToolCall) !?[]const u8 {
        _ = self;
        return null;
    }

    fn describeToolActionWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("run {s}", .{call.name});
    }

    fn describeToolActionCompletedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("done {s}", .{call.name});
    }

    fn describeToolActionDeniedWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: ?[]const u8, label: []const u8, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("denied {s} {s}", .{ call.name, label });
    }

    fn permissionTargetForCallWithAdvertised(self: *FakeApp, _: anytype, arena: Allocator, call: ToolCall, _: []const []const u8) ![]const u8 {
        _ = self;
        return arena.print("target:{s}", .{call.id});
    }

    fn executeToolCallWithAdvertised(
        self: *FakeApp,
        _: anytype,
        request: agent_runtime.ToolExecutionRequest,
    ) !ToolExecutionResult {
        _ = self;
        _ = request;
        return .{ .model_output = "tool output" };
    }

    fn registerAndEmitDiffBlock(self: *FakeApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        defer diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
        self.diff_register_count += 1;
        try self.transcript.appendSlice(self.alloc, payload.preview);
    }

    fn formatToolExecutionErrorForAgent(self: *FakeApp, arena: Allocator, tool_name: []const u8, err: anyerror) ![]const u8 {
        _ = self;
        return arena.print("{s}:{s}", .{ tool_name, @errorName(err) });
    }

    fn writeUserPromptCard(self: *FakeApp, _: anytype, prompt: types.UserTurn) !void {
        _ = prompt;
        self.user_prompt_count += 1;
    }

    pub fn writeDomainNotice(self: *FakeApp, notice: types.SemanticNotice, record: bool) !void {
        self.last_notice_topic.clearRetainingCapacity();
        try self.last_notice_topic.appendSlice(self.alloc, notice.topic);
        self.last_notice_tone = notice.tone;
        self.last_notice_visibility = notice.visibility;
        self.last_notice_record = record;
        try self.transcript.appendSlice(self.alloc, notice.body);
    }

    fn pacerCallbacks(self: *FakeApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *FakeApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = stream;
        _ = text;
        _ = record;
        self.command_output_count += 1;
    }

    pub fn writeCommandOutputChunkForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        storeLifecycleId(
            &self.last_command_output_lifecycle_turn_id,
            &self.last_command_output_lifecycle_call_id,
            lifecycle_id,
        );
        try self.writeCommandOutputChunk(stream, text, record);
    }

    fn flushCommandOutputSummary(self: *FakeApp, record: bool) !void {
        try self.flushCommandOutputSummaryForLifecycle(null, record);
    }

    pub fn flushCommandOutputSummaryForLifecycle(self: *FakeApp, lifecycle_id: ?types.ToolLifecycleId, record: bool) !void {
        _ = record;
        storeLifecycleId(
            &self.last_command_output_complete_lifecycle_turn_id,
            &self.last_command_output_complete_lifecycle_call_id,
            lifecycle_id,
        );
        self.command_output_complete_count += 1;
    }

    pub fn appendHistoryTurn(self: *FakeApp, turn: types.HistoryTurn) !void {
        _ = turn;
        self.history_append_count += 1;
    }

    pub fn appendFinishedPrompt(self: *FakeApp, finished: types.FinishedPrompt) !void {
        _ = finished.turn;
        self.history_append_count += 1;
        if (finished.snapshot_file_ownership) |ownership| ownership.transfer();
        if (finished.summary) |summary| {
            self.summary_append_count += 1;
            self.last_summary = summary;
        }
    }

    fn allowToolForSession(self: *FakeApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = tool_name;
        _ = target_path;
        self.grant_count += 1;
    }

    pub fn writeTranscript(self: *FakeApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    pub fn writeTranscriptClassified(self: *FakeApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        self.last_class = class;
        try self.writeTranscript(text, record);
    }

    pub fn appendReplaceableTranscriptLine(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    pub fn appendReplaceableTranscriptLineClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLine(text);
    }

    pub fn appendReplaceableTranscriptLineSilent(self: *FakeApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    pub fn appendReplaceableTranscriptLineSilentClassified(self: *FakeApp, text: []const u8, class: transcript_runtime.RawEntryClass) !u32 {
        self.last_class = class;
        return self.appendReplaceableTranscriptLineSilent(text);
    }

    pub fn replaceTrailingTranscriptLine(self: *FakeApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn replaceTrailingTranscriptLineSilent(self: *FakeApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const NoOverridePersistentApp = struct {
    alloc: Allocator,
    shell: FakeShell = .{},
    pacer: FakePacer = .{},
    transcript: std.ArrayList(u8) = .empty,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
    } = .{},
    replaceable_count: usize = 0,
    replaceable_silent_count: usize = 0,
    replace_count: usize = 0,
    replace_silent_count: usize = 0,
    fn deinit(self: *NoOverridePersistentApp) void {
        self.shell.lifecycle.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
        self.transcript.deinit(self.alloc);
        self.agent().session.deinit(self.alloc);
        self.* = undefined;
    }

    fn writeUserPromptCard(self: *NoOverridePersistentApp, _: anytype, prompt: types.UserTurn) !void {
        _ = self;
        _ = prompt;
    }

    pub fn writeDomainNotice(self: *NoOverridePersistentApp, notice: types.SemanticNotice, record: bool) !void {
        _ = self;
        _ = notice;
        _ = record;
    }

    fn pacerCallbacks(self: *NoOverridePersistentApp) void {
        _ = self;
    }

    fn writeCommandOutputChunk(self: *NoOverridePersistentApp, stream: command_output_content.Stream, text: []const u8, record: bool) !void {
        _ = self;
        _ = stream;
        _ = text;
        _ = record;
    }

    fn flushCommandOutputSummary(self: *NoOverridePersistentApp, record: bool) !void {
        _ = self;
        _ = record;
    }

    fn allowToolForSession(self: *NoOverridePersistentApp, _: anytype, tool_name: []const u8, target_path: []const u8, _: u64) !void {
        _ = self;
        _ = tool_name;
        _ = target_path;
    }

    fn writeTranscript(self: *NoOverridePersistentApp, text: []const u8, record: bool) !void {
        _ = record;
        try self.transcript.appendSlice(self.alloc, text);
    }

    fn writeTranscriptClassified(self: *NoOverridePersistentApp, text: []const u8, record: bool, class: transcript_runtime.RawEntryClass) !void {
        _ = class;
        try self.writeTranscript(text, record);
    }

    fn registerAndEmitDiffBlock(self: *NoOverridePersistentApp, _: anytype, payload: agent_runtime.DiffEntryPayload) !void {
        _ = self;
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn appendReplaceableTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_count);
    }

    fn appendReplaceableTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !u32 {
        self.replaceable_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return @intCast(self.replaceable_silent_count);
    }

    fn replaceTrailingTranscriptLine(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    fn replaceTrailingTranscriptLineSilent(self: *NoOverridePersistentApp, text: []const u8) !bool {
        self.replace_silent_count += 1;
        try self.transcript.appendSlice(self.alloc, text);
        return false;
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

const CredentialRefreshApp = struct {
    alloc: std.mem.Allocator = std.testing.allocator,
    auth: auth_runtime.Runtime = .{},
    main_agent: struct {} = .{},

    fn deinit(self: *CredentialRefreshApp) void {
        self.auth.deinit(self.alloc);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }
};

test "worker credential publication adopts secret rotation on the app owner" {
    const alloc = std.testing.allocator;
    var app: CredentialRefreshApp = .{};
    defer app.deinit();
    var initial = credentials.Credential{
        .token = try alloc.dupe(u8, "stale-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .refresh_after_ms = 10,
    };
    defer initial.deinit(alloc);
    _ = app.auth.adoptCredential(alloc, &initial);

    var refreshed = credentials.Credential{
        .token = try alloc.dupe(u8, "fresh-token"),
        .source = .fx_login,
        .team_id = try alloc.dupe(u8, "team_123"),
        .refresh_after_ms = std.math.maxInt(i64),
    };
    defer refreshed.deinit(alloc);
    try std.testing.expectEqual(app_worker_runtime.CredentialEvent.taken, try Bindings(CredentialRefreshApp).workerBridgeCredentialRefreshed((&app).agent(), refreshed));

    try std.testing.expectEqualStrings("fresh-token", app.auth.apiKey().?);
    try std.testing.expectEqualStrings("team_123", app.auth.gatewayTeam().?);
}

test "a worker credential event the selection no longer takes is dropped, and the drain goes on" {
    const alloc = std.testing.allocator;
    const Case = enum { signed_out, other_team, other_provider };
    for (std.enums.values(Case)) |case| {
        var app: CredentialRefreshApp = .{};
        defer app.deinit();
        // What the person did after the worker read the selection.
        switch (case) {
            .signed_out => {},
            .other_team => {
                var chosen = credentials.Credential{ .token = try alloc.dupe(u8, "team-two-token"), .source = .fx_login, .team_id = try alloc.dupe(u8, "team_456") };
                defer chosen.deinit(alloc);
                _ = app.auth.adoptCredential(alloc, &chosen);
            },
            .other_provider => {
                var key = credentials.Credential{ .token = try alloc.dupe(u8, "gateway-key"), .source = .ai_gateway_api_key };
                defer key.deinit(alloc);
                _ = app.auth.adoptCredential(alloc, &key);
            },
        }
        var refreshed = if (case == .other_provider)
            credentials.Credential{ .token = try alloc.dupe(u8, "codex-token"), .source = .chatgpt_subscription, .account_id = try alloc.dupe(u8, "acct_1") }
        else
            credentials.Credential{ .token = try alloc.dupe(u8, "fresh-token"), .source = .fx_login, .team_id = try alloc.dupe(u8, "team_123") };
        defer refreshed.deinit(alloc);

        // The drain calls this with `try`, so no error is the loop going on.
        // A stale event says it was dropped, so the drain closes no sign-in;
        // one the request keeps for itself was taken.
        const expected: app_worker_runtime.CredentialEvent = if (case == .other_provider) .taken else .dropped;
        try std.testing.expectEqual(expected, try Bindings(CredentialRefreshApp).workerBridgeCredentialRefreshed((&app).agent(), refreshed));

        switch (case) {
            .signed_out => try std.testing.expect(app.auth.selected_credential == null),
            .other_team => {
                try std.testing.expectEqualStrings("team-two-token", app.auth.apiKey().?);
                try std.testing.expectEqualStrings("team_456", app.auth.gatewayTeam().?);
            },
            .other_provider => {
                try std.testing.expectEqual(credentials.Source.ai_gateway_api_key, app.auth.credentialSource().?);
                try std.testing.expectEqualStrings("gateway-key", app.auth.apiKey().?);
            },
        }
    }
}

test "a long TUI reply queues about one text event per model chunk, not one per word" {
    const assistant_stream = @import("../agent/runtime/assistant_stream.zig");
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const agent = (&app).agent();
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, agent);
    var stream_ctx = assistant_stream.StreamChunkContext{
        .hooks = &deps,
        .semantic_presentation = Bindings(FakeApp).semanticPresentationSink(agent),
        .turn_id = 1,
    };
    defer stream_ctx.deinit();
    const chunk_count = 200;
    for (0..chunk_count) |_| {
        assistant_stream.onStreamContentChunk(&stream_ctx, "alpha beta gamma delta epsilon zeta eta theta iota kappa\n");
    }
    // A chunk queues its committed text and its tail; the screen splits words.
    const max_events_per_chunk = 2;
    const events = app.agent().worker.events.items.len;
    try std.testing.expect(events <= max_events_per_chunk * chunk_count + 2);
}

test "a finished prompt whose snapshot handoff fails is still freed" {
    // From #5275's deep review: push_event frees the event when it fails,
    // but a failed handoff returned before the free was set up.
    if (comptime builtin.target.os.tag != .linux or !builtin.target.abi.isGnu()) return error.SkipZigTest;
    const glibc = struct {
        const Mallinfo2 = extern struct {
            arena: usize,
            ordblks: usize,
            smblks: usize,
            hblks: usize,
            hblkhd: usize,
            usmblks: usize,
            fsmblks: usize,
            uordblks: usize,
            fordblks: usize,
            keepcost: usize,
        };
        extern "c" fn mallinfo2() Mallinfo2;
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.fail_snapshot_handoff = true;
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    // A summary past the malloc caches, so the C heap's count shows its free.
    var summary: [4096]u8 = @splat('x');
    const before = glibc.mallinfo2().uordblks;
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{ .turn = .{
        .compacted_summary = .{ .summary = &summary, .removed_turn_count = 1, .compaction_count = 1 },
    } });
    try std.testing.expectError(
        error.OutOfMemory,
        deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, finished) }),
    );
    try std.testing.expect(glibc.mallinfo2().uordblks < before + summary.len);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.items.len);
}

test "agent deps forward app callbacks through core types" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.push_text(deps.ctx, .{ .assistant_rendered = "hello" });
    try deps.finalize_turn(deps.ctx, 9, .completed, .length_limited);
    try deps.propagate_history_turn(deps.ctx, .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } });
    try deps.propagate_grant(deps.ctx, "read_file", "/tmp/a", 0);
    const finished = try types.dupeFinishedPrompt(std.heap.c_allocator, .{ .turn = .{
        .compacted_summary = .{
            .summary = @constCast("finished"),
            .removed_turn_count = 1,
            .compaction_count = 1,
        },
    } });
    try deps.push_event(deps.ctx, .{ .finish_prompt = try worker_runtime.box(std.heap.c_allocator, finished) });

    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.events.items.len);
    try std.testing.expectEqualStrings("hello", app.agent().worker.events.items[0].assistant_presentation.text);
    try std.testing.expect(app.agent().worker.events.items[1] == .tool_lifecycle);
    try std.testing.expectEqual(
        @as(u64, 9),
        app.agent().worker.events.items[1].tool_lifecycle.turn_finished.turn_id,
    );
    try std.testing.expectEqual(
        types.TurnPresentationOutcome.completed,
        app.agent().worker.events.items[1].tool_lifecycle.turn_finished.outcome,
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.propagated_history_turns);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.propagated_grants);
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.active_snapshot_transfers);

    const validation = (try (deps.validate_tool_call_texts orelse return error.TestExpectedEqual)(deps.ctx, std.testing.allocator, .{
        .id = "fetch",
        .name = "web_fetch",
        .arguments_json = "{\"url\":1}",
    })).result;
    defer std.testing.allocator.free(validation.failure);
    try std.testing.expectEqualStrings("invalid web_fetch", validation.failure);

    const formatted = try deps.format_tool_execution_error(deps.ctx, std.testing.allocator, "tool", error.Boom);
    defer std.testing.allocator.free(formatted);
    try std.testing.expectEqualStrings("tool:Boom", formatted);
}

test "agent deps use request-time model capability resolution when available" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const capabilities = try deps.resolve_model_capabilities(
        deps.ctx,
        std.testing.allocator,
        "provider/new-reasoning-model",
    );

    try std.testing.expectEqual(@as(usize, 1), app.capability_request_count);
    try std.testing.expect(model_capabilities.reasoningEffortSupported(capabilities, types.ReasoningEffort.literal("future-tier")));
}

test "cooperative speed capability resolution uses active request settings and honors cancellation" {
    const App = struct {
        pub const host_profile = runtime_profile.wasm;
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        warmups: usize = 0,
        pulses: usize = 0,
        resolutions: usize = 0,
        eligible: bool = true,
        cancel_on_pulse: bool = false,
        fail_pulse: bool = false,

        pub fn ensureModelCache(self: *@This()) void {
            self.warmups += 1;
        }

        pub fn cooperativeTransportPulse(self: *@This(), _: anytype) error{PulseFailed}!void {
            self.pulses += 1;
            if (self.cancel_on_pulse) self.agent().worker.requestCancel();
            if (self.fail_pulse) return error.PulseFailed;
        }

        pub fn resolveModelCapabilitiesForRequest(self: *@This(), _: anytype, _: []const u8) model_capabilities.ResolveError!model_capabilities.Capabilities {
            self.resolutions += 1;
            return .{
                .supports_fast_mode = self.eligible and self.warmups > 0,
                .supports_ultrafast_mode = self.eligible and self.warmups > 0,
            };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    const Case = struct {
        fast: bool = false,
        configured: bool = false,
        active: ?bool = null,
        eligible: bool = true,
        cancel_before: bool = false,
        cancel_on_pulse: bool = false,
        fail_pulse: bool = false,
        warmups: usize = 0,
        cancelled: bool = false,
    };
    for ([_]Case{
        .{},
        .{ .configured = true, .active = false },
        .{ .active = true, .warmups = 1 },
        .{ .configured = true, .warmups = 1, .eligible = false },
        .{ .active = true, .cancel_before = true, .cancelled = true },
        .{ .active = true, .cancel_on_pulse = true, .warmups = 1, .cancelled = true },
        .{ .active = true, .fail_pulse = true, .warmups = 1, .cancelled = true },
        .{ .fast = true },
        .{ .fast = true, .configured = true, .active = false },
        .{ .fast = true, .active = true, .warmups = 1 },
        .{ .fast = true, .configured = true, .warmups = 1, .eligible = false },
        .{ .fast = true, .active = true, .cancel_before = true, .cancelled = true },
        .{ .fast = true, .active = true, .cancel_on_pulse = true, .warmups = 1, .cancelled = true },
        .{ .fast = true, .active = true, .fail_pulse = true, .warmups = 1, .cancelled = true },
    }) |case| {
        var app: App = .{ .eligible = case.eligible, .cancel_on_pulse = case.cancel_on_pulse, .fail_pulse = case.fail_pulse };
        defer app.agent().worker.deinit(std.testing.allocator);
        app.agent().worker.agent_turn_settings.fast_mode = case.fast and case.configured;
        app.agent().worker.agent_turn_settings.ultrafast_mode = !case.fast and case.configured;
        if (case.active) |active| app.agent().worker.setActiveAgentTurnSettings(.{
            .fast_mode = case.fast and active,
            .ultrafast_mode = !case.fast and active,
        });
        if (case.cancel_before) app.agent().worker.requestCancel();
        const resolver = Bindings(App).modelCapabilityResolver((&app).agent());
        if (case.cancelled) {
            try std.testing.expectError(error.Cancelled, resolver.resolve(std.testing.allocator, "openai/test"));
            try std.testing.expectEqual(@as(usize, 0), app.resolutions);
        } else {
            const capabilities = try resolver.resolve(std.testing.allocator, "openai/test");
            try std.testing.expectEqual(@as(usize, 1), app.resolutions);
            try std.testing.expectEqual(case.eligible and case.warmups > 0, capabilities.supports_fast_mode);
            if (!case.fast and case.configured and !case.eligible) {
                try std.testing.expectError(error.UltrafastUnavailable, model_capabilities.resolveUltrafastProviderOptions(capabilities, .gateway, "openai/test", .auto, false, true));
            }
        }
        try std.testing.expectEqual(case.warmups, app.warmups);
        try std.testing.expectEqual(case.warmups, app.pulses);
    }
}

test "a launch --effort check on cooperative WebAssembly pulses the transport before it reads the catalog" {
    const App = struct {
        pub const host_profile = runtime_profile.wasm;
        main_agent: struct {
            worker: worker_runtime.WorkerRuntime = .{},
        } = .{},
        warmups: usize = 0,
        pulses: usize = 0,
        /// How many pulses ran when the check read the catalog.
        pulses_at_read: ?usize = null,
        cancel_on_pulse: bool = false,

        pub fn ensureModelCache(self: *@This()) void {
            self.warmups += 1;
        }

        pub fn cooperativeTransportPulse(self: *@This(), _: anytype) error{PulseFailed}!void {
            self.pulses += 1;
            if (self.cancel_on_pulse) self.agent().worker.requestCancel();
        }

        pub fn resolveModelCapabilitiesForLaunchEffort(self: *@This(), _: anytype, _: []const u8) model_capabilities.ResolveError!model_capabilities.CatalogRead {
            self.pulses_at_read = self.pulses;
            return .{ .capabilities = .{}, .catalog_read = self.pulses > 0 };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    // The check needs the catalog with Fast and Ultrafast off too, so it
    // pulses once before it reads.
    var app: App = .{};
    defer app.agent().worker.deinit(std.testing.allocator);
    const read = try Bindings(App).agentReadCapabilitiesForLaunchEffort(@ptrCast((&app).agent()), "openai/test");
    try std.testing.expect(read.catalog_read);
    try std.testing.expectEqual(@as(?usize, 1), app.pulses_at_read);
    try std.testing.expectEqual(@as(usize, 1), app.warmups);

    // A cancel during the pulse ends the check before it reads.
    var cancelled: App = .{ .cancel_on_pulse = true };
    defer cancelled.agent().worker.deinit(std.testing.allocator);
    try std.testing.expectError(error.Cancelled, Bindings(App).agentReadCapabilitiesForLaunchEffort(@ptrCast((&cancelled).agent()), "openai/test"));
    try std.testing.expectEqual(@as(?usize, null), cancelled.pulses_at_read);
}

test "agent deps record rejected tool calls in feedback diagnostics" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const record = deps.record_tool_call_rejected orelse return error.TestExpectedEqual;
    try record(deps.ctx, std.testing.allocator, .{
        .id = "denied",
        .name = "run_command",
        .arguments_json = "{\"command\":\"touch /tmp/denied\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\",\"reason\":\"auto_denied\"}}", null, null, .{ .turn_id = 7, .step_id = 12 });

    var buf: [1]diagnostics.ToolCallMetric = undefined;
    const n = diagnostics.snapshotToolCalls(&buf);
    try std.testing.expectEqual(@as(usize, 1), n);
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.rejected, buf[0].outcome);
    try std.testing.expectEqualStrings("run_command", buf[0].name());
    try std.testing.expect(std.mem.find(u8, buf[0].args(), "touch /tmp/denied") != null);
    try std.testing.expect(std.mem.find(u8, buf[0].result(), "tool_permission_denied") != null);
    try std.testing.expectEqual(@as(u64, 0), buf[0].subagent_id);
    try std.testing.expectEqual(@as(u64, 7), buf[0].turn_id);
    try std.testing.expectEqual(@as(u64, 12), buf[0].step_id);
}

test "agent deps record a subagent's rejected and failed tool calls as its own" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    diagnostics.resetForTest();
    defer diagnostics.resetForTest();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const rejected = deps.record_tool_call_rejected orelse return error.TestExpectedEqual;
    const failed = deps.record_tool_call_failed orelse return error.TestExpectedEqual;
    const trace: debug_trace.TraceContext = .{ .subagent_id = 3, .turn_id = 7, .step_id = 12 };
    try rejected(deps.ctx, std.testing.allocator, .{
        .id = "denied",
        .name = "run_command",
        .arguments_json = "{\"command\":\"touch /tmp/denied\"}",
    }, "{\"error\":{\"type\":\"tool_permission_denied\"}}", null, null, trace);
    try failed(deps.ctx, std.testing.allocator, .{
        .id = "missing",
        .name = "edit_file",
        .arguments_json = "{\"path\":\"a.txt\"}",
    }, "{\"error\":{\"type\":\"old_string_not_found\"}}", null, null, trace);

    var window: [2]diagnostics.ToolCallMetric = undefined;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.snapshotToolCalls(&window));
    var kept: [2]diagnostics.FailedToolCall = undefined;
    try std.testing.expectEqual(@as(usize, 2), diagnostics.snapshotFailedToolCalls(&kept));
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.rejected, window[0].outcome);
    try std.testing.expectEqual(diagnostics.ToolCallOutcome.tool_failed, window[1].outcome);
    for (window) |row| {
        try std.testing.expectEqual(@as(u64, 3), row.subagent_id);
        try std.testing.expectEqual(@as(u64, 7), row.turn_id);
        try std.testing.expectEqual(@as(u64, 12), row.step_id);
    }
    for (kept) |row| try std.testing.expectEqual(@as(u64, 3), row.subagent_id);
}

test "app semantic presentation sink retains payload ownership only after successful queueing" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const sink = Bindings(FakeApp).semanticPresentationSink((&app).agent());

    const table = try assistant_presentation.parseTablePayload(
        std.heap.c_allocator,
        "| Name | Count |\n|------|------:|\n| api | 7 |\n",
    );
    const table_source_cell = table.rows[1].cells[0].ptr;
    try sink.table(sink.ctx, table);

    const code = try std.heap.c_allocator.dupe(u8, "const ready = true;\n");
    const code_source_ptr = code.ptr;
    try sink.code_block(sink.ctx, .{
        .language = try std.heap.c_allocator.dupe(u8, "zig"),
        .code = code,
    });

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .assistant_presentation);
    try std.testing.expect(app.agent().worker.events.items[0].assistant_presentation == .table);
    try std.testing.expectEqualStrings("api", app.agent().worker.events.items[0].assistant_presentation.table.rows[1].cells[0]);
    try std.testing.expect(app.agent().worker.events.items[0].assistant_presentation.table.rows[1].cells[0].ptr != table_source_cell);
    try std.testing.expect(app.agent().worker.events.items[1] == .assistant_presentation);
    try std.testing.expect(app.agent().worker.events.items[1].assistant_presentation == .code_block);
    try std.testing.expectEqualStrings("const ready = true;\n", app.agent().worker.events.items[1].assistant_presentation.code_block.code);
    try std.testing.expect(app.agent().worker.events.items[1].assistant_presentation.code_block.code.ptr != code_source_ptr);

    app.agent().worker.fail_semantic_push = true;
    const failed_table = try assistant_presentation.parseTablePayload(
        std.heap.c_allocator,
        "| Name | Count |\n|------|------:|\n| api | 7 |\n",
    );
    try std.testing.expectError(
        error.TestSemanticPresentationPublicationFailure,
        sink.table(sink.ctx, failed_table),
    );
    var retained = failed_table;
    retained.deinit(std.heap.c_allocator);
}

test "app semantic presentation sink gives the TUI a tail sink" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const sink = Bindings(FakeApp).semanticPresentationSink((&app).agent());
    try std.testing.expect(sink.assistant_tail != null);
}

test "interactive stream adapter queues byte-identical rendered spans" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    const spans = [_][]const u8{
        "\x1b[1mbold\x1b[22m and \x1b[3mitalic\x1b[23m\n",
        "\x1b]8;id=fx-1;https://example.com\x1b\\docs\x1b]8;;\x1b\\\n",
        "\x1b[2m\xe2\x94\x82 \x1b[22mconst x = **literal**;\n",
    };
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    for (spans) |span| try deps.push_text(deps.ctx, .{ .assistant_rendered = span });

    try std.testing.expectEqual(spans.len, app.agent().worker.events.items.len);
    for (spans, app.agent().worker.events.items) |expected, event| {
        try std.testing.expect(event == .assistant_presentation);
        try std.testing.expect(event.assistant_presentation == .text);
        try std.testing.expectEqualStrings(expected, event.assistant_presentation.text);
    }
    try std.testing.expectEqual(@as(usize, 0), app.pacer.enqueue_count);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.text.items.len);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.flush_count);
}

test "inner search tokens do not replace outer context counters" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    (deps.report_usage orelse return error.TestExpectedEqual)(deps.ctx, .{
        .input_tokens = 100,
        .output_tokens = 20,
    });
    const report = deps.report_inner_tool_usage orelse return error.TestExpectedEqual;
    const search_names = [_][]const u8{
        "web_search",
        "exa_search",
        "parallel_search",
        "perplexity_search",
    };
    for (search_names) |name| {
        report(deps.ctx, name, .{
            .input_tokens = 999,
            .output_tokens = 888,
            .web_search_requests = 1,
        });
    }
    report(deps.ctx, "provider_tool", .{ .web_search_requests = 7 });

    try std.testing.expectEqual(@as(u64, 100), app.agent().total_input_tokens);
    try std.testing.expectEqual(@as(u64, 20), app.agent().total_output_tokens);
    try std.testing.expectEqual(@as(u64, 4), app.agent().total_web_search_requests);
}

test "agent diff block callback enqueues worker event without direct transcript mutation" {
    const c_alloc = std.heap.c_allocator;
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.push_diff_block(deps.ctx, .{
        .preview = try c_alloc.dupe(u8, "diff preview"),
    });

    try std.testing.expectEqual(@as(usize, 0), app.diff_register_count);
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .diff_block);
    try std.testing.expectEqualStrings("diff preview", app.agent().worker.events.items[0].diff_block.preview);
}

const committed_preview_lines = [_]diff_mod.PreviewLine{
    .{
        .op = .deletion,
        .old_line = 1,
        .text = "before",
    },
    .{
        .op = .addition,
        .new_line = 1,
        .text = "after",
    },
};

fn testCommittedFileHandoff() file_mutation.CommittedFileHandoff {
    return file_mutation.CommittedFileHandoff.init(
        .{
            .path = "tracked.txt",
            .lines = &committed_preview_lines,
            .additions = 1,
            .deletions = 1,
            .truncated = false,
        },
        .{
            .kind = .edit,
            .raw_path = "/tmp/workspace/tracked.txt",
            .previous_content = "before\n",
            .committed_at_ms = 42,
        },
    );
}

test "committed file handoff publishes prepared diff and cloned tracker state" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const handoff = testCommittedFileHandoff();
    const report = deps.publish_committed_file_handoff(deps.ctx, handoff);

    try std.testing.expectEqual(
        agent_runtime.SecondarySinkOutcome.published,
        report.diff,
    );
    try std.testing.expectEqual(
        agent_runtime.SecondarySinkOutcome.published,
        report.tracker,
    );
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .diff_block);
    try std.testing.expect(std.mem.find(
        u8,
        app.agent().worker.events.items[0].diff_block.preview,
        "after",
    ) != null);
    try std.testing.expectEqual(@as(u32, 1), app.agent().worker.events.items[0].diff_block.additions);
    try std.testing.expectEqual(@as(u32, 1), app.agent().worker.events.items[0].diff_block.deletions);
    try std.testing.expectEqual(@as(usize, 1), app.agent().change_tracker.stack.items.len);
    const tracked = app.agent().change_tracker.stack.items[0];
    try std.testing.expectEqualStrings(handoff.tracker.raw_path, tracked.path);
    try std.testing.expect(tracked.path.ptr != handoff.tracker.raw_path.ptr);
    try std.testing.expectEqualStrings(
        handoff.tracker.previous_content.?,
        tracked.previous_content.?,
    );
    try std.testing.expect(
        tracked.previous_content.?.ptr != handoff.tracker.previous_content.?.ptr,
    );
}

test "command output callback drops cancelled late chunks without mutating queued output" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 11, .call_id = "command-output-callback" };
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stdout, "visible-one");
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stderr, "visible-two");
    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expectEqual(@as(u64, 11), app.agent().worker.events.items[0].command_output.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings(
        "command-output-callback",
        app.agent().worker.events.items[0].command_output.lifecycle_id.?.call_id,
    );
    try std.testing.expectEqual(command_output_content.Stream.stdout, app.agent().worker.events.items[0].command_output.stream);
    try std.testing.expectEqualStrings("visible-one", app.agent().worker.events.items[0].command_output.text);
    try std.testing.expectEqual(command_output_content.Stream.stderr, app.agent().worker.events.items[1].command_output.stream);
    try std.testing.expectEqualStrings("visible-two", app.agent().worker.events.items[1].command_output.text);

    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stdout, "late-one");
    try Bindings(FakeApp).onCommandOutputChunk((&app).agent(), lifecycle_id, .stderr, "late-two");

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    try std.testing.expectEqualStrings("visible-one", app.agent().worker.events.items[0].command_output.text);
    try std.testing.expectEqualStrings("visible-two", app.agent().worker.events.items[1].command_output.text);
}

test "command output callback returns queue handoff failure" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.fail_command_output_push = true;

    try std.testing.expectError(
        error.OutOfMemory,
        Bindings(FakeApp).onCommandOutputChunk((&app).agent(), null, .stdout, "not-queued"),
    );
    try std.testing.expectEqual(@as(usize, 0), app.agent().worker.events.items.len);
}

test "web progress callback keeps typed lifecycle facts during cancellation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.agent().worker.active_turn_id = 41;
    app.agent().worker.worker_cancel_requested.store(true, .seq_cst);

    Bindings(FakeApp).onWebSearchProgress((&app).agent(), "search_call", .{
        .results_received = .{
            .query = "current news",
            .result_count = 3,
        },
    });

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    const lifecycle = app.agent().worker.events.items[0].tool_lifecycle;
    try std.testing.expect(lifecycle.* == .progress);
    try std.testing.expectEqual(@as(u64, 41), lifecycle.progress.id.turn_id);
    try std.testing.expectEqualStrings("search_call", lifecycle.progress.id.call_id);
    try std.testing.expect(std.mem.find(
        u8,
        lifecycle.progress.text,
        "Found 3 results",
    ) != null);

    app.agent().worker.active_turn_id = 0;
    Bindings(FakeApp).onWebSearchProgress((&app).agent(), "unowned", .{
        .query_started = "ignored",
    });
    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
}

test "MCP progress callback publishes the owning tool lifecycle" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    const lifecycle_id = types.ToolLifecycleId{
        .turn_id = 42,
        .call_id = "mcp-progress",
    };

    Bindings(FakeApp).onMcpProgress((&app).agent(), lifecycle_id, "MCP fixture halfway");

    try std.testing.expectEqual(@as(usize, 1), app.agent().worker.events.items.len);
    const lifecycle = app.agent().worker.events.items[0].tool_lifecycle;
    try std.testing.expect(lifecycle.* == .progress);
    try std.testing.expectEqual(@as(u64, 42), lifecycle.progress.id.turn_id);
    try std.testing.expectEqualStrings("mcp-progress", lifecycle.progress.id.call_id);
    try std.testing.expect(std.mem.find(
        u8,
        lifecycle.progress.text,
        "● MCP fixture halfway",
    ) != null);
}

test "subagent status renderer honors session and parent workspace toggles" {
    const StatusApp = struct {
        main_agent: struct {} = .{},
        statusline_context: bool = true,
        statusline_session: bool = true,
        workspace_identity: @import("../workspace/statusline_identity.zig").Runtime = .{
            .enabled = true,
            .workspace_label = @constCast("~/fx"),
            .branch_label = @constCast("feature/status"),
        },

        const efforts = [_]types.ReasoningEffort{ types.ReasoningEffort.literal("low"), types.ReasoningEffort.literal("high") };

        pub fn resolvedModelCapabilities(_: *@This(), _: []const u8) model_capabilities.Capabilities {
            return .{ .supports_reasoning = true, .reasoning_efforts = .fromSlice(&efforts) };
        }

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
    };
    var app = StatusApp{};
    const renderer = Bindings(StatusApp).subagentStatusRenderer((&app).agent());
    var buf: [256]u8 = undefined;
    const status = types.SubagentStatus{
        .model = "openai/gpt-5.5",
        .effort = types.ReasoningEffort.literal("high"),
        .input_tokens = 12_000,
        .context_window = 100_000,
        .session_title = "reviewer",
    };

    try std.testing.expectEqualStrings(
        "gpt-5.5 · high · reviewer · 12k/100k 12% · ~/fx (feature/status)",
        renderer.render(&buf, status),
    );

    app.statusline_context = false;
    app.statusline_session = false;
    app.workspace_identity.enabled = false;
    try std.testing.expectEqualStrings("gpt-5.5 · high", renderer.render(&buf, status));

    // A saved effort the model does not list shows the level it runs at.
    var unlisted = status;
    unlisted.effort = types.ReasoningEffort.literal("max");
    try std.testing.expectEqualStrings("gpt-5.5 · high", renderer.render(&buf, unlisted));
}

test "a session notice keeps the topic its caller gives" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.push_session_notice.?(deps.ctx, "served model", "requested model \"gpt-4o\", but the server answered with \"llama3\"");
    try deps.push_session_notice.?(deps.ctx, "effort", "Effort is not sent.");

    try std.testing.expectEqual(@as(usize, 2), app.agent().worker.events.items.len);
    const served = app.agent().worker.events.items[0].semantic_notice;
    try std.testing.expectEqualStrings("served model", served.topic);
    try std.testing.expectEqual(types.NoticeTone.neutral, served.tone);
    const effort = app.agent().worker.events.items[1].semantic_notice;
    try std.testing.expectEqualStrings("effort", effort.topic);
}

test "agent context and system notices share semantic transport with distinct fields" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    try deps.push_context_notice.?(
        deps.ctx,
        "[context] first warning\n[context] second warning",
    );
    try deps.push_system_notice(deps.ctx, "ordinary-system");
    try deps.push_interactive_notice.?(deps.ctx, .{
        .topic = "background",
        .tone = .information,
        .body = "Command #1 started. Log: /tmp/run.log",
    });

    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.events.items.len);
    try std.testing.expect(app.agent().worker.events.items[0] == .semantic_notice);
    const context = app.agent().worker.events.items[0].semantic_notice;
    try std.testing.expectEqualStrings("context", context.topic);
    try std.testing.expectEqual(types.NoticeTone.warning, context.tone);
    try std.testing.expectEqualStrings("first warning\nsecond warning", context.body);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, context.visibility);
    try std.testing.expect(app.agent().worker.events.items[1] == .semantic_notice);
    const ordinary = app.agent().worker.events.items[1].semantic_notice;
    try std.testing.expectEqualStrings("", ordinary.topic);
    try std.testing.expectEqual(types.NoticeTone.neutral, ordinary.tone);
    try std.testing.expectEqualStrings("ordinary-system", ordinary.body);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, ordinary.visibility);
    const interactive = app.agent().worker.events.items[2].semantic_notice;
    try std.testing.expectEqualStrings("background", interactive.topic);
    try std.testing.expectEqual(types.NoticeTone.information, interactive.tone);
    try std.testing.expectEqualStrings("Command #1 started. Log: /tmp/run.log", interactive.body);
}

test "worker bridge deps forward UI operations" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    const prompt = types.UserTurn{ .text = @constCast("prompt"), .images = &.{} };
    const lifecycle_id = types.ToolLifecycleId{ .turn_id = 7, .call_id = "command-7" };
    app.terminal.alternate_screen_owner = .active;
    const lifecycle_transition = try deps.tool_lifecycle.apply(
        app.alloc,
        .{ .authoritative_started = .{
            .id = .{ .turn_id = 8, .call_id = "read-8" },
            .reconciles_provisional_call_id = null,
            .tool_name = "read_file",
            .activity_kind = .read,
        } },
    );
    try std.testing.expectEqual(
        types.ToolActivityKind.read,
        lifecycle_transition.applied_activity_kind.?,
    );
    try std.testing.expect(lifecycle_transition.focus_changed());
    try std.testing.expectEqual(@as(usize, 1), app.shell.preserved_anchor_apply_count);
    try std.testing.expectEqual(@as(usize, 1), deps.tool_lifecycle.snapshot().active_tool_count);
    const terminal_transition = try deps.tool_lifecycle.apply(
        app.alloc,
        .{ .terminal = .{
            .id = .{ .turn_id = 8, .call_id = "read-8" },
            .outcome = .{ .kind = .completed, .summary = "Read file" },
        } },
    );
    try std.testing.expectEqualStrings(
        "read_file",
        terminal_transition.terminal_record.?.tool_name.?,
    );
    try std.testing.expectEqual(@as(usize, 0), terminal_transition.snapshot.active_tool_count);
    try deps.tool_lifecycle.finish_batch(app.alloc);
    try deps.write_user_prompt(deps.ctx, prompt);
    try deps.append_text(deps.ctx, "assistant");
    try deps.semantic_notice(deps.ctx, .{
        .topic = "context",
        .tone = .warning,
        .body = "context-warning",
        .visibility = .full_only,
    });
    try std.testing.expectEqualStrings("context", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.warning, app.last_notice_tone);
    try std.testing.expectEqual(types.NoticeVisibility.full_only, app.last_notice_visibility);
    try std.testing.expect(app.last_notice_record);
    try deps.command_output(deps.ctx, lifecycle_id, .stdout, "cmd");
    try deps.command_output_complete(deps.ctx, lifecycle_id);
    try deps.diff_block(deps.ctx, .{
        .preview = try std.heap.c_allocator.dupe(u8, "diff preview"),
    });
    _ = try deps.append_history_turn(deps.ctx, .{ .turn = .{ .compacted_summary = .{
        .summary = @constCast("summary"),
        .removed_turn_count = 1,
        .compaction_count = 1,
    } }, .summary = .{
        .thinking_duration_ms = 15_000,
        .turn_duration_ms = 130_000,
        .token_progress = .{ .input_tokens = 10_000, .output_tokens = 5_000 },
    } });
    try deps.session_grant(deps.ctx, .{ .tool_name = @constCast("read_file"), .target_path = @constCast("/tmp/a"), .shell_epoch = 0 });
    try deps.error_text(deps.ctx, .{
        .topic = "system",
        .tone = .@"error",
        .body = "err",
    });
    try std.testing.expectEqualStrings("system", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_notice_tone);

    try std.testing.expectEqual(@as(usize, 1), app.user_prompt_count);
    try std.testing.expectEqualStrings("assistant", app.pacer.text.items);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_count);
    try std.testing.expectEqual(@as(usize, 1), app.command_output_complete_count);
    try std.testing.expectEqual(@as(u64, 7), app.last_command_output_lifecycle_turn_id.?);
    try std.testing.expectEqualStrings("command-7", app.last_command_output_lifecycle_call_id);
    try std.testing.expectEqual(@as(u64, 7), app.last_command_output_complete_lifecycle_turn_id.?);
    try std.testing.expectEqualStrings("command-7", app.last_command_output_complete_lifecycle_call_id);
    try std.testing.expectEqual(@as(usize, 1), app.diff_register_count);
    try std.testing.expectEqual(@as(usize, 1), app.history_append_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_append_count);
    try std.testing.expectEqual(@as(u64, 5_000), app.last_summary.?.token_progress.output_tokens);
    try std.testing.expectEqual(@as(usize, 1), app.grant_count);
    try std.testing.expect(std.mem.find(u8, app.transcript.items, "err") != null);
    try std.testing.expectEqualStrings("system", app.last_notice_topic.items);
    try std.testing.expectEqual(types.NoticeTone.@"error", app.last_notice_tone);
    try std.testing.expectEqual(types.NoticeVisibility.compact_and_full, app.last_notice_visibility);
}

test "worker bridge binds model picker callback to current completion selection" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    var projected: [32][]const u8 = undefined;
    try std.testing.expectEqual(
        @as(usize, 1),
        input_completion_runtime.CompletionRuntime(FakeApp).modelColumn(&app, "", &projected).index,
    );
    try std.testing.expect(app.shell.render_requests.hasReason(.footer));
}

test "a worker's model picker that runs out of memory gives back the draft it set aside and lets go of its agent" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    // The main agent's worker opens the picker for the model in use, and a
    // subagent's worker opens it for that subagent's model.
    for ([_]bool{ false, true }) |subagent| {
        // Each allocation the open makes is refused once, in turn.
        var fail_index: usize = 0;
        while (true) : (fail_index += 1) {
            var once: testing_allocator.OneShotFailure = .{ .child = testing_allocator.no_resize, .fail_index = std.math.maxInt(usize) };
            const alloc = once.allocator();
            var app = FakeApp.init(alloc);
            defer app.deinit();
            app.model_completion_values = &completions;
            try app.selected_model.appendSlice(alloc, current_model);
            const asker = if (subagent) app.hosted(.subagent) else (&app).agent();
            try app.input_runtime.textReplacementState().replace(alloc, "keep my draft");
            once.fail_index = once.index + fail_index;
            const deps = Bindings(FakeApp).workerEventHandlers(asker);

            const result = deps.open_model_picker(deps.ctx);
            if (result) |_| {} else |err| try std.testing.expectEqual(error.OutOfMemory, err);

            // The draft waits aside only while the picker holds the composer,
            // and is in the composer otherwise, with no agent the picker serves.
            if (app.input_runtime.modelPickerHoldingDraft()) |picker| {
                try std.testing.expect(picker == .agent_choice);
                try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
                try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
            } else {
                try std.testing.expectEqualStrings("keep my draft", app.input_runtime.edit_state.input.items);
                try std.testing.expect(app.model_choice_target == null);
            }
            if (!once.induced) {
                try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
                try std.testing.expect(app.model_choice_target == asker);
                break;
            }
        }
    }
}

test "worker bridge model picker callback stays out of the borrowed composer" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    // The borrowed composer stays empty for the catalog menu's query box.
    try std.testing.expectEqualStrings("", app.input_runtime.edit_state.input.items);
    try std.testing.expect(app.input_runtime.model_picker_draft != null);
    try std.testing.expect(app.model_choice_target == null);
}

test "worker bridge model picker callback over a Ctrl+P picker serves a subagent and gives the draft back first" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    const subagent = app.hosted(.subagent);
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
    try app.input_runtime.textReplacementState().replace(app.alloc, "pro");
    const deps = Bindings(FakeApp).workerEventHandlers(subagent);

    try deps.open_model_picker(deps.ctx);

    try std.testing.expect(app.model_choice_target == subagent);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("typed draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "worker bridge model picker callback serves a later instance's worker, over a Ctrl+P picker too" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    for ([_]bool{ false, true }) |over_ctrl_p| {
        var app = FakeApp.init(std.testing.allocator);
        defer app.deinit();
        app.model_completion_values = &completions;
        try app.selected_model.appendSlice(app.alloc, current_model);
        // A later instance, not on screen, keeps its own model; the first
        // instance's Ctrl+P picker serves only the agent on screen.
        const later = app.hosted(.instance);
        try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
        if (over_ctrl_p) {
            app.input_runtime.setDraftAsideForModelPicker(.ctrl_p);
            try app.input_runtime.textReplacementState().replace(app.alloc, "pro");
        }
        const deps = Bindings(FakeApp).workerEventHandlers(later);

        try deps.open_model_picker(deps.ctx);

        try std.testing.expect(app.model_choice_target == later);
        try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
        try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
        try std.testing.expectEqualStrings("typed draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    }
}

test "worker bridge model picker callback stays out of a card's model picker" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);
    try app.input_runtime.textReplacementState().replace(app.alloc, "typed draft");
    app.input_runtime.setDraftAsideForModelPicker(.agent_choice);
    try app.input_runtime.textReplacementState().replace(app.alloc, "/model pro");
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    // The open picker keeps its query, and the draft it set aside stays.
    try std.testing.expectEqualStrings("/model pro", app.input_runtime.edit_state.input.items);
    try std.testing.expectEqualStrings("typed draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
}

test "B1829 T5: workerBridgeOpenModelPicker closes /usage, clears query, and restores usage_draft into model_picker_draft" {
    const current_model = "anthropic/claude-opus-4.8";
    const completions = [_][]const u8{
        "provider/model-0",
        current_model,
    };
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    app.model_completion_values = &completions;
    try app.selected_model.appendSlice(app.alloc, current_model);

    try app.input_runtime.textReplacementState().replace(app.alloc, "keep my draft");
    app.input_runtime.stashUsageDraft();
    app.input_runtime.usage_menu.active = true;
    try app.input_runtime.textReplacementState().replace(app.alloc, "op");
    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());

    try deps.open_model_picker(deps.ctx);

    try std.testing.expect(!app.input_runtime.usage_menu.active);
    try std.testing.expect(app.input_runtime.usage_draft == null);
    try std.testing.expect(app.input_runtime.modelPickerHoldingDraft() == .agent_choice);
    try std.testing.expectEqualStrings("keep my draft", app.input_runtime.model_picker_draft.?.draft.edit.input.items);
    try std.testing.expectEqualStrings("/model ", app.input_runtime.edit_state.input.items);
}

test "workerBridgeAppendText enqueues text without producer-owned gap mutation" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try deps.append_text(deps.ctx, "hello");

    try std.testing.expectEqualStrings("hello", app.pacer.text.items);
}

test "worker bridge exposes assistant text drain separately from semantic notice" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try deps.append_text(deps.ctx, "partial output");
    try std.testing.expectEqual(
        app_worker_runtime.AssistantTextDrainResult.drained,
        try deps.drain_assistant_text(deps.ctx),
    );
    try deps.semantic_notice(deps.ctx, .{
        .topic = "system",
        .tone = .neutral,
        .body = "notice",
    });

    try std.testing.expectEqual(@as(usize, 1), app.pacer.flush_count);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.text.items.len);
}

test "worker bridge history append fallback updates runtime history" {
    const alloc = std.testing.allocator;
    var app = NoOverridePersistentApp{ .alloc = alloc };
    defer app.deinit();

    const deps = Bindings(NoOverridePersistentApp).workerEventHandlers((&app).agent());
    const turn = try session_runtime.makeAssistantTurn(alloc, "persist me", "saved");
    defer session_runtime.freeHistoryTurn(alloc, turn);

    _ = try deps.append_history_turn(deps.ctx, .{ .turn = turn });

    try std.testing.expectEqual(@as(usize, 1), app.agent().session.historyLen());
    try std.testing.expectEqualStrings(
        "persist me",
        app.agent().session.agent.history.items[0].assistant.user.text,
    );
    try std.testing.expectEqualStrings(
        "saved",
        app.agent().session.agent.history.items[0].assistant.assistant,
    );
}

test "agentAskDailyLimit formats question and options per route with no retry" {
    const alloc = std.testing.allocator;
    var app = FakeApp.init(alloc);
    defer app.deinit();
    const deps = Bindings(FakeApp).agentRuntimeDeps(&app, (&app).agent());
    const ask = deps.ask_daily_limit.?;

    // Plan route: one monthly allowance for every Gemini model, so no other model.
    app.agent().worker.recovery_reply = "Use a Gemini API key";
    const plan_choice = try ask(deps.ctx, .{ .model = "gemini-4-hydrogen", .on_google_plan = true });
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.use_api_key, plan_choice);
    try std.testing.expectEqualStrings(
        "Monthly Google AI Ultra plan allowance used up. What should fx do?",
        app.agent().worker.recovery_question.items,
    );
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.recovery_options.items.len);
    try std.testing.expectEqualStrings("Use a Gemini API key", app.agent().worker.recovery_options.items[0]);
    try std.testing.expectEqualStrings("Switch provider", app.agent().worker.recovery_options.items[1]);
    try std.testing.expectEqualStrings("Cancel this turn", app.agent().worker.recovery_options.items[2]);
    app.agent().worker.recovery_reply = "Switch to another model";
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.cancel, try ask(deps.ctx, .{ .model = "gemini-4-hydrogen", .on_google_plan = true }));

    // API key route: a daily quota per model, so another model, and no key.
    app.agent().worker.recovery_reply = "Switch to another model";
    const key_choice = try ask(deps.ctx, .{ .model = "gemini-4-hydrogen" });
    try std.testing.expectEqual(agent_runtime.DailyLimitChoice.switch_model, key_choice);
    try std.testing.expectEqualStrings(
        "Daily limit reached for gemini-4-hydrogen. What should fx do?",
        app.agent().worker.recovery_question.items,
    );
    try std.testing.expectEqual(@as(usize, 3), app.agent().worker.recovery_options.items.len);
    try std.testing.expectEqualStrings("Switch to another model", app.agent().worker.recovery_options.items[0]);
    try std.testing.expectEqualStrings("Switch provider", app.agent().worker.recovery_options.items[1]);
    try std.testing.expectEqualStrings("Cancel this turn", app.agent().worker.recovery_options.items[2]);
}

test "eb03: copyOwnedSteering preserves input_id across arena copy" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const owned = try std.heap.c_allocator.alloc(worker_runtime.SteeringMessage, 2);
    owned[0] = .{
        .text = try std.heap.c_allocator.dupe(u8, "first"),
        .author = .user,
        .input_id = 77,
    };
    owned[1] = .{
        .text = try std.heap.c_allocator.dupe(u8, "second"),
        .author = .child,
        .input_id = null,
    };

    const copied = try Bindings(FakeApp).copyOwnedSteering(arena, owned);
    try std.testing.expectEqual(@as(usize, 2), copied.len);
    try std.testing.expectEqualStrings("first", copied[0].text);
    try std.testing.expectEqual(@as(?u64, 77), copied[0].input_id);
    try std.testing.expectEqualStrings("second", copied[1].text);
    try std.testing.expectEqual(@as(?u64, null), copied[1].input_id);
}

test "eb03: buildWorkerDeps wires withdraw_accepted_input only when v2 session is active" {
    const alloc = std.testing.allocator;
    const session_adapter = @import("../session/session_adapter.zig");
    const session_codec = @import("../session/session_codec.zig");

    const CallbackSessionApp = struct {
        alloc: Allocator,
        main_agent: agents.Agent = .{},
        shell: FakeShell = .{},
        pacer: FakePacer = .{},
        selected_model: std.ArrayList(u8) = .empty,

        pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
            return &self.main_agent;
        }
        fn appendRuntimeContextMessage(_: *@This(), _: anytype, _: Allocator, _: []const u8, _: *std.ArrayList(ChatMessage)) !void {}
        pub fn validateToolCallTexts(_: *@This(), _: anytype, arena: Allocator, call: ToolCall) !agent_runtime.ToolCallValidationTexts {
            return .{ .result = .{ .failure = try arena.print("invalid {s}", .{call.name}) } };
        }
        fn checkToolAvailability(_: *@This(), _: anytype, _: Allocator, _: ToolCall) !?[]const u8 {
            return null;
        }
        fn requestToolPermissionSyncWithAdvertised(_: *@This(), _: anytype, _: Allocator, _: ToolCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: ?agent_runtime.LivePermissionRevalidation, _: []const []const u8, _: ?[]const u8) !command_admission.PermissionOutcome {
            return .{ .decision = .once, .execution_authority = .ordinary };
        }
        fn requestPreparedFileMutationPermissionSyncWithAdvertised(_: *@This(), _: anytype, _: Allocator, _: ToolCall, _: *tool_admission.PreparedFileMutationCall, _: permission_auto_classifier.ReviewTurnContext, _: PermissionMode, _: []const PermissionGrant, _: ?agent_runtime.LiveToolAuthority, _: []const []const u8) !command_admission.PermissionOutcome {
            return .{ .decision = .once, .execution_authority = .ordinary };
        }
        fn resolveUnselectedMcpTool(_: *@This(), _: anytype, _: Allocator, _: []const u8) !?tool_mcp_runtime.SelectedTool {
            return null;
        }
        fn describeToolActionWithAdvertised(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
            return arena.dupe(u8, "");
        }
        fn describeToolActionCompletedWithAdvertised(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: []const []const u8) ![]const u8 {
            return arena.dupe(u8, "");
        }
        fn describeToolActionDeniedWithAdvertised(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: ?[]const u8, _: []const u8, _: []const []const u8) ![]const u8 {
            return arena.dupe(u8, "");
        }
        fn permissionTargetForCallWithAdvertised(_: *@This(), _: anytype, arena: Allocator, _: ToolCall, _: []const []const u8) ![]const u8 {
            return arena.dupe(u8, "");
        }
        fn executeToolCallWithAdvertised(_: *@This(), _: anytype, _: agent_runtime.ToolExecutionRequest) !ToolExecutionResult {
            return .{ .model_output = "" };
        }
        fn publishCommittedFileHandoff(_: *@This(), _: anytype, _: types.CommittedFilePresentation) !void {}
        fn propagateHistoryTurn(_: *@This(), _: anytype, _: types.HistoryTurn) !void {}
        fn recordHistoryOutcome(_: *@This(), _: anytype, _: agent_runtime.HistoryOutcome) void {}
        fn writeUserPromptCard(_: *@This(), _: anytype, _: types.UserTurn) !void {}
        fn writeTranscript(_: *@This(), _: []const u8, _: bool) !void {}
        pub fn writeDomainNotice(_: *@This(), _: types.SemanticNotice, _: bool) !void {}
        fn pacerCallbacks(_: *@This()) void {}
        fn writeCommandOutputChunk(_: *@This(), _: command_output_content.Stream, _: []const u8, _: bool) !void {}
        fn flushCommandOutputSummary(_: *@This(), _: bool) !void {}
        fn formatToolExecutionErrorForAgent(_: *@This(), arena: Allocator, _: []const u8, err: anyerror) ![]const u8 {
            return arena.dupe(u8, @errorName(err));
        }
    };

    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const store_ptr = try alloc.create(session_adapter.Store);
    store_ptr.* = try session_adapter.Store.open(alloc, root);

    var app = CallbackSessionApp{ .alloc = alloc };
    app.agent().session_persistence.v2_store = store_ptr;
    defer {
        app_session_runtime.Runtime(CallbackSessionApp).deinitPersistence(&app, app.agent());
        // What that end handed off, and the store it reads through, end with the test.
        session_persistence.awaitHandedOffTasks(null);
        session_persistence.expectNoHandedOffTasksForTest();
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().managed_executions.deinit();
        app.shell.lifecycle.deinit(alloc);
        app.pacer.deinit(alloc);
        app.selected_model.deinit(alloc);
    }

    const without_session = Bindings(CallbackSessionApp).agentRuntimeDeps(&app, app.agent());
    try std.testing.expect(without_session.withdraw_accepted_input == null);

    const prefs = session_codec.DurableSessionPreferences{
        .provider = model_provider.ProviderId.gateway,
        .model = @constCast("m"),
        .effort = .auto,
        .fast_mode = false,
    };
    const v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
        .preferences = prefs,
        .language = types.ConversationLanguage.default(),
        .permission_state = .{},
    });
    app.agent().session_persistence.v2 = v2;

    const with_session = Bindings(CallbackSessionApp).agentRuntimeDeps(&app, app.agent());
    try std.testing.expect(with_session.withdraw_accepted_input != null);
    const input_id = try v2.recordInputAccepted("restored prompt");
    try with_session.withdraw_accepted_input.?(with_session.ctx, input_id);

    var pending = try v2.pendingAcceptedInputs(alloc);
    defer pending.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), pending.ids.len);
}

const PacerKeyEntryApp = struct {
    main_agent: struct {
        stream: types.StreamState = .{},
    } = .{},
    auth: struct {
        api_key_inline: bool = false,

        pub fn apiKeyEntryActive(_: *const @This()) bool {
            return true;
        }

        pub fn pickerView(self: *const @This()) struct { active: bool, stage: auth_runtime.PickerStage, api_key_inline: bool } {
            return .{ .active = true, .stage = .api_key, .api_key_inline = self.api_key_inline };
        }
    } = .{},
};

test "pacerPausedByPrompt pauses for a key entry only while it shows" {
    const pausedByPrompt = Bindings(PacerKeyEntryApp).pacerPausedByPrompt;
    var app: PacerKeyEntryApp = .{};
    try std.testing.expect(pausedByPrompt(&app, &app.main_agent));
    // A turn that does not wait for the sign-in hides the picker's key
    // entry (`composer_menu.SignInPicker.place`), so the turn's text goes on.
    app.main_agent.stream.active = true;
    try std.testing.expect(!pausedByPrompt(&app, &app.main_agent));
    // The composer's key field shows under any turn.
    app.auth.api_key_inline = true;
    try std.testing.expect(pausedByPrompt(&app, &app.main_agent));
}

test "workerBridgeDrainAssistantText flushes pending output immediately without blocking" {
    var app = FakeApp.init(std.testing.allocator);
    defer app.deinit();
    try app.pacer.enqueue(std.testing.allocator, "pending reply");

    const deps = Bindings(FakeApp).workerEventHandlers((&app).agent());
    try std.testing.expectEqual(
        app_worker_runtime.AssistantTextDrainResult.drained,
        try deps.drain_assistant_text(deps.ctx),
    );
    try std.testing.expectEqual(@as(usize, 1), app.pacer.flush_count);
    try std.testing.expectEqual(@as(usize, 0), app.pacer.text.items.len);
}

const CommitSplitTestApp = struct {
    const session_adapter = @import("../session/session_adapter.zig");
    const session_codec = @import("../session/session_codec.zig");
    const tool_dispatch = @import("../tooling/tool_dispatch.zig");
    const tool_set_contract = @import("../tooling/tool_set.zig");
    const builtin_tools = @import("../../builtins/tools.zig");

    alloc: Allocator,
    workspace_root: []const u8,
    main_agent: struct {
        total_input_tokens: u64 = 0,
        total_output_tokens: u64 = 0,
        total_web_search_requests: u64 = 0,
        session: session_runtime.SessionRuntime = .{ .max_history_turns = 8 },
        session_persistence: app_session_runtime.Persistence = .{},
        worker: worker_runtime.WorkerRuntime = .{},
        stream: types.StreamState = .{},
        approval_prompt: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncRequest(_: *@This(), _: Allocator, _: anytype) !bool {
                return false;
            }
            pub fn syncReview(_: *@This(), _: anytype) bool {
                return false;
            }
        } = .{},
        question_prompt: struct {
            pub fn isActive(_: *const @This()) bool {
                return false;
            }
            pub fn syncFrom(_: *@This(), _: Allocator, _: anytype) !void {}
            pub fn discard(_: *@This(), _: Allocator, _: []const u8) void {}
        } = .{},
        change_tracker: change_tracker_mod.ChangeTracker = .{},
    } = .{},
    input_runtime: core_input_runtime.Runtime = .{},
    shell: transcript_runtime.TranscriptRuntime = .{},
    pacer: assistant_pacer.AssistantPacer = .{},
    metrics: types.Metrics = .{},
    permission_state: struct {
        authority_mutex: std.Io.Mutex = .init,
    } = .{},
    summary_presentations: usize = 0,
    notifications_finished: usize = 0,
    notice_count: usize = 0,
    fail_presentation: bool = false,
    commit_attempts: usize = 0,
    second_turn: ?types.HistoryTurn = null,

    pub fn appendFinishedPromptDeferringNotice(self: *@This(), finished: types.FinishedPrompt) !?anyerror {
        self.commit_attempts += 1;
        if (self.commit_attempts == 1) {
            if (self.second_turn) |turn| {
                try self.agent().worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = turn } });
            }
        }
        return app_session_runtime.Runtime(@This()).appendFinishedPromptDeferringNotice(self, self.agent(), finished);
    }

    pub fn agent(self: anytype) @TypeOf(&self.main_agent) {
        return &self.main_agent;
    }

    pub fn toolRegistry(_: *@This(), _: anytype) tool_dispatch.Registry {
        return .{};
    }

    pub fn toolAdvertisementSet(_: *const @This(), _: anytype) tool_set_contract.ToolSet {
        return builtin_tools.advertisement_set;
    }

    pub fn notificationPresentationFinished(self: *CommitSplitTestApp) void {
        self.notifications_finished += 1;
    }

    pub fn finishPromptPresentation(self: *CommitSplitTestApp, presentation: assistant_pacer.DeferredPresentation) assistant_pacer.FinishResult {
        if (presentation.summary != null) self.summary_presentations += 1;
        if (self.fail_presentation) return .{ .presentation_failed = error.OutOfMemory };
        return Bindings(CommitSplitTestApp).finishPromptPresentation(self, presentation);
    }

    fn pacerEmit(ctx: *anyopaque, text: []const u8) anyerror!void {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        _ = try self.shell.streamAssistantChunk(self.alloc, &self.metrics, text);
    }

    fn pacerFinish(ctx: *anyopaque, presentation: assistant_pacer.DeferredPresentation) anyerror!assistant_pacer.FinishResult {
        const self: *CommitSplitTestApp = @ptrCast(@alignCast(ctx));
        return self.finishPromptPresentation(presentation);
    }

    pub fn pacerCallbacks(self: *CommitSplitTestApp) assistant_pacer.TickCallbacks {
        return .{
            .emit_ctx = self,
            .emit_fn = pacerEmit,
            .finish_ctx = self,
            .finish_fn = pacerFinish,
        };
    }

    pub fn writeUserPromptCard(_: *@This(), _: anytype, _: types.UserTurn) !void {}
    pub fn writeTranscript(_: *@This(), _: []const u8, _: bool) !void {}
    pub fn writeDomainNotice(self: *@This(), notice: types.SemanticNotice, record: bool) !void {
        self.notice_count += 1;
        try self.shell.writeNotice(self.alloc, &self.metrics, notice, record);
    }
    pub fn writeCommandOutputChunk(_: *@This(), _: command_output_content.Stream, _: []const u8, _: bool) !void {}
    pub fn flushCommandOutputSummary(_: *@This(), _: bool) !void {}
    pub fn allowToolForSession(_: *@This(), _: anytype, _: []const u8, _: []const u8, _: u64) !void {}
    pub fn registerAndEmitDiffBlock(_: *@This(), _: anytype, payload: diff_mod.DiffEntryPayload) !void {
        diff_mod.freeDiffEntryPayload(std.heap.c_allocator, payload);
    }

    fn initWithV2Session(alloc: Allocator, root: []const u8) !CommitSplitTestApp {
        const store_ptr = try alloc.create(session_adapter.Store);
        errdefer alloc.destroy(store_ptr);
        store_ptr.* = try session_adapter.Store.open(alloc, root);

        var app = CommitSplitTestApp{ .alloc = alloc, .workspace_root = root };
        app.agent().session_persistence.v2_store = store_ptr;
        const prefs = session_codec.DurableSessionPreferences{
            .provider = model_provider.ProviderId.gateway,
            .model = @constCast("test-model"),
            .effort = .auto,
            .fast_mode = false,
        };
        app.agent().session_persistence.v2 = try session_adapter.Session.create(alloc, store_ptr, root, .app, .{
            .preferences = prefs,
            .language = types.ConversationLanguage.default(),
            .permission_state = .{},
        });
        return app;
    }

    fn deinitAll(self: *CommitSplitTestApp) void {
        app_session_runtime.Runtime(CommitSplitTestApp).deinitPersistence(self, self.agent());
        // What that end handed off, and the store it reads through, end with the test.
        session_persistence.awaitHandedOffTasks(null);
        session_persistence.expectNoHandedOffTasksForTest();
        self.agent().session.deinit(self.alloc);
        self.agent().worker.deinit(std.heap.c_allocator);
        self.agent().change_tracker.deinit(self.alloc);
        self.input_runtime.deinit(self.alloc);
        self.shell.deinit(self.alloc);
        self.pacer.deinit(self.alloc);
    }

    fn countTurnSummaries(self: *const CommitSplitTestApp) usize {
        var count: usize = 0;
        for (self.shell.notebook.entries.items) |entry| {
            switch (entry) {
                .raw_bytes => |raw| if (raw.class == .turn_summary) {
                    count += 1;
                },
                else => {},
            }
        }
        return count;
    }
};

test "finish drained while text is pending commits to session and clears gate immediately, showing summary only after reveal" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const summary: types.TurnSummary = .{
        .thinking_duration_ms = 500,
        .turn_duration_ms = 1_200,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };
    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("save now") },
        .assistant = @constCast("one two three"),
    } };

    agent.stream = .{
        .active = true,
        .phase = .generating,
        .turn_started_ms = 42_000,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("one two three") } });
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = turn,
        .summary = summary,
        .terminal_outcome = .completed,
    } });
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    // Committed to memory, written to v2 session, and commit gate cleared immediately,
    // while presentation remains deferred behind pending pacer text with captured turn timing.
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expect(!agent.worker.commitGateWaitsForCommit());
    try std.testing.expect(app.pacer.hasPending());
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(?i64, 42_000), app.pacer.completedAssistantPresentationStartedMs());
    try std.testing.expectEqual(summary.token_progress, app.pacer.completedAssistantPresentationTokenProgress().?);
    try std.testing.expectEqual(@as(usize, 0), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.countTurnSummaries());

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    {
        agent.session_persistence.v2.?.close();
        agent.session_persistence.v2 = null;
        const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
        defer reopened.close();
        var loaded = try reopened.restore(alloc);
        defer loaded.deinit(alloc);
        try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
        try std.testing.expectEqualStrings("one two three", loaded.history[0].assistant.assistant);
    }

    // Draining the pacer reveals the text and then appends the summary row.
    var now_ns: i128 = 0;
    while (app.pacer.hasPending()) : (now_ns += assistant_pacer.reveal_frame_ns) {
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 1), app.countTurnSummaries());
    try std.testing.expect(app.pacer.deferred_presentation == null);
}

test "clearPacer after a committed deferred finish drops only presentation and the turn stays committed" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("keep committed") },
        .assistant = @constCast("pending answer"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .assistant_presentation = .{ .text = @constCast("pending answer") } });
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = turn,
        .summary = .{ .token_progress = .{ .output_tokens = 9 } },
        .terminal_outcome = .completed,
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());

    app_worker_runtime.Runtime(CommitSplitTestApp).clearPacer(&app, agent, "cancel");

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try std.testing.expectEqual(@as(usize, 0), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.countTurnSummaries());
    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    agent.session_persistence.v2.?.close();
    agent.session_persistence.v2 = null;
    const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
    defer reopened.close();
    var loaded = try reopened.restore(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    try std.testing.expectEqualStrings("pending answer", loaded.history[0].assistant.assistant);
}

test "drain commit failure is attempted once, acknowledges gate once, and preserves second finish gate count" {
    const alloc = testing_allocator.no_resize;
    var app: CommitSplitTestApp = .{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
        .second_turn = .{ .assistant = .{
            .user = .{ .text = @constCast("second") },
            .assistant = @constCast("queued second"),
        } },
    };
    defer app.deinitAll();

    const agent = app.agent();
    agent.worker.enableCommitGate();
    const first_turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("first") },
        .assistant = @constCast("failing first"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{ .turn = first_turn } });
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);

    var failing = std.testing.FailingAllocator.init(alloc, .{ .fail_index = 0 });
    app.alloc = failing.allocator();
    defer app.alloc = alloc;

    try std.testing.expectError(
        error.OutOfMemory,
        app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent)),
    );

    try std.testing.expectEqual(@as(usize, 1), app.commit_attempts);
    try std.testing.expectEqual(@as(u32, 1), agent.worker.unacknowledged_finishes);
}

test "immediate presentation failure after drain commit traces, keeps turn committed, and does not fail drain" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);
    const trace_path = try std.Io.Dir.path.join(alloc, &.{ root, "immediate-pres-fail.log" });
    defer alloc.free(trace_path);

    debug_trace.resetForTest();
    defer debug_trace.resetForTest();
    try debug_trace.configureForTestWithScopes(alloc, trace_path, "worker");

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    app.fail_presentation = true;
    const agent = app.agent();
    agent.worker.enableCommitGate();

    const turn: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("immediate") },
        .assistant = @constCast("saved reply"),
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = turn,
        .summary = .{ .token_progress = .{ .output_tokens = 7 } },
        .terminal_outcome = .completed,
    } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    try std.testing.expectEqual(@as(usize, 1), agent.session.historyLen());
    try std.testing.expectEqual(@as(u32, 0), agent.worker.unacknowledged_finishes);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 0), app.notifications_finished);
    try std.testing.expect(!app.pacer.hasPending());

    debug_trace.shutdown();
    var file = try std.Io.Dir.openFileAbsolute(io_mod.getIo(), trace_path, .{});
    defer file.close(io_mod.getIo());
    const trace = try io_mod.readFileToEnd(alloc, &file, 64 * 1024);
    defer alloc.free(trace);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, trace, "immediate finish presentation failed"));

    const session_id = try alloc.dupe(u8, agent.session_persistence.v2.?.id());
    defer alloc.free(session_id);
    agent.session_persistence.v2.?.close();
    agent.session_persistence.v2 = null;
    const reopened = try CommitSplitTestApp.session_adapter.Session.resumeSession(alloc, agent.session_persistence.v2_store.?, .{ .id = session_id }, root, .app);
    defer reopened.close();
    var loaded = try reopened.restore(alloc);
    defer loaded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), loaded.history.len);
    try std.testing.expectEqualStrings("saved reply", loaded.history[0].assistant.assistant);
}

test "empty assistant tail clear with idle pacer does not block provisional tool lifecycle drain" {
    const alloc = std.testing.allocator;
    var app = CommitSplitTestApp{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
    };
    defer {
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().change_tracker.deinit(alloc);
        app.input_runtime.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
    }

    const agent = app.agent();
    const empty_events = try std.heap.c_allocator.alloc(assistant_presentation.Event, 0);
    try agent.worker.pushEvent(std.heap.c_allocator, .{
        .assistant_presentation = .{ .assistant_tail = .{ .events = empty_events, .queued_ns = io_mod.nanoTimestamp() } },
    });
    const call_id = try std.heap.c_allocator.dupe(u8, "approval-cancel-resize");
    const tool_name = try std.heap.c_allocator.dupe(u8, "shell");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .tool_lifecycle = &.{ .provisional = .{
        .id = .{ .turn_id = 2, .call_id = call_id },
        .tool_name = tool_name,
        .activity_kind = .command,
    } } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), agent.worker.worker_events.pending().len);
    try std.testing.expectEqual(@as(usize, 1), app.shell.notebook.entries.items.len);
}

test "word steps the worker queued a reveal window ago show at once, so the tool row after them does not wait" {
    const alloc = std.testing.allocator;
    var app = CommitSplitTestApp{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
    };
    defer {
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().change_tracker.deinit(alloc);
        app.input_runtime.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
    }
    const agent = app.agent();
    const worker_alloc = std.heap.c_allocator;
    const word_steps = 20;
    const queued_ns = io_mod.nanoTimestamp() - 3 * std.time.ns_per_s;
    var tail_text = "open line".*;
    var tail = [_]assistant_presentation.Event{.{ .text = &tail_text }};
    for (0..word_steps) |_| {
        try agent.worker.pushEvent(worker_alloc, .{ .assistant_presentation = .{ .text = @constCast("word ") } });
        try agent.worker.pushEvent(worker_alloc, .{ .assistant_presentation = .{ .assistant_tail = .{
            .events = &tail,
            .queued_ns = queued_ns,
        } } });
    }
    try agent.worker.pushEvent(worker_alloc, .{ .tool_lifecycle = &.{ .provisional = .{
        .id = .{ .turn_id = 2, .call_id = "call_after_words" },
        .tool_name = "shell",
        .activity_kind = .command,
    } } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), agent.worker.worker_events.pending().len);
}

test "freshly queued words and tail flush at once before a tool row without waiting" {
    const alloc = std.testing.allocator;
    var app = CommitSplitTestApp{
        .alloc = alloc,
        .workspace_root = "/tmp/workspace",
    };
    defer {
        app.agent().session.deinit(alloc);
        app.agent().worker.deinit(std.heap.c_allocator);
        app.agent().change_tracker.deinit(alloc);
        app.input_runtime.deinit(alloc);
        app.shell.deinit(alloc);
        app.pacer.deinit(alloc);
    }
    const agent = app.agent();
    const worker_alloc = std.heap.c_allocator;
    var tail_text = "open line".*;
    var tail = [_]assistant_presentation.Event{.{ .text = &tail_text }};
    try agent.worker.pushEvent(worker_alloc, .{ .assistant_presentation = .{ .text = @constCast("word one two three ") } });
    try agent.worker.pushEvent(worker_alloc, .{ .assistant_presentation = .{ .assistant_tail = .{
        .events = &tail,
        .queued_ns = io_mod.nanoTimestamp() + 60 * std.time.ns_per_s,
    } } });
    try agent.worker.pushEvent(worker_alloc, .{ .tool_lifecycle = &.{ .provisional = .{
        .id = .{ .turn_id = 2, .call_id = "call_immediate_boundary" },
        .tool_name = "shell",
        .activity_kind = .command,
    } } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(&app, agent, Bindings(CommitSplitTestApp).workerEventHandlers(agent));

    try std.testing.expect(!app.pacer.hasPending());
    try std.testing.expectEqual(@as(usize, 0), agent.worker.worker_events.pending().len);
    try std.testing.expectEqual(@as(usize, 2), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(std.mem.find(u8, app.shell.notebook.entries.items[0].assistant_turn.segments.text.items, "word one two three ") != null);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .raw_bytes);
    try std.testing.expect(app.shell.notebook.entries.items[1].raw_bytes.class == .tool_status);
}

test "save failure during pending paced reply defers save-failure notice until reply finishes" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    try app.pacer.enqueue(alloc, "LONG_UNSAVED_START unsaved LONG_UNSAVED_END\n");
    var evidence = [_]types.FileEvidence{.{
        .path = @constCast(""),
        .tool_call_id = @constCast("call_poison"),
        .tool_name = @constCast("grep_files"),
        .action = .search,
        .status = .success,
    }};
    const poisoned: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("disk full") },
        .assistant = @constCast("LONG_UNSAVED_START unsaved LONG_UNSAVED_END\n"),
        .execution = .{ .files = evidence[0..] },
    } };
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 500 },
    } });

    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );

    try std.testing.expectEqual(
        @as(?anyerror, error.InvalidConversationEvent),
        agent.session_persistence.shutdown_failure,
    );
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expectEqual(@as(usize, 0), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.pacer.hasPending());

    var now_ns: i128 = 10 * std.time.ns_per_ms;
    while (app.pacer.hasPending()) {
        now_ns += 20 * std.time.ns_per_ms;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }

    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
    try std.testing.expectEqual(@as(usize, 3), app.shell.notebook.entries.items.len);
    try std.testing.expect(app.shell.notebook.entries.items[0] == .assistant_turn);
    try std.testing.expect(app.shell.notebook.entries.items[1] == .semantic_notice);
    try std.testing.expect(app.shell.notebook.entries.items[2] == .raw_bytes);
}

test "clearing or superseding a deferred save failure emits its notice exactly once" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try io_mod.dirRealpathAlloc(alloc, tmp.dir, ".");
    defer alloc.free(root);

    var app = try CommitSplitTestApp.initWithV2Session(alloc, root);
    defer app.deinitAll();
    const agent = app.agent();
    agent.worker.enableCommitGate();

    var evidence = [_]types.FileEvidence{.{
        .path = @constCast(""),
        .tool_call_id = @constCast("call_poison"),
        .tool_name = @constCast("grep_files"),
        .action = .search,
        .status = .success,
    }};
    const poisoned: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("disk full") },
        .assistant = @constCast("pending text\n"),
        .execution = .{ .files = evidence[0..] },
    } };
    const clean: types.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("second") },
        .assistant = @constCast("clean reply\n"),
    } };

    // 1. clearPacer emits the dropped save-failure notice once.
    try app.pacer.enqueue(alloc, "pending text\n");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 200 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 0), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);

    app_worker_runtime.Runtime(CommitSplitTestApp).clearPacer(&app, agent, "cancel");
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation == null);
    try app.pacer.tick(alloc, 30 * std.time.ns_per_ms, app.pacerCallbacks());
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);

    // 2. Superseding an older deferred finish emits its save-failure notice once.
    try app.pacer.enqueue(alloc, "more pending text\n");
    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = poisoned,
        .summary = .{ .turn_duration_ms = 200 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 1), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);

    try agent.worker.pushEvent(std.heap.c_allocator, .{ .finish_prompt = &.{
        .turn = clean,
        .summary = .{ .turn_duration_ms = 100 },
    } });
    try app_worker_runtime.Runtime(CommitSplitTestApp).tick(
        &app,
        agent,
        Bindings(CommitSplitTestApp).workerEventHandlers(agent),
    );
    try std.testing.expectEqual(@as(usize, 2), app.notice_count);
    try std.testing.expect(app.pacer.deferred_presentation != null);
    try std.testing.expect(app.pacer.deferred_presentation.?.save_failure == null);

    var now_ns: i128 = 30 * std.time.ns_per_ms;
    while (app.pacer.hasPending()) {
        now_ns += 20 * std.time.ns_per_ms;
        try app.pacer.tick(alloc, now_ns, app.pacerCallbacks());
    }
    try std.testing.expectEqual(@as(usize, 2), app.notice_count);
    try std.testing.expectEqual(@as(usize, 1), app.summary_presentations);
}
