//! The provider and model an ACP session runs and saves, and the speeds a
//! new session runs at: the rule's one owner, for `session/new`,
//! `session/load` and `session/resume`, and for the start model `initialize`
//! puts the launch workspace on. `choose` runs first and may refuse, before
//! the request changes anything; `finish` runs once the team's Token Pass
//! answer is known and names the start model for a session that nothing
//! chose a model for, and the speeds (`runSpeeds`). All are pure: the server
//! reads the flags, the environment, the saved pair and the settings, and
//! passes them in (`server.planSessionPair`, `server.speedInputs`).
//!
//! The rule follows `fx ask` and the terminal, where a run in workspace W
//! takes, first that applies: the provider from `--provider`, FX_PROVIDER,
//! the saved pair, W's settings, AI Gateway; the model from `--model`,
//! FX_MODEL, the saved pair, W's `models`, the provider's own default (for
//! AI Gateway the Token Pass start model when nothing chose the model); the
//! speeds from the settings, then `--fast` or `--no-fast` and `--ultrafast`
//! or `--no-ultrafast`, and a Token Pass start model turns off each speed
//! that no flag set (`cli_ask.zig`). ACP
//! differs on purpose in three places, each named below: a load runs the
//! flags but saves nothing (row A), a new session keeps the provider
//! `initialize` picked (row B), and a new session in the launch workspace
//! keeps the pair `initialize` picked (row D).
const std = @import("std");
const model_provider = @import("../core/config/model_provider.zig");
const model_preferences = @import("../core/config/model_preferences.zig");
const config_runtime = @import("../core/config/config_runtime.zig");
const session_codec = @import("../core/session/session_codec.zig");
const token_pass = @import("../core/gateway/token_pass.zig");

pub const ProviderId = model_provider.ProviderId;

/// Where a value the run chose came from: a flag of `fx acp`, which a new
/// session saves, or the environment, which no session saves.
pub const Origin = enum { flag, env };

pub const RunProvider = struct { id: ProviderId, origin: Origin };

/// What a new session in the launch workspace keeps from `initialize`
/// (row D, open): the model it picked, whether nothing chose it, the model a
/// new session saves before the flags, and the model the settings name for a
/// `--provider` flag's provider.
pub const Initialize = struct {
    model: []const u8,
    start_model: bool,
    seed_model: []const u8,
    flag_provider_model: ?[]const u8,
};

/// The settings a session's pair reads: `initialize`'s pick for a new
/// session in the launch workspace (row D), else the session workspace's
/// merged models.
pub const Workspace = union(enum) {
    launch: Initialize,
    models: *const model_preferences.Preferences,
};

pub const Inputs = struct {
    /// `--provider` or FX_PROVIDER, bound to its connection; null for neither.
    run_provider: ?RunProvider,
    /// `--model` or FX_MODEL; null for neither.
    run_model: ?[]const u8,
    /// A loaded session's own pair; null for a new session.
    saved: ?session_codec.ProviderModel,
    workspace: Workspace,
    /// The provider `initialize` picked, which a new session keeps (row B).
    initialize_provider: ProviderId,
    /// The settings' provider a new session saves before the flags.
    seed_provider: ProviderId,
    /// fx's own AI Gateway model.
    builtin_default: []const u8,
};

/// A model, or the start model a new AI Gateway session takes when nothing
/// chose one, which `finish` names once the team's answer is known.
pub const Model = union(enum) {
    chosen: []const u8,
    start_model,
};

/// The pair a session runs, and for a new session what it saves. Every slice
/// borrows from the inputs.
pub const Choice = struct {
    provider: ProviderId,
    model: Model,
    /// A new session's saved model before the flags; null for a load, which
    /// saves nothing (row A).
    seed_model: ?[]const u8,
    /// The settings' model for a `--provider` flag's provider, which a new
    /// session saves with it; null when the flag is not given or the
    /// settings name none.
    flag_provider_model: ?[]const u8,
};

/// Chooses the pair, or refuses with the not-selected error when the
/// session's provider has no model.
pub fn choose(in: Inputs) config_runtime.ModelSelectionError!Choice {
    const run_provider: ?ProviderId = if (in.run_provider) |value| value.id else null;
    const provider = run_provider orelse if (in.saved) |pair| pair.provider else in.initialize_provider;
    const model: Model = try chooseModel(in, provider, run_provider);
    if (in.saved != null) return .{ .provider = provider, .model = model, .seed_model = null, .flag_provider_model = null };
    const flag_provider: ?ProviderId = if (in.run_provider) |value| (if (value.origin == .flag) value.id else null) else null;
    return switch (in.workspace) {
        .launch => |initialize| .{
            .provider = provider,
            .model = model,
            .seed_model = initialize.seed_model,
            .flag_provider_model = if (flag_provider != null) initialize.flag_provider_model else null,
        },
        .models => |models| .{
            .provider = provider,
            .model = model,
            .seed_model = config_runtime.settingsModelFor(in.builtin_default, models, in.seed_provider, null) catch model_provider.no_model,
            .flag_provider_model = if (flag_provider) |id| config_runtime.settingsModelFor(in.builtin_default, models, id, null) catch null else null,
        },
    };
}

fn chooseModel(in: Inputs, provider: ProviderId, run_provider: ?ProviderId) config_runtime.ModelSelectionError!Model {
    if (in.run_model) |model| return .{ .chosen = model };
    if (run_provider == null) if (in.saved) |pair| {
        if (!session_codec.isNoModel(pair.model)) return .{ .chosen = pair.model };
    };
    switch (in.workspace) {
        .launch => |initialize| return if (initialize.start_model) .start_model else .{ .chosen = initialize.model },
        .models => |models| {
            if (models.get(provider)) |model| return .{ .chosen = model };
            // Nothing chose the model of a new AI Gateway session (row C).
            if (provider == .gateway and in.saved == null) return .start_model;
            return .{ .chosen = try config_runtime.settingsModelFor(in.builtin_default, models, provider, null) };
        },
    }
}

pub const Speeds = struct { fast_mode: bool, ultrafast_mode: bool };

/// What a new session's speeds come from: the settings', with the
/// environment's ultrafast mode, and the speed flags of `fx acp` over them.
pub const SpeedInputs = struct {
    settings: Speeds,
    /// `--fast` (true) or `--no-fast` (false); null for neither.
    fast_flag: ?bool = null,
    /// `--ultrafast` (true) or `--no-ultrafast` (false); null for neither.
    ultrafast_flag: ?bool = null,
};

/// The speeds a new session runs at, as `fx ask` sets them: the settings',
/// then each flag, and turning one speed on turns the other off. A session
/// on the Token Pass default (`token_pass_start`) runs at standard speed,
/// which is all Token Pass credit pays for, unless a flag set the speed.
pub fn runSpeeds(in: SpeedInputs, token_pass_start: bool) Speeds {
    var speeds: Speeds = if (token_pass_start) .{ .fast_mode = false, .ultrafast_mode = false } else in.settings;
    if (in.fast_flag) |on| {
        speeds.fast_mode = on;
        if (on) speeds.ultrafast_mode = false;
    }
    if (in.ultrafast_flag) |on| {
        speeds.ultrafast_mode = on;
        if (on) speeds.fast_mode = false;
    }
    return speeds;
}

/// A session's model and speeds once the team's Token Pass answer is known.
pub const Finished = struct { model: []const u8, speeds: Speeds };

pub fn finish(model: Model, builtin_default: []const u8, has_pass: bool, speeds: SpeedInputs) Finished {
    return switch (model) {
        .chosen => |chosen| .{ .model = chosen, .speeds = runSpeeds(speeds, false) },
        .start_model => .{
            .model = token_pass.startModel(builtin_default, has_pass),
            .speeds = runSpeeds(speeds, has_pass),
        },
    };
}

const testing = std.testing;
const test_builtin = "fx/built-in";

/// One row of the rule table, as `choose` and `finish` see it. Rows carry the
/// PR table's IDs; X rows test edges the table does not list. N7 and L5 are
/// N5 and L4 here, since FX_MODEL and `--model` reach `choose` alike, and N12
/// is N11, since the launch workspace's settings never reach another's. S
/// rows walk the speed flags.
const Row = struct {
    name: []const u8,
    run_provider: ?RunProvider = null,
    run_model: ?[]const u8 = null,
    saved: ?session_codec.ProviderModel = null,
    launch: ?Initialize = null,
    models: []const struct { ProviderId, []const u8 } = &.{},
    initialize_provider: ProviderId = .gateway,
    has_pass: bool = false,
    profile: Speeds = fast,
    speed_flag: SpeedFlag = .none,
    expect: union(enum) {
        /// `speeds`: the speeds the session runs at; null for the profile's.
        pair: struct { provider: ProviderId, model: []const u8, seed: ?[]const u8 = null, flag: ?[]const u8 = null, speeds: ?Speeds = null },
        refused: config_runtime.ModelSelectionError,
    },
};

const fast: Speeds = .{ .fast_mode = true, .ultrafast_mode = false };
const ultrafast: Speeds = .{ .fast_mode = false, .ultrafast_mode = true };
const standard: Speeds = .{ .fast_mode = false, .ultrafast_mode = false };

/// A speed flag of `fx acp`, as its parser sets the two flags
/// (`cli_surface.zig`): `--fast` also sets `--no-ultrafast`, and
/// `--ultrafast` also sets `--no-fast`.
const SpeedFlag = enum {
    none,
    fast,
    no_fast,
    ultrafast,
    no_ultrafast,

    fn inputs(flag: SpeedFlag, settings: Speeds) SpeedInputs {
        return switch (flag) {
            .none => .{ .settings = settings },
            .fast => .{ .settings = settings, .fast_flag = true, .ultrafast_flag = false },
            .no_fast => .{ .settings = settings, .fast_flag = false },
            .ultrafast => .{ .settings = settings, .fast_flag = false, .ultrafast_flag = true },
            .no_ultrafast => .{ .settings = settings, .ultrafast_flag = false },
        };
    }

    /// The profile speed each flag changes, so every row shows the flag win.
    fn profile(flag: SpeedFlag) Speeds {
        return switch (flag) {
            .none, .no_fast, .ultrafast => fast,
            .fast => standard,
            .no_ultrafast => ultrafast,
        };
    }
};

/// Where a speed row's new session starts: on the launch workspace's start
/// model, in another workspace that names its own model while the launch
/// workspace names none, or in another workspace that names none while the
/// launch workspace names one.
const Place = enum { launch_start, other_own, other_start };

fn speedRow(name: []const u8, flag: SpeedFlag, has_pass: bool, place: Place, speeds: Speeds) Row {
    const start_model = if (has_pass) token_pass.default_model else test_builtin;
    return .{
        .name = name,
        .speed_flag = flag,
        .profile = flag.profile(),
        .has_pass = has_pass,
        .launch = if (place == .launch_start) .{ .model = "stale", .start_model = true, .seed_model = test_builtin, .flag_provider_model = null } else null,
        .models = if (place == .other_own) &.{.{ .gateway, "openai/own" }} else &.{},
        .expect = .{ .pair = .{
            .provider = .gateway,
            .model = if (place == .other_own) "openai/own" else start_model,
            .seed = if (place == .other_own) "openai/own" else test_builtin,
            .speeds = speeds,
        } },
    };
}

fn remote() ProviderId {
    return model_provider.parse("remote").?;
}

fn local() ProviderId {
    return model_provider.parse("local").?;
}

test "runSpeeds: a flag that turns one speed on turns the other off, also over the settings and a Token Pass start model" {
    // `fx acp`'s parser sets both flags, so the table never sets one alone.
    try testing.expectEqual(fast, runSpeeds(.{ .settings = ultrafast, .fast_flag = true }, false));
    try testing.expectEqual(ultrafast, runSpeeds(.{ .settings = fast, .ultrafast_flag = true }, false));
    try testing.expectEqual(fast, runSpeeds(.{ .settings = ultrafast, .fast_flag = true }, true));
    try testing.expectEqual(ultrafast, runSpeeds(.{ .settings = fast, .ultrafast_flag = true }, true));
    // A flag that turns a speed off leaves the other to the settings, or to
    // the Token Pass start model, which turns it off.
    try testing.expectEqual(ultrafast, runSpeeds(.{ .settings = ultrafast, .fast_flag = false }, false));
    try testing.expectEqual(standard, runSpeeds(.{ .settings = ultrafast, .fast_flag = false }, true));
    try testing.expectEqual(fast, runSpeeds(.{ .settings = fast, .ultrafast_flag = false }, false));
    try testing.expectEqual(standard, runSpeeds(.{ .settings = fast, .ultrafast_flag = false }, true));
}

test "the session pair rule, row by row" {
    const rows = [_]Row{
        // New sessions in another workspace (`.models`).
        .{ .name = "N2 the workspace's model", .initialize_provider = .codex, .models = &.{.{ .codex, "w-codex" }}, .expect = .{ .pair = .{ .provider = .codex, .model = "w-codex", .seed = "w-codex" } } },
        .{ .name = "N4 --provider takes the workspace's model and saves it", .run_provider = .{ .id = remote(), .origin = .flag }, .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "w-remote", .seed = test_builtin, .flag = "w-remote" } } },
        .{ .name = "N5 --model wins", .run_model = "flag-model", .models = &.{.{ .gateway, "w-gateway" }}, .expect = .{ .pair = .{ .provider = .gateway, .model = "flag-model", .seed = "w-gateway" } } },
        .{ .name = "N6 FX_PROVIDER runs and is not saved", .run_provider = .{ .id = remote(), .origin = .env }, .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "w-remote", .seed = test_builtin } } },
        .{ .name = "N8 --provider with FX_MODEL saves the workspace's model", .run_provider = .{ .id = remote(), .origin = .flag }, .run_model = "env-model", .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "env-model", .seed = test_builtin, .flag = "w-remote" } } },
        .{ .name = "N9 (row B, open) a new session keeps initialize's provider", .initialize_provider = .gateway, .models = &.{.{ remote(), "w-remote" }}, .has_pass = false, .expect = .{ .pair = .{ .provider = .gateway, .model = test_builtin, .seed = test_builtin } } },
        // Row C: a new AI Gateway session nothing chose a model for.
        .{ .name = "N11 Token Pass in a workspace with no AI Gateway model", .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .speeds = standard } } },
        .{ .name = "N14 no Token Pass takes the built-in default", .expect = .{ .pair = .{ .provider = .gateway, .model = test_builtin, .seed = test_builtin } } },
        .{ .name = "X1 --provider gateway still takes the start model", .run_provider = .{ .id = .gateway, .origin = .flag }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .flag = test_builtin, .speeds = standard } } },
        .{ .name = "N13 the workspace's own AI Gateway model wins", .has_pass = true, .models = &.{.{ .gateway, "w-gateway" }}, .expect = .{ .pair = .{ .provider = .gateway, .model = "w-gateway", .seed = "w-gateway" } } },
        .{ .name = "N7 FX_MODEL is chosen, so no start model", .run_model = "env-model", .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = "env-model", .seed = test_builtin } } },
        .{ .name = "X2 choosing the Token Pass default keeps the profile's speeds", .run_model = token_pass.default_model, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin } } },
        // New sessions in the launch workspace keep initialize's pair (row D, open).
        .{ .name = "N1 the launch workspace keeps initialize's model", .launch = .{ .model = "launch-model", .start_model = false, .seed_model = "launch-model", .flag_provider_model = null }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = "launch-model", .seed = "launch-model" } } },
        .{ .name = "N10 the launch workspace's start model follows the answer", .launch = .{ .model = "stale", .start_model = true, .seed_model = test_builtin, .flag_provider_model = null }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .speeds = standard } } },
        .{ .name = "N3 --provider in the launch workspace saves initialize's model for it", .run_provider = .{ .id = remote(), .origin = .flag }, .launch = .{ .model = "remote-model", .start_model = false, .seed_model = "local-model", .flag_provider_model = "remote-model" }, .expect = .{ .pair = .{ .provider = remote(), .model = "remote-model", .seed = "local-model", .flag = "remote-model" } } },
        // Loads keep the saved pair and run the flags over it (row A).
        .{ .name = "L1 a saved model", .saved = .{ .provider = remote(), .model = "saved-model" }, .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "saved-model" } } },
        .{ .name = "L2 a saved no model takes the workspace's model", .saved = .{ .provider = remote(), .model = model_provider.no_model }, .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "w-remote" } } },
        .{ .name = "L3 (row A) --provider runs its workspace model", .saved = .{ .provider = .codex, .model = "saved-model" }, .run_provider = .{ .id = remote(), .origin = .flag }, .models = &.{.{ remote(), "w-remote" }}, .expect = .{ .pair = .{ .provider = remote(), .model = "w-remote" } } },
        .{ .name = "L4 (row A) --model runs", .saved = .{ .provider = remote(), .model = "saved-model" }, .run_model = "flag-model", .expect = .{ .pair = .{ .provider = remote(), .model = "flag-model" } } },
        .{ .name = "L6 FX_PROVIDER runs its workspace model over a saved no model", .saved = .{ .provider = remote(), .model = model_provider.no_model }, .run_provider = .{ .id = local(), .origin = .env }, .models = &.{ .{ remote(), "w-remote" }, .{ local(), "w-local" } }, .expect = .{ .pair = .{ .provider = local(), .model = "w-local" } } },
        .{ .name = "X3 a load never takes the start model", .saved = .{ .provider = .gateway, .model = model_provider.no_model }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = test_builtin } } },
        // Refusals.
        .{ .name = "R2 --provider names a connection the workspace has no model for", .run_provider = .{ .id = remote(), .origin = .flag }, .expect = .{ .refused = error.ConfiguredModelNotSelected } },
        .{ .name = "X4 a saved no model with none for its provider", .saved = .{ .provider = .codex, .model = model_provider.no_model }, .expect = .{ .refused = error.CodexModelNotSelected } },
        // Speed flags: each sets the speed of every new session, also over the
        // Token Pass start model. `--ultrafast` on a model without the tier is
        // refused later, at `initialize` or the first prompt, not here.
        speedRow("S1 --no-fast, Token Pass, launch start model", .no_fast, true, .launch_start, standard),
        speedRow("S2 --no-fast, Token Pass, other workspace's own model", .no_fast, true, .other_own, standard),
        speedRow("S3 --no-fast, Token Pass, other workspace's start model", .no_fast, true, .other_start, standard),
        speedRow("S4 --no-fast, no Token Pass, launch start model", .no_fast, false, .launch_start, standard),
        speedRow("S5 --no-fast, no Token Pass, other workspace's own model", .no_fast, false, .other_own, standard),
        speedRow("S6 --no-fast, no Token Pass, other workspace's start model", .no_fast, false, .other_start, standard),
        speedRow("S7 --fast, Token Pass, launch start model", .fast, true, .launch_start, fast),
        speedRow("S8 --fast, Token Pass, other workspace's own model", .fast, true, .other_own, fast),
        speedRow("S9 --fast, Token Pass, other workspace's start model", .fast, true, .other_start, fast),
        speedRow("S10 --fast, no Token Pass, launch start model", .fast, false, .launch_start, fast),
        speedRow("S11 --fast, no Token Pass, other workspace's own model", .fast, false, .other_own, fast),
        speedRow("S12 --fast, no Token Pass, other workspace's start model", .fast, false, .other_start, fast),
        speedRow("S13 --ultrafast, Token Pass, launch start model", .ultrafast, true, .launch_start, ultrafast),
        speedRow("S14 --ultrafast, Token Pass, other workspace's own model", .ultrafast, true, .other_own, ultrafast),
        speedRow("S15 --ultrafast, Token Pass, other workspace's start model", .ultrafast, true, .other_start, ultrafast),
        speedRow("S16 --ultrafast, no Token Pass, launch start model", .ultrafast, false, .launch_start, ultrafast),
        speedRow("S17 --ultrafast, no Token Pass, other workspace's own model", .ultrafast, false, .other_own, ultrafast),
        speedRow("S18 --ultrafast, no Token Pass, other workspace's start model", .ultrafast, false, .other_start, ultrafast),
        speedRow("S19 --no-ultrafast, Token Pass, launch start model", .no_ultrafast, true, .launch_start, standard),
        speedRow("S20 --no-ultrafast, Token Pass, other workspace's own model", .no_ultrafast, true, .other_own, standard),
        speedRow("S21 --no-ultrafast, Token Pass, other workspace's start model", .no_ultrafast, true, .other_start, standard),
        speedRow("S22 --no-ultrafast, no Token Pass, launch start model", .no_ultrafast, false, .launch_start, standard),
        speedRow("S23 --no-ultrafast, no Token Pass, other workspace's own model", .no_ultrafast, false, .other_own, standard),
        speedRow("S24 --no-ultrafast, no Token Pass, other workspace's start model", .no_ultrafast, false, .other_start, standard),
        // No flag: only the Token Pass start model turns the profile's speed off.
        speedRow("S25 no flag, Token Pass, launch start model", .none, true, .launch_start, standard),
        speedRow("S26 no flag, Token Pass, other workspace's own model", .none, true, .other_own, fast),
        speedRow("S27 no flag, Token Pass, other workspace's start model", .none, true, .other_start, standard),
        speedRow("S28 no flag, no Token Pass, launch start model", .none, false, .launch_start, fast),
        speedRow("S29 no flag, no Token Pass, other workspace's own model", .none, false, .other_own, fast),
        speedRow("S30 no flag, no Token Pass, other workspace's start model", .none, false, .other_start, fast),
        .{ .name = "S31 ultrafast in the settings, Token Pass, start model", .profile = ultrafast, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .speeds = standard } } },
    };
    for (rows) |row| {
        var models: model_preferences.Preferences = .{};
        defer models.deinit(testing.allocator);
        for (row.models) |entry| try models.putCopy(testing.allocator, entry[0], entry[1]);
        const in: Inputs = .{
            .run_provider = row.run_provider,
            .run_model = row.run_model,
            .saved = row.saved,
            .workspace = if (row.launch) |initialize| .{ .launch = initialize } else .{ .models = &models },
            .initialize_provider = row.initialize_provider,
            .seed_provider = row.initialize_provider,
            .builtin_default = test_builtin,
        };
        const chosen = choose(in);
        switch (row.expect) {
            .refused => |expected| testing.expectError(expected, chosen) catch |err| {
                std.debug.print("row {s}\n", .{row.name});
                return err;
            },
            .pair => |expected| {
                const choice = chosen catch |err| {
                    std.debug.print("row {s}: refused {t}\n", .{ row.name, err });
                    return err;
                };
                const done = finish(choice.model, test_builtin, row.has_pass, row.speed_flag.inputs(row.profile));
                errdefer std.debug.print("row {s}: {s} {s} seed={?s} flag={?s}\n", .{ row.name, choice.provider.label(), done.model, choice.seed_model, choice.flag_provider_model });
                try testing.expect(choice.provider.eql(expected.provider));
                try testing.expectEqualStrings(expected.model, done.model);
                try testing.expectEqualDeep(expected.seed, choice.seed_model);
                try testing.expectEqualDeep(expected.flag, choice.flag_provider_model);
                try testing.expectEqual(expected.speeds orelse row.profile, done.speeds);
            },
        }
    }
}
