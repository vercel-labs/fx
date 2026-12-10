//! The provider and model an ACP session runs and saves: the rule's one
//! owner, for `session/new`, `session/load` and `session/resume`. `choose`
//! runs first and may refuse, before the request changes anything; `finish`
//! runs once the team's Token Pass answer is known and names the start model
//! for a session that nothing chose a model for. Both are pure: the server
//! reads the flags, the environment, the saved pair and the settings, and
//! passes them in (`server.planSessionPair`).
//!
//! The rule follows `fx ask` and the terminal, where a run in workspace W
//! takes, first that applies: the provider from `--provider`, FX_PROVIDER,
//! the saved pair, W's settings, AI Gateway; the model from `--model`,
//! FX_MODEL, the saved pair, W's `models`, the provider's own default (for
//! AI Gateway the Token Pass start model when nothing chose the model). ACP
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

/// The speeds a new session runs at: `base`, the profile's, except that a
/// session on the Token Pass default runs at standard speed, which is all
/// Token Pass credit pays for.
pub const Speeds = struct { fast_mode: bool, ultrafast_mode: bool };

/// A session's model and speeds once the team's Token Pass answer is known.
pub const Finished = struct { model: []const u8, speeds: Speeds };

pub fn finish(model: Model, builtin_default: []const u8, has_pass: bool, base: Speeds) Finished {
    return switch (model) {
        .chosen => |chosen| .{ .model = chosen, .speeds = base },
        .start_model => .{
            .model = token_pass.startModel(builtin_default, has_pass),
            .speeds = if (has_pass) .{ .fast_mode = false, .ultrafast_mode = false } else base,
        },
    };
}

const testing = std.testing;
const test_builtin = "fx/built-in";

/// One row of the rule table, as `choose` and `finish` see it. Rows carry the
/// PR table's IDs; X rows test edges the table does not list. N7 and L5 are
/// N5 and L4 here, since FX_MODEL and `--model` reach `choose` alike, and N12
/// is N11, since the launch workspace's settings never reach another's.
const Row = struct {
    name: []const u8,
    run_provider: ?RunProvider = null,
    run_model: ?[]const u8 = null,
    saved: ?session_codec.ProviderModel = null,
    launch: ?Initialize = null,
    models: []const struct { ProviderId, []const u8 } = &.{},
    initialize_provider: ProviderId = .gateway,
    has_pass: bool = false,
    expect: union(enum) {
        /// `standard`: the session runs at standard speed, not the profile's.
        pair: struct { provider: ProviderId, model: []const u8, seed: ?[]const u8 = null, flag: ?[]const u8 = null, standard: bool = false },
        refused: config_runtime.ModelSelectionError,
    },
};

fn remote() ProviderId {
    return model_provider.parse("remote").?;
}

fn local() ProviderId {
    return model_provider.parse("local").?;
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
        .{ .name = "N11 Token Pass in a workspace with no AI Gateway model", .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .standard = true } } },
        .{ .name = "N14 no Token Pass takes the built-in default", .expect = .{ .pair = .{ .provider = .gateway, .model = test_builtin, .seed = test_builtin } } },
        .{ .name = "X1 --provider gateway still takes the start model", .run_provider = .{ .id = .gateway, .origin = .flag }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .flag = test_builtin, .standard = true } } },
        .{ .name = "N13 the workspace's own AI Gateway model wins", .has_pass = true, .models = &.{.{ .gateway, "w-gateway" }}, .expect = .{ .pair = .{ .provider = .gateway, .model = "w-gateway", .seed = "w-gateway" } } },
        .{ .name = "N7 FX_MODEL is chosen, so no start model", .run_model = "env-model", .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = "env-model", .seed = test_builtin } } },
        .{ .name = "X2 choosing the Token Pass default keeps the profile's speeds", .run_model = token_pass.default_model, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin } } },
        // New sessions in the launch workspace keep initialize's pair (row D, open).
        .{ .name = "N1 the launch workspace keeps initialize's model", .launch = .{ .model = "launch-model", .start_model = false, .seed_model = "launch-model", .flag_provider_model = null }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = "launch-model", .seed = "launch-model" } } },
        .{ .name = "N10 the launch workspace's start model follows the answer", .launch = .{ .model = "stale", .start_model = true, .seed_model = test_builtin, .flag_provider_model = null }, .has_pass = true, .expect = .{ .pair = .{ .provider = .gateway, .model = token_pass.default_model, .seed = test_builtin, .standard = true } } },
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
                const profile: Speeds = .{ .fast_mode = true, .ultrafast_mode = true };
                const done = finish(choice.model, test_builtin, row.has_pass, profile);
                errdefer std.debug.print("row {s}: {s} {s} seed={?s} flag={?s}\n", .{ row.name, choice.provider.label(), done.model, choice.seed_model, choice.flag_provider_model });
                try testing.expect(choice.provider.eql(expected.provider));
                try testing.expectEqualStrings(expected.model, done.model);
                try testing.expectEqualDeep(expected.seed, choice.seed_model);
                try testing.expectEqualDeep(expected.flag, choice.flag_provider_model);
                const speeds: Speeds = if (expected.standard) .{ .fast_mode = false, .ultrafast_mode = false } else profile;
                try testing.expectEqual(speeds, done.speeds);
            },
        }
    }
}
