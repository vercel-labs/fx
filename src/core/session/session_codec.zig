const std = @import("std");
const build_options = @import("build_options");
const testing_allocator = @import("../shared/testing_allocator.zig");
const image_attachments = @import("../images/image_attachments.zig");
const image_data = @import("../images/image_data.zig");
const session = @import("session.zig");
const session_permission_state = @import("../permissions/session_permission_state.zig");
const mem_utils = @import("../shared/mem_utils.zig");
const types = @import("../shared/types.zig");
const durable_model = @import("../shared/durable_model.zig");
const captured_command = @import("../tooling/captured_command.zig");
const model_provider = @import("../config/model_provider.zig");
const context_limits = @import("../config/context_limits.zig");
const credential_authority = @import("../auth/credential_authority.zig");
const text_utils = @import("../shared/text_utils.zig");
const json_decode = @import("../shared/json_decode.zig");
const continuation = @import("../continuation/continuation.zig");
const toolbox = @import("../tooling/toolbox.zig");
const debug_trace = @import("../shared/debug_trace.zig");

const Allocator = std.mem.Allocator;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const DurableSessionPreferences = struct {
    provider: model_provider.ProviderId = .gateway,
    model: []u8,
    effort: types.ReasoningEffort,
    fast_mode: bool,
    ultrafast_mode: bool = false,

    pub fn deinit(self: *DurableSessionPreferences, alloc: Allocator) void {
        alloc.free(self.model);
        self.* = undefined;
    }

    pub fn dupe(self: DurableSessionPreferences, alloc: Allocator) !DurableSessionPreferences {
        return .{
            .provider = self.provider,
            .model = try alloc.dupe(u8, self.model),
            .effort = self.effort,
            .fast_mode = self.fast_mode,
            .ultrafast_mode = self.ultrafast_mode,
        };
    }

    /// The preferences a session keeps after a run that chose `choices`.
    /// Borrows the pair's model; save the result before it is freed.
    pub fn withRunChoices(self: DurableSessionPreferences, choices: RunChoices) DurableSessionPreferences {
        var next = self;
        // The provider and the model change only together, as the pair that ran.
        if (choices.pair) |pair| {
            next.provider = pair.provider;
            next.model = @constCast(pair.model);
        }
        if (choices.effort) |effort| next.effort = effort;
        // Fast and Ultrafast exclude each other, as the run's flags do.
        if (choices.fast_mode) |fast| {
            next.fast_mode = fast;
            if (fast) next.ultrafast_mode = false;
        }
        if (choices.ultrafast_mode) |ultrafast| {
            next.ultrafast_mode = ultrafast;
            if (ultrafast) next.fast_mode = false;
        }
        return next;
    }

    /// The speeds a loaded or resumed session runs at: the process's own
    /// value, from a flag or the environment, where it has one, else what
    /// the session saved. Fast and ultrafast never run together: when both
    /// would be on, the one the process set wins, else ultrafast, as a fresh
    /// launch has it.
    pub fn restoredSpeeds(self: DurableSessionPreferences, fast_override: ?bool, ultrafast_override: ?bool) Speeds {
        var speeds: Speeds = .{
            .fast_mode = fast_override orelse self.fast_mode,
            .ultrafast_mode = ultrafast_override orelse self.ultrafast_mode,
        };
        if (speeds.fast_mode and speeds.ultrafast_mode) {
            if (fast_override != null and ultrafast_override == null) speeds.ultrafast_mode = false else speeds.fast_mode = false;
        }
        return speeds;
    }

    /// The preferences a session keeps once the client chose `choice`: its own
    /// saved pair, made exclusive as a load runs it (`restoredSpeeds` with no
    /// value of the process's), then the choice, where turning one speed on
    /// turns the other off. Both speeds change together, so the store never
    /// keeps a pair that runs differently from the one the client saw, and
    /// never keeps the effect of a flag or of FX_ULTRAFAST on the run.
    pub fn withSpeedChoice(self: DurableSessionPreferences, choice: SpeedChoice) DurableSessionPreferences {
        var next = self;
        const own = self.restoredSpeeds(null, null);
        next.fast_mode = own.fast_mode;
        next.ultrafast_mode = own.ultrafast_mode;
        return next.withRunChoices(switch (choice) {
            .fast_mode => |fast| .{ .fast_mode = fast },
            .ultrafast_mode => |ultrafast| .{ .ultrafast_mode = ultrafast },
        });
    }
};

/// A session's two speeds, which never both run.
pub const Speeds = struct { fast_mode: bool, ultrafast_mode: bool };

/// A speed the client chose for a session.
pub const SpeedChoice = union(enum) { fast_mode: bool, ultrafast_mode: bool };

test "a speed choice saves both speeds, from the session's own pair made exclusive" {
    const Case = struct { name: []const u8, saved: Speeds, choice: SpeedChoice, want: Speeds };
    const both: Speeds = .{ .fast_mode = true, .ultrafast_mode = true };
    const fast: Speeds = .{ .fast_mode = true, .ultrafast_mode = false };
    const ultrafast: Speeds = .{ .fast_mode = false, .ultrafast_mode = true };
    const standard: Speeds = .{ .fast_mode = false, .ultrafast_mode = false };
    const cases = [_]Case{
        // A pair saved with both on runs as ultrafast, so turning it off runs standard.
        .{ .name = "both on, ultrafast off", .saved = both, .choice = .{ .ultrafast_mode = false }, .want = standard },
        .{ .name = "both on, fast on", .saved = both, .choice = .{ .fast_mode = true }, .want = fast },
        .{ .name = "both on, fast off", .saved = both, .choice = .{ .fast_mode = false }, .want = ultrafast },
        .{ .name = "both on, ultrafast on", .saved = both, .choice = .{ .ultrafast_mode = true }, .want = ultrafast },
        // Saved fast stays when ultrafast goes off: FX_ULTRAFAST's effect at the load is not saved.
        .{ .name = "fast, ultrafast off", .saved = fast, .choice = .{ .ultrafast_mode = false }, .want = fast },
        .{ .name = "fast, ultrafast on", .saved = fast, .choice = .{ .ultrafast_mode = true }, .want = ultrafast },
        .{ .name = "fast, fast on", .saved = fast, .choice = .{ .fast_mode = true }, .want = fast },
        .{ .name = "fast, fast off", .saved = fast, .choice = .{ .fast_mode = false }, .want = standard },
        .{ .name = "ultrafast, fast on", .saved = ultrafast, .choice = .{ .fast_mode = true }, .want = fast },
        .{ .name = "ultrafast, fast off", .saved = ultrafast, .choice = .{ .fast_mode = false }, .want = ultrafast },
        .{ .name = "ultrafast, ultrafast on", .saved = ultrafast, .choice = .{ .ultrafast_mode = true }, .want = ultrafast },
        .{ .name = "ultrafast, ultrafast off", .saved = ultrafast, .choice = .{ .ultrafast_mode = false }, .want = standard },
        .{ .name = "standard, fast on", .saved = standard, .choice = .{ .fast_mode = true }, .want = fast },
        .{ .name = "standard, fast off", .saved = standard, .choice = .{ .fast_mode = false }, .want = standard },
        .{ .name = "standard, ultrafast on", .saved = standard, .choice = .{ .ultrafast_mode = true }, .want = ultrafast },
        .{ .name = "standard, ultrafast off", .saved = standard, .choice = .{ .ultrafast_mode = false }, .want = standard },
    };
    var model = "saved/model".*;
    for (cases) |case| {
        const saved: DurableSessionPreferences = .{ .model = &model, .effort = .auto, .fast_mode = case.saved.fast_mode, .ultrafast_mode = case.saved.ultrafast_mode };
        const next = saved.withSpeedChoice(case.choice);
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqual(case.want, Speeds{ .fast_mode = next.fast_mode, .ultrafast_mode = next.ultrafast_mode });
        try std.testing.expectEqualStrings("saved/model", next.model);
    }
}

test "a loaded session's speeds take the process's own value and never run Fast and Ultrafast together" {
    const Case = struct { name: []const u8, saved_fast: bool, saved_ultrafast: bool, fast: ?bool = null, ultrafast: ?bool = null, want: Speeds };
    const cases = [_]Case{
        .{ .name = "saved fast", .saved_fast = true, .saved_ultrafast = false, .want = .{ .fast_mode = true, .ultrafast_mode = false } },
        .{ .name = "saved both on: ultrafast wins", .saved_fast = true, .saved_ultrafast = true, .want = .{ .fast_mode = false, .ultrafast_mode = true } },
        .{ .name = "saved fast, FX_ULTRAFAST=1: the process's ultrafast wins", .saved_fast = true, .saved_ultrafast = false, .ultrafast = true, .want = .{ .fast_mode = false, .ultrafast_mode = true } },
        .{ .name = "saved ultrafast, --fast: the process's fast wins", .saved_fast = false, .saved_ultrafast = true, .fast = true, .want = .{ .fast_mode = true, .ultrafast_mode = false } },
        .{ .name = "saved both on, --no-ultrafast", .saved_fast = true, .saved_ultrafast = true, .ultrafast = false, .want = .{ .fast_mode = true, .ultrafast_mode = false } },
        .{ .name = "saved both on, --no-fast", .saved_fast = true, .saved_ultrafast = true, .fast = false, .want = .{ .fast_mode = false, .ultrafast_mode = true } },
        .{ .name = "saved ultrafast, FX_ULTRAFAST=0", .saved_fast = false, .saved_ultrafast = true, .ultrafast = false, .want = .{ .fast_mode = false, .ultrafast_mode = false } },
        .{ .name = "both overrides on: ultrafast wins", .saved_fast = false, .saved_ultrafast = false, .fast = true, .ultrafast = true, .want = .{ .fast_mode = false, .ultrafast_mode = true } },
    };
    var model = "saved/model".*;
    for (cases) |case| {
        const saved: DurableSessionPreferences = .{ .model = &model, .effort = .auto, .fast_mode = case.saved_fast, .ultrafast_mode = case.saved_ultrafast };
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqual(case.want, saved.restoredSpeeds(case.fast, case.ultrafast));
    }
}

/// A provider and a model that ran together. A session saves its provider
/// and model only as one pair, so its later runs send the conversation to
/// the provider it ran on, with a model of that provider.
pub const ProviderModel = struct {
    provider: model_provider.ProviderId,
    model: []const u8,
};

/// The saved model of a new session whose provider the settings name with
/// no model, where fx has none of its own (`model_provider.hasDefaultModel`),
/// as a custom connection: the session keeps that provider, and neither an
/// environment model nor another provider (RULES H7). Each run takes its model
/// for that provider as a new run does (`config_runtime.settingsModelFor`).
/// It is a valid model id that no provider serves (`model_provider.no_model`),
/// so a released fx opens the session as any other.
pub const no_model = model_provider.no_model;

/// Whether a session saved no model of its own (`no_model`).
pub fn isNoModel(model: []const u8) bool {
    return std.mem.eql(u8, model, no_model);
}

/// What a run's flags chose for its session. A session goes on with the
/// provider, model, effort, Fast and Ultrafast it last ran with, so each
/// field set here replaces the saved value on every host, and a later run
/// with no flag continues with it. An environment value, such as `FX_MODEL`
/// or `FX_ULTRAFAST`, applies to every run of its shell and is never a
/// choice for the session.
pub const RunChoices = struct {
    /// The provider and model the session keeps, set only as a pair.
    pair: ?ProviderModel = null,
    /// Whether `pair`'s model is a flagged `--model`, which a run's catalog
    /// must list or be unable to judge. A `--provider` alone pairs with its
    /// provider's own model, which no catalog check refuses.
    pair_model_flagged: bool = false,
    effort: ?types.ReasoningEffort = null,
    fast_mode: ?bool = null,
    ultrafast_mode: ?bool = null,
    /// A flagged provider that the session does not keep (`runChoices`).
    provider_not_kept: ?ProviderNotKept = null,
    /// A flagged model that the session does not keep (`runChoices`).
    model_not_kept: ?ModelNotKept = null,

    pub fn any(self: RunChoices) bool {
        return self.pair != null or self.effort != null or self.fast_mode != null or self.ultrafast_mode != null;
    }
};

/// A `--provider` the session does not keep, because the run has no model
/// of that provider that a session keeps.
const ProviderNotKept = struct {
    provider: model_provider.ProviderId,
    /// Where the run's model came from instead.
    model_source: ?ValueSource,

    /// The line that tells the person, safe for a terminal. Caller owns it.
    pub fn text(self: ProviderNotKept, alloc: Allocator) ![]u8 {
        const name = text_utils.terminalSafe(self.provider.label());
        const where: []const u8 = if (self.model_source) |source| switch (source) {
            .env => "outside FX_MODEL",
            .profile => "outside the launch profile",
            .flag, .settings, .default, .session => "in the settings",
        } else "in the settings";
        return alloc.print("--provider {f} is not kept for this session: no {f} model is set {s}", .{ name, name, where });
    }
};

/// A `--model` the session does not keep, because the provider it ran on
/// is not one the session keeps, or does not serve it. The session keeps
/// the provider and model it had.
pub const ModelNotKept = struct {
    model: []const u8,
    provider: model_provider.ProviderId,
    why: enum {
        /// The run's provider came from `FX_PROVIDER`.
        provider_from_env,
        /// The run's provider came from the launch profile.
        provider_from_profile,
        /// The run's provider's catalog does not list the model.
        not_served,
        /// The run reported no provider.
        no_provider,
    },

    /// The line that tells the person, safe for a terminal. Caller owns it.
    pub fn text(self: ModelNotKept, alloc: Allocator) ![]u8 {
        const model = text_utils.terminalSafe(self.model);
        const provider = text_utils.terminalSafe(self.provider.label());
        return switch (self.why) {
            .provider_from_env => alloc.print("--model {f} is not kept for this session: it ran on {f} from FX_PROVIDER, which applies to this run only", .{ model, provider }),
            .provider_from_profile => alloc.print("--model {f} is not kept for this session: it ran on {f} from the launch profile, which applies while the profile is active", .{ model, provider }),
            .not_served => alloc.print("--model {f} is not kept for this session: {f} does not list it", .{ model, provider }),
            .no_provider => alloc.print("--model {f} is not kept for this session", .{model}),
        };
    }
};

/// Where a run got one of its values.
pub const ValueSource = enum {
    /// A flag of this run, such as `--model`.
    flag,
    /// An environment variable, such as `FX_MODEL`.
    env,
    /// A settings file.
    settings,
    /// The launch profile that is active.
    profile,
    /// fx's own default.
    default,
    /// The session the run resumed: what it saved.
    session,

    /// Whether a session keeps a provider from this source: one the person
    /// set for longer than this run. A model the run's flags chose is kept
    /// only together with such a provider.
    pub fn outlivesRun(self: ValueSource) bool {
        return switch (self) {
            .flag, .settings, .default, .session => true,
            .env, .profile => false,
        };
    }
};

pub fn Sourced(comptime T: type) type {
    return struct { value: T, source: ValueSource };
}

/// The values a run ran with, each with its source. A field left null is a
/// value the run took from its session.
pub const RunValues = struct {
    /// The provider the run ran on. Null only for a caller with no provider
    /// to report; a flagged model is then not kept.
    provider: ?Sourced(model_provider.ProviderId) = null,
    model: ?Sourced([]const u8) = null,
    /// The model `provider` resolves to from the settings files and its own
    /// default alone, without an environment value, a flag, or a profile;
    /// null when it has none, as a Codex connection with no saved model.
    durable_provider_model: ?[]const u8 = null,
    /// Whether the run's provider's catalog lists `model`; null when no
    /// catalog says, such as a connection without one or a catalog that
    /// could not be read.
    model_served: ?bool = null,
    effort: ?Sourced(types.ReasoningEffort) = null,
    fast_mode: ?Sourced(bool) = null,
    ultrafast_mode: ?Sourced(bool) = null,
};

/// What a run chose for its session: the values its flags set, and nothing
/// else. An environment value, a settings file, a launch profile and fx's
/// defaults shape the run, but are not the session's choices. The provider
/// and the model are kept only as the pair that ran: a flagged model with
/// the run's provider, when that provider outlives the run (a flag, the
/// settings, fx's default, or the session's own) and serves the model; a
/// flagged provider with the flagged model, else with
/// `durable_provider_model`, never with an environment or profile model.
/// Otherwise the session keeps the pair it had, and `provider_not_kept` or
/// `model_not_kept` says why. Borrows the models.
pub fn runChoices(values: RunValues) RunChoices {
    var choices: RunChoices = .{};
    if (flagValue([]const u8, values.model)) |model| {
        if (values.provider) |provider| {
            if (!provider.source.outlivesRun()) {
                debug_trace.logf("session", "run choice dropped model reason=provider_from_{s}", .{@tagName(provider.source)});
                choices.model_not_kept = .{ .model = model, .provider = provider.value, .why = if (provider.source == .env) .provider_from_env else .provider_from_profile };
            } else if (values.model_served == false) {
                debug_trace.logf("session", "run choice dropped model reason=not_served provider={s}", .{provider.value.label()});
                choices.model_not_kept = .{ .model = model, .provider = provider.value, .why = .not_served };
            } else {
                choices.pair = .{ .provider = provider.value, .model = model };
                choices.pair_model_flagged = true;
            }
        } else {
            debug_trace.logf("session", "run choice dropped model reason=no_provider", .{});
            choices.model_not_kept = .{ .model = model, .provider = .gateway, .why = .no_provider };
        }
    } else if (flagValue(model_provider.ProviderId, values.provider)) |provider| {
        if (values.durable_provider_model) |model| {
            choices.pair = .{ .provider = provider, .model = model };
        } else {
            debug_trace.logf("session", "run choice dropped provider={s} reason=no_model_outside_the_environment_or_a_profile", .{provider.label()});
            choices.provider_not_kept = .{ .provider = provider, .model_source = if (values.model) |model| model.source else null };
        }
    }
    choices.effort = flagValue(types.ReasoningEffort, values.effort);
    choices.fast_mode = flagValue(bool, values.fast_mode);
    choices.ultrafast_mode = flagValue(bool, values.ultrafast_mode);
    return choices;
}

/// The provider and model this run's process gives a resumed session, from
/// a flag or the environment (`resumedRunPair`).
const ProcessPair = struct {
    /// The provider the process gives, with the model the run resolved for
    /// it from the settings.
    provider: ?ProviderModel = null,
    /// The model the process gives (`--model`, `FX_MODEL`).
    model: ?[]const u8 = null,
};

/// The provider and model a resumed session runs with, on every host. What
/// the run's process gives applies to the run, over the pair the session
/// saved, and is never kept (`RunChoices`): a provider the process gives
/// runs with its own model, and a model the process gives replaces the
/// model. Borrows the models.
pub fn resumedRunPair(saved: ProviderModel, process: ProcessPair) ProviderModel {
    var pair = process.provider orelse saved;
    if (process.model) |model| pair.model = model;
    return pair;
}

test "a resumed session runs with the process's provider and model over its own pair" {
    const saved: ProviderModel = .{ .provider = .gateway, .model = "openai/saved" };
    try expectPair(saved, resumedRunPair(saved, .{}));
    try expectPair(.{ .provider = .gateway, .model = "openai/env" }, resumedRunPair(saved, .{ .model = "openai/env" }));
    const process_provider: ProviderModel = .{ .provider = .codex, .model = "gpt-settings" };
    try expectPair(process_provider, resumedRunPair(saved, .{ .provider = process_provider }));
    try expectPair(.{ .provider = .codex, .model = "gpt-env" }, resumedRunPair(saved, .{ .provider = process_provider, .model = "gpt-env" }));
}

fn flagValue(comptime T: type, value: ?Sourced(T)) ?T {
    const sourced = value orelse return null;
    return if (sourced.source == .flag) sourced.value else null;
}

fn expectPair(expected: ?ProviderModel, actual: ?ProviderModel) !void {
    if (expected == null) return std.testing.expect(actual == null);
    try std.testing.expect(actual != null);
    try std.testing.expect(expected.?.provider.eql(actual.?.provider));
    try std.testing.expectEqualStrings(expected.?.model, actual.?.model);
}

test "a run keeps only its flags, and a flagged provider only with a model of its own outside the environment and the profile" {
    const settings_model = "openai/settings-model";
    const env_model = "openai/env-model";

    // --provider with FX_MODEL: the provider's settings model, not FX_MODEL.
    const with_env = runChoices(.{
        .provider = .{ .value = .gateway, .source = .flag },
        .model = .{ .value = env_model, .source = .env },
        .durable_provider_model = settings_model,
    });
    try expectPair(.{ .provider = .gateway, .model = settings_model }, with_env.pair);

    // --provider under a launch profile: the settings model, not the profile's.
    const with_profile = runChoices(.{
        .provider = .{ .value = .gateway, .source = .flag },
        .model = .{ .value = "openai/profile-model", .source = .profile },
        .durable_provider_model = settings_model,
    });
    try expectPair(.{ .provider = .gateway, .model = settings_model }, with_profile.pair);

    // --provider with --model: both flags.
    const both_flags = runChoices(.{
        .provider = .{ .value = .codex, .source = .flag },
        .model = .{ .value = "gpt-flagged", .source = .flag },
    });
    try expectPair(.{ .provider = .codex, .model = "gpt-flagged" }, both_flags.pair);
    // Only a flagged model waits for a catalog to list it.
    try std.testing.expect(both_flags.pair_model_flagged);
    try std.testing.expect(!with_env.pair_model_flagged and !with_profile.pair_model_flagged);

    // A flagged provider with no model of its own but FX_MODEL is not kept,
    // and the person is told so.
    const without_model = runChoices(.{
        .provider = .{ .value = .codex, .source = .flag },
        .model = .{ .value = env_model, .source = .env },
    });
    try std.testing.expect(!without_model.any());
    const not_kept = try without_model.provider_not_kept.?.text(std.testing.allocator);
    defer std.testing.allocator.free(not_kept);
    try std.testing.expectEqualStrings("--provider codex is not kept for this session: no codex model is set outside FX_MODEL", not_kept);
    const from_profile = try (ProviderNotKept{ .provider = .grok, .model_source = .profile }).text(std.testing.allocator);
    defer std.testing.allocator.free(from_profile);
    try std.testing.expectEqualStrings("--provider grok is not kept for this session: no grok model is set outside the launch profile", from_profile);
    try std.testing.expect(with_env.provider_not_kept == null);

    // Values from the environment, the settings, a profile or the defaults are not choices.
    const unflagged = runChoices(.{
        .provider = .{ .value = .codex, .source = .env },
        .model = .{ .value = env_model, .source = .env },
        .durable_provider_model = settings_model,
        .effort = .{ .value = .literal("high"), .source = .profile },
        .fast_mode = .{ .value = true, .source = .settings },
        .ultrafast_mode = .{ .value = false, .source = .default },
    });
    try std.testing.expect(!unflagged.any());

    const flags = runChoices(.{
        .provider = .{ .value = .gateway, .source = .session },
        .model = .{ .value = "openai/flagged", .source = .flag },
        .effort = .{ .value = .literal("low"), .source = .flag },
        .fast_mode = .{ .value = false, .source = .flag },
        .ultrafast_mode = .{ .value = true, .source = .flag },
    });
    try expectPair(.{ .provider = .gateway, .model = "openai/flagged" }, flags.pair);
    try std.testing.expect(flags.effort.?.eql(.literal("low")));
    try std.testing.expectEqual(@as(?bool, false), flags.fast_mode);
    try std.testing.expectEqual(@as(?bool, true), flags.ultrafast_mode);
}

test "a flagged model is kept only with the provider it ran on, for every source of each" {
    const remote: model_provider.ProviderId = .codex;
    const Case = struct { provider: ?ValueSource, model: ValueSource, kept: bool };
    // Every source of the run's provider, with every source of its model.
    // Only a flagged model is a choice, and only with a provider that
    // outlives the run.
    const sources = [_]ValueSource{ .flag, .env, .settings, .profile, .default, .session };
    var cases: [sources.len * sources.len + sources.len]Case = undefined;
    var count: usize = 0;
    for (sources) |provider_source| for (sources) |model_source| {
        cases[count] = .{ .provider = provider_source, .model = model_source, .kept = model_source == .flag and provider_source.outlivesRun() };
        count += 1;
    };
    for (sources) |model_source| {
        cases[count] = .{ .provider = null, .model = model_source, .kept = false };
        count += 1;
    }
    for (cases[0..count]) |case| {
        const choices = runChoices(.{
            .provider = if (case.provider) |source| .{ .value = remote, .source = source } else null,
            .model = .{ .value = "remote-model", .source = case.model },
        });
        // A flagged provider with a model that is not flagged keeps nothing
        // here: the case has no durable model for it.
        const expected: ?ProviderModel = if (case.kept) .{ .provider = remote, .model = "remote-model" } else null;
        expectPair(expected, choices.pair) catch |err| {
            std.debug.print("provider source {?s}, model source {s}\n", .{ if (case.provider) |s| @tagName(s) else null, @tagName(case.model) });
            return err;
        };
        // A flagged model the session does not keep is always told.
        if (case.model == .flag) try std.testing.expectEqual(!case.kept, choices.model_not_kept != null);
    }
}

test "a model under FX_PROVIDER or a launch profile is not kept, and fx says so in one terminal-safe line" {
    const alloc = std.testing.allocator;
    const under_env = runChoices(.{
        .provider = .{ .value = .codex, .source = .env },
        .model = .{ .value = "gpt-remote", .source = .flag },
    });
    try std.testing.expect(!under_env.any());
    const env_text = try under_env.model_not_kept.?.text(alloc);
    defer alloc.free(env_text);
    try std.testing.expectEqualStrings("--model gpt-remote is not kept for this session: it ran on codex from FX_PROVIDER, which applies to this run only", env_text);

    const under_profile = runChoices(.{
        .provider = .{ .value = .grok, .source = .profile },
        .model = .{ .value = "grok-x", .source = .flag },
    });
    const profile_text = try under_profile.model_not_kept.?.text(alloc);
    defer alloc.free(profile_text);
    try std.testing.expectEqualStrings("--model grok-x is not kept for this session: it ran on grok from the launch profile, which applies while the profile is active", profile_text);

    const escaped = try (ModelNotKept{ .model = "evil\x1b[2Jmodel", .provider = .gateway, .why = .not_served }).text(alloc);
    defer alloc.free(escaped);
    try std.testing.expect(std.mem.findScalar(u8, escaped, 0x1b) == null);
}

test "a catalog that does not list the flagged model keeps the session's pair" {
    const unlisted = runChoices(.{
        .provider = .{ .value = .gateway, .source = .settings },
        .model = .{ .value = "remote-model", .source = .flag },
        .model_served = false,
    });
    try std.testing.expect(unlisted.pair == null);
    try std.testing.expectEqual(.not_served, unlisted.model_not_kept.?.why);
    // A catalog that cannot say lets the pair that ran stand.
    const unknown = runChoices(.{
        .provider = .{ .value = .gateway, .source = .settings },
        .model = .{ .value = "remote-model", .source = .flag },
    });
    try expectPair(.{ .provider = .gateway, .model = "remote-model" }, unknown.pair);
}

test "the note for a provider that is not kept holds no escape byte from its name" {
    var name: @FieldType(@FieldType(model_provider.ProviderId, "configured"), "bytes") = @splat(0);
    const raw = "corp\x1b[2Jlab";
    @memcpy(name[0..raw.len], raw);
    const not_kept = ProviderNotKept{ .provider = .{ .configured = .{ .bytes = name, .len = raw.len } }, .model_source = .env };
    const text = try not_kept.text(std.testing.allocator);
    defer std.testing.allocator.free(text);
    try std.testing.expect(std.mem.findScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.startsWith(u8, text, "--provider corp"));
    try std.testing.expect(std.mem.endsWith(u8, text, "outside FX_MODEL"));
}

test "a run's choices replace only what it chose, and Fast and Ultrafast exclude each other" {
    var model = "saved/model".*;
    const saved: DurableSessionPreferences = .{ .model = &model, .effort = .literal("medium"), .fast_mode = false, .ultrafast_mode = true };

    const none = saved.withRunChoices(.{});
    try std.testing.expect(!(RunChoices{}).any());
    try std.testing.expectEqualStrings("saved/model", none.model);
    try std.testing.expect(none.effort.eql(.literal("medium")));
    try std.testing.expect(none.ultrafast_mode and !none.fast_mode);

    const fast = saved.withRunChoices(.{ .effort = .literal("high"), .fast_mode = true });
    try std.testing.expect(fast.effort.eql(.literal("high")));
    try std.testing.expect(fast.fast_mode and !fast.ultrafast_mode);
    try std.testing.expectEqualStrings("saved/model", fast.model);

    const both = saved.withRunChoices(.{ .fast_mode = true, .ultrafast_mode = true, .pair = .{ .provider = .codex, .model = "chosen/model" } });
    try std.testing.expect(both.ultrafast_mode and !both.fast_mode);
    try std.testing.expectEqualStrings("chosen/model", both.model);
    try std.testing.expect(both.provider.eql(.codex));

    const off = saved.withRunChoices(.{ .ultrafast_mode = false });
    try std.testing.expect(!off.ultrafast_mode and !off.fast_mode);
}

/// Decodes persisted preferences; the caller owns the returned model.
pub fn parse_preferences(alloc: Allocator, value: std.json.Value) !DurableSessionPreferences {
    const raw = try requireObject(value);
    const legacy = raw.contains("connection_id") or raw.contains("model_id");
    const has_ultrafast_mode = raw.contains("ultrafast_mode");
    const object = if (legacy)
        if (has_ultrafast_mode)
            try exactObject(value, &.{ "connection_id", "model_id", "effort", "fast_mode", "ultrafast_mode" })
        else
            try exactObject(value, &.{ "connection_id", "model_id", "effort", "fast_mode" })
    else if (raw.contains("provider"))
        if (has_ultrafast_mode)
            try exactObject(value, &.{ "provider", "model", "effort", "fast_mode", "ultrafast_mode" })
        else
            try exactObject(value, &.{ "provider", "model", "effort", "fast_mode" })
    else if (has_ultrafast_mode)
        try exactObject(value, &.{ "model", "effort", "fast_mode", "ultrafast_mode" })
    else
        try exactObject(value, &.{ "model", "effort", "fast_mode" });
    const provider: model_provider.ProviderId = if (legacy) blk: {
        if (!std.mem.eql(u8, try requireString(object, "connection_id"), "vercel")) return error.InvalidDurableField;
        break :blk .gateway;
    } else if (object.contains("provider"))
        model_provider.parse_saved(object.get("provider").?) catch return error.InvalidDurableField
    else
        .gateway;
    const raw_model = try requireString(object, if (legacy) "model_id" else "model");
    // fx wrote a session with no model as an empty model for a while, for a
    // provider with no model of its own; it reads as `no_model`. Every other
    // saved model is a model id, as each codec check requires.
    const model = if (raw_model.len == 0 and !model_provider.hasDefaultModel(provider)) no_model else raw_model;
    try validateModel(model);
    const effort = types.ReasoningEffort.parse(try requireString(object, "effort")) orelse return error.InvalidDurableField;
    const fast_mode = try requireBool(object, "fast_mode");
    const ultrafast_mode = if (has_ultrafast_mode) try requireBool(object, "ultrafast_mode") else false;
    return .{ .provider = provider, .model = try alloc.dupe(u8, model), .effort = effort, .fast_mode = fast_mode, .ultrafast_mode = ultrafast_mode };
}

test "an empty saved model reads as no model, only for a provider with no model of fx's own" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "codex", "grok" }) |name| {
        const json = try alloc.print("{{\"provider\":\"{s}\",\"model\":\"\",\"effort\":\"auto\",\"fast_mode\":false}}", .{name});
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        var preferences = try parse_preferences(alloc, parsed.value);
        defer preferences.deinit(alloc);
        try std.testing.expectEqualStrings(no_model, preferences.model);
    }
    // AI Gateway and Google always have a model, so an empty one is damage.
    for ([_][]const u8{ "{\"provider\":\"gateway\",\"model\":\"\",\"effort\":\"auto\",\"fast_mode\":false}", "{\"model\":\"\",\"effort\":\"auto\",\"fast_mode\":false}" }) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidDurableField, parse_preferences(alloc, parsed.value));
    }
}

test "a session with no model passes every codec check by one rule" {
    const alloc = std.testing.allocator;
    // The model id fx saves for no model is valid for the parse, the state
    // check and the metadata check alike; an empty model is valid for none.
    try validateModelPreference(no_model);
    try std.testing.expectError(error.InvalidDurableField, validateModelPreference(""));
    const state_json = "{\"id\":\"no-model\",\"origin_workspace_root\":\"/workspace\",\"workspace_root\":\"/workspace\",\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\",\"preferences\":{\"provider\":\"codex\",\"model\":\"(no model selected)\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    var source = std.Io.Reader.fixed(state_json);
    var state = try decodeState(alloc, &source, .{});
    defer state.deinit(alloc);
    try std.testing.expect(isNoModel(state.preferences.model));
    try validateState(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try encodeState(state, &out.writer);
    var again_source = std.Io.Reader.fixed(out.written());
    var again = try decodeState(alloc, &again_source, .{});
    defer again.deinit(alloc);
    try std.testing.expect(isNoModel(again.preferences.model));
    try validateSessionMetadata(.{
        .id = "no-model",
        .origin_workspace_root = "/workspace",
        .workspace_root = "/workspace",
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = "en",
        .provider = .codex,
        .model = no_model,
        .effort = "auto",
        .fast_mode = false,
    });
}

test "legacy connection preferences decode through the shared state codec" {
    const state_json = "{\"id\":\"legacy\",\"origin_workspace_root\":\"/workspace\",\"workspace_root\":\"/workspace\",\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\",\"preferences\":{\"connection_id\":\"vercel\",\"model_id\":\"test/model\",\"effort\":\"high\",\"fast_mode\":true},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(a: Allocator, bytes: []const u8) !void {
            var source = std.Io.Reader.fixed(bytes);
            var state = try decodeState(a, &source, .{});
            defer state.deinit(a);
            try std.testing.expectEqual(model_provider.ProviderId.gateway, state.preferences.provider);
            try std.testing.expectEqualStrings("test/model", state.preferences.model);
            try std.testing.expectEqualStrings("high", state.preferences.effort.label());
            try std.testing.expect(state.preferences.fast_mode);
        }
    }.check, .{state_json});
}

test "legacy connection preferences reject unknown identities and mixed fields" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{
        "{\"connection_id\":\"custom\",\"model_id\":\"test\",\"effort\":\"auto\",\"fast_mode\":false}",
        "{\"connection_id\":\"vercel\",\"model_id\":\"test\",\"model\":\"other\",\"effort\":\"auto\",\"fast_mode\":false}",
        "{\"connection_id\":\"vercel\",\"model_id\":\"test\",\"provider\":\"codex\",\"effort\":\"auto\",\"fast_mode\":false}",
        "{\"connection_id\":\"vercel\",\"model_id\":\"\",\"effort\":\"auto\",\"fast_mode\":false}",
    }) |bytes| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (parse_preferences(alloc, parsed.value)) |value| {
            var owned = value;
            owned.deinit(alloc);
            return error.TestUnexpectedResult;
        } else |err| try std.testing.expect(err == error.InvalidSessionFormat or err == error.InvalidDurableField);
    }
}

pub const RecoveryToolState = enum {
    none,
    proven_unexecuted,
    confirmed,
    uncertain,
};

const TurnAuthority = struct {
    provider: model_provider.ProviderId,
    model: []u8,
    credential_source: ?types.CredentialSource = null,
    credential_identity: ?credential_authority.Identity = null,

    pub fn deinit(self: *TurnAuthority, alloc: Allocator) void {
        alloc.free(self.model);
        self.* = undefined;
    }

    pub fn dupe(self: TurnAuthority, alloc: Allocator) !TurnAuthority {
        return .{
            .provider = self.provider,
            .model = try alloc.dupe(u8, self.model),
            .credential_source = self.credential_source,
            .credential_identity = self.credential_identity,
        };
    }
};

pub const RecoveryCheckpoint = struct {
    version: u8 = 2,
    disposition: enum { continuable, history_only } = .continuable,
    turn_id: u64,
    user: session.UserTurn,
    assistant_source: []u8,
    execution: session.ExecutionMemory = .{},
    cause: types.ModelRecoveryCause,
    action: types.ModelRecoveryAction,
    tool_state: RecoveryToolState = .none,
    authority: TurnAuthority,
    requested_fast_mode: bool,
    fast_mode: bool,
    requested_ultrafast_mode: bool = false,
    ultrafast_mode: bool = false,
    max_provider_attempts: usize,
    consumed_provider_attempts: usize,
    outstanding_reservation: bool = false,

    /// Borrows the checkpoint's exact user and uncommitted response suffix.
    pub fn interruptedTurn(self: RecoveryCheckpoint) types.HistoryTurn {
        return .{ .interrupted = .{
            .user = self.user,
            .assistant = if (self.assistant_source.len > 0) self.assistant_source else null,
            .execution = self.execution,
            .terminal_reason = .failed,
        } };
    }

    pub fn deinit(self: *RecoveryCheckpoint, alloc: Allocator) void {
        session.freeUserTurn(alloc, self.user);
        alloc.free(self.assistant_source);
        session.freeExecutionMemory(alloc, self.execution);
        self.authority.deinit(alloc);
        self.* = undefined;
    }

    pub fn dupe(self: RecoveryCheckpoint, alloc: Allocator) !RecoveryCheckpoint {
        const user = try session.dupeUserTurn(alloc, self.user);
        errdefer session.freeUserTurn(alloc, user);
        const assistant_source = try alloc.dupe(u8, self.assistant_source);
        errdefer alloc.free(assistant_source);
        const execution = try types.dupeExecutionMemory(alloc, self.execution);
        errdefer session.freeExecutionMemory(alloc, execution);
        const authority = try self.authority.dupe(alloc);
        return .{
            .version = self.version,
            .disposition = self.disposition,
            .turn_id = self.turn_id,
            .user = user,
            .assistant_source = assistant_source,
            .execution = execution,
            .cause = self.cause,
            .action = self.action,
            .tool_state = self.tool_state,
            .authority = authority,
            .requested_fast_mode = self.requested_fast_mode,
            .fast_mode = self.fast_mode,
            .requested_ultrafast_mode = self.requested_ultrafast_mode,
            .ultrafast_mode = self.ultrafast_mode,
            .max_provider_attempts = self.max_provider_attempts,
            .consumed_provider_attempts = self.consumed_provider_attempts,
            .outstanding_reservation = self.outstanding_reservation,
        };
    }
};

/// An owned copy of `pending`, a turn a stop left, ready to go on. An
/// interrupted turn that does not hold fx's resume notice yet gets it after
/// its finished steps, then each text of `inputs` follows as steering the
/// model reads for the first time. The attempt budget starts over and no
/// reservation is outstanding. The CLI and libfx both go on through it, so the
/// same stop gives the model the same turn. A turn reads the notice once
/// (`tests/tla/durable/Resumption.tla` AtMostOneNotice). Owned by `alloc`; the
/// caller calls `deinit`.
pub fn resumedCheckpoint(
    alloc: Allocator,
    pending: RecoveryCheckpoint,
    stop: continuation.Stop,
    inputs: []const []const u8,
) !RecoveryCheckpoint {
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    var view = pending;
    const old = view.execution.steering;
    const after = view.execution.tool_steps.len;
    const notice = continuation.notice(stop, if (holdsResumeNotice(old)) .told else .untold);
    if (stop == .interrupted and notice == .none) {
        debug_trace.logf("session", "event=resume_notice_kept steering={d}", .{old.len});
    }
    const notice_count: usize = if (notice == .resumed) 1 else 0;
    const steering = try scratch.allocator().alloc(types.PersistedSteering, old.len + notice_count + inputs.len);
    @memcpy(steering[0..old.len], old);
    if (notice == .resumed) {
        steering[old.len] = .{ .text = @constCast(continuation.resume_notice), .after_tool_step_count = after };
    }
    for (inputs, steering[old.len + notice_count ..]) |input, *entry| {
        entry.* = .{ .text = @constCast(input), .after_tool_step_count = after };
    }
    view.execution.steering = steering;
    view.consumed_provider_attempts = 0;
    view.outstanding_reservation = false;
    // A stop between steps has no call to answer. A confirmed result is already a
    // finished step in the history. A call that never ran is not in it, so its
    // response's partial text goes too, as the CLI's resume does, and the model
    // cannot read a claim that the call ran.
    if (view.tool_state == .proven_unexecuted) view.assistant_source = @constCast("");
    view.tool_state = .none;
    return view.dupe(alloc);
}

fn holdsResumeNotice(steering: []const types.PersistedSteering) bool {
    for (steering) |entry| {
        if (std.mem.eql(u8, entry.text, continuation.resume_notice)) return true;
    }
    return false;
}

/// A result that a turn saved as its call finished. Borrows its strings and images.
pub const RecordedResult = struct {
    failed: bool,
    output: []const u8,
    images: []types.ToolImage = &.{},
};

/// The result that answers a call a stop left running (`continuation.answer`):
/// its recorded result, or a failed result saying it may have partly run. Borrows
/// `call_id`, `call_name` and `recorded`; a caller that keeps the result copies it.
pub fn answeredResult(call_id: []const u8, call_name: []const u8, recorded: ?RecordedResult) types.PersistedToolResult {
    const value: RecordedResult = switch (continuation.answer(if (recorded == null) .unrecorded else .recorded)) {
        .recorded => recorded.?,
        .may_have_partly_run => .{ .failed = true, .output = continuation.unfinished_call_output },
    };
    return .{
        .tool_images = value.images,
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast(call_name),
        .status = if (value.failed) .failure else .success,
        .output = @constCast(value.output),
        .output_bytes = value.output.len,
        .stored_output_bytes = value.output.len,
    };
}

/// A cumulative assistant prefix saved before `entries[first]`.
pub const RunningPrefix = struct { first: usize, text: []const u8 };

/// One running tool call candidate for `appendAnsweredRunning`. Borrows `call`
/// and `recorded`.
pub const AnsweredRunning = struct {
    call: types.ToolCall,
    recorded: ?RecordedResult,
};

/// Outcome of `appendAnsweredRunning`. `consumed_prefix` borrows from
/// `prefixes` and is empty when `count == 0` or no prefix ran.
pub const AnsweredRunningResult = struct {
    count: usize = 0,
    consumed_prefix: []const u8 = "",
};

/// Appends answered tool steps for each entry in `entries` not listed in
/// `represented` (skipping entries without a `recorded` result when
/// `recorded_only` is true), splitting batches at `prefixes` while advancing
/// the cumulative prefix even across skipped entries. Replaces
/// `execution.tool_steps` with a slice owned by `alloc`.
pub fn appendAnsweredRunning(
    alloc: Allocator,
    execution: *types.ExecutionMemory,
    entries: []const AnsweredRunning,
    represented: []const []const u8,
    prefixes: []const RunningPrefix,
    recorded_only: bool,
) !AnsweredRunningResult {
    if (entries.len == 0) return .{};
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const a = arena.allocator();
    const calls = try a.alloc(types.ToolCall, entries.len);
    const results = try a.alloc(types.PersistedToolResult, entries.len);
    var batches: std.ArrayList(types.ToolExecutionStep) = .empty;
    var count: usize = 0;
    var first: usize = 0;
    var text: ?[]const u8 = null;
    var previous: []const u8 = "";
    var remaining = prefixes;
    for (entries, 0..) |entry, i| {
        while (remaining.len > 0 and remaining[0].first == i) {
            if (count > first) {
                try batches.append(a, .{ .assistant = @constCast(text), .tool_calls = calls[first..count], .tool_results = results[first..count] });
                first = count;
            }
            // The stream saves its text so far. Only the new bytes belong
            // between the previous search results and this batch.
            const prefix = remaining[0].text;
            text = if (std.mem.startsWith(u8, prefix, previous)) prefix[previous.len..] else prefix;
            previous = prefix;
            remaining = remaining[1..];
        }
        if (containsCallId(represented, entry.call.id)) continue;
        if (recorded_only and entry.recorded == null) continue;
        calls[count] = entry.call;
        results[count] = answeredResult(entry.call.id, entry.call.name, entry.recorded);
        count += 1;
    }
    if (count == 0) return .{};
    if (count > first) try batches.append(a, .{ .assistant = @constCast(text), .tool_calls = calls[first..count], .tool_results = results[first..count] });
    const old = execution.tool_steps;
    const steps = try alloc.alloc(types.ToolExecutionStep, old.len + batches.items.len);
    errdefer alloc.free(steps);
    const owned = try types.dupeToolExecutionSteps(alloc, batches.items);
    @memcpy(steps[0..old.len], old);
    @memcpy(steps[old.len..], owned);
    alloc.free(owned);
    if (old.len > 0) alloc.free(old);
    execution.tool_steps = steps;
    return .{ .count = count, .consumed_prefix = previous };
}

fn containsCallId(ids: []const []const u8, id: []const u8) bool {
    for (ids) |candidate| if (std.mem.eql(u8, candidate, id)) return true;
    return false;
}

/// Whether `result` answers `call`, an `ask_user_question` call direct or
/// through `toolbox`, as one a stop left open: `answeredResult` gave it the
/// answer that it may have partly run. A turn that goes on asks it again
/// (D118). Allocates in `scratch`.
pub fn isStoppedQuestion(scratch: Allocator, call: types.ToolCall, result: types.PersistedToolResult) Allocator.Error!bool {
    if (result.provider_native or call.executionProvenance() != .fx_local) return false;
    if (!std.mem.eql(u8, call.id, result.tool_call_id)) return false;
    if (result.status != .failure or !std.mem.eql(u8, result.output, continuation.unfinished_call_output)) return false;
    const carried = try toolbox.carriedCall(scratch, call.name, call.arguments_json);
    const ran = if (carried) |run| run.name else call.name;
    return std.mem.eql(u8, ran, types.user_question_tool_name);
}

/// Whether the newest step of `execution` holds a question a stop left open.
fn holdsStoppedQuestion(alloc: Allocator, execution: types.ExecutionMemory) Allocator.Error!bool {
    if (execution.tool_steps.len == 0) return false;
    var scratch = std.heap.ArenaAllocator.init(alloc);
    defer scratch.deinit();
    const step = execution.tool_steps[execution.tool_steps.len - 1];
    for (step.tool_calls) |call| {
        for (step.tool_results) |result| {
            if (try isStoppedQuestion(scratch.allocator(), call, result)) return true;
        }
    }
    return false;
}

const copy_format_base: types.ExecutionMemory = .{};

/// The base a continuation of `stopped`, a turn as the session log holds
/// it, extends (`session_adapter.Session.setContinuesYielded`): the turn
/// itself, or the empty base of the copy format, which writes the whole turn
/// again, when a question it left open is asked again and its answer takes
/// the place of the one the log holds (D118).
pub fn continuationBase(alloc: Allocator, stopped: *const types.ExecutionMemory) Allocator.Error!*const types.ExecutionMemory {
    return if (try holdsStoppedQuestion(alloc, stopped.*)) &copy_format_base else stopped;
}

test "a question a stop left open is found by the call that ran, and only in the newest step" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const direct: types.ToolCall = .{ .id = "q1", .name = "ask_user_question", .arguments_json = "{\"questions\":[]}" };
    const carried: types.ToolCall = .{ .id = "q2", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}" };
    const shell: types.ToolCall = .{ .id = "s1", .name = "shell", .arguments_json = "{}" };
    try std.testing.expect(try isStoppedQuestion(arena, direct, answeredResult("q1", "ask_user_question", null)));
    try std.testing.expect(try isStoppedQuestion(arena, carried, answeredResult("q2", "toolbox", null)));
    try std.testing.expect(!try isStoppedQuestion(arena, shell, answeredResult("s1", "shell", null)));
    // A recorded answer, or another call's result, is no open question.
    try std.testing.expect(!try isStoppedQuestion(arena, direct, answeredResult("q1", "ask_user_question", .{ .failed = false, .output = "[]" })));
    try std.testing.expect(!try isStoppedQuestion(arena, direct, answeredResult("q2", "ask_user_question", null)));
    // Provider-executed calls and provider-native results are never open local questions.
    var provider_direct = direct;
    provider_direct.provenance = .provider_executed;
    try std.testing.expect(!try isStoppedQuestion(arena, provider_direct, answeredResult("q1", "ask_user_question", null)));
    var provider_carried = carried;
    provider_carried.provenance = .provider_executed;
    try std.testing.expect(!try isStoppedQuestion(arena, provider_carried, answeredResult("q2", "toolbox", null)));
    var payload_direct = direct;
    payload_direct.provider_result = "[]";
    try std.testing.expect(!try isStoppedQuestion(arena, payload_direct, answeredResult("q1", "ask_user_question", null)));
    var native_result = answeredResult("q1", "ask_user_question", null);
    native_result.provider_native = true;
    try std.testing.expect(!try isStoppedQuestion(arena, direct, native_result));

    var open_calls = [_]types.ToolCall{direct};
    var open_results = [_]types.PersistedToolResult{answeredResult("q1", "ask_user_question", null)};
    var shell_calls = [_]types.ToolCall{shell};
    var shell_results = [_]types.PersistedToolResult{answeredResult("s1", "shell", null)};
    var newest = [_]types.ToolExecutionStep{
        .{ .tool_calls = &shell_calls, .tool_results = &shell_results },
        .{ .tool_calls = &open_calls, .tool_results = &open_results },
    };
    var older = [_]types.ToolExecutionStep{ newest[1], newest[0] };
    const asks: types.ExecutionMemory = .{ .tool_steps = &newest };
    const answered_before: types.ExecutionMemory = .{ .tool_steps = &older };
    try std.testing.expect(try holdsStoppedQuestion(alloc, asks));
    try std.testing.expect(!try holdsStoppedQuestion(alloc, answered_before));
    try std.testing.expect(try continuationBase(alloc, &asks) != &asks);
    try std.testing.expectEqual(@as(usize, 0), (try continuationBase(alloc, &asks)).tool_steps.len);
    try std.testing.expect(try continuationBase(alloc, &answered_before) == &answered_before);
}

test "v1 round-trip of provider-executed question calls never restores user answers" {
    const alloc = std.testing.allocator;
    const answers = "[{\"question\":\"Q?\",\"answer\":\"A\"}]";
    var calls = [_]session.ToolCall{
        .{ .id = "p1", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed, .provider_result = answers },
        .{ .id = "p2", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{}}", .provenance = .provider_executed, .provider_result = answers },
    };
    var results = [_]session.PersistedToolResult{
        .{ .tool_call_id = @constCast("p1"), .tool_name = @constCast("ask_user_question"), .status = .success, .output = @constCast(answers), .output_bytes = answers.len, .stored_output_bytes = answers.len },
        .{ .tool_call_id = @constCast("p2"), .tool_name = @constCast("toolbox"), .status = .success, .output = @constCast(answers), .output_bytes = answers.len, .stored_output_bytes = answers.len },
    };
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("check") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);

    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, decoded.assistant.execution);
    for (messages.items[1..]) |rebuilt| {
        try std.testing.expect(!rebuilt.user_answer);
        try std.testing.expect(rebuilt.user_answer_source == null);
    }
}

test "tool call provenance survives durable codec round-trips" {
    const alloc = std.testing.allocator;
    const answers = "[{\"question\":\"Q?\",\"answer\":\"A\"}]";
    var calls = [_]session.ToolCall{
        .{ .id = "p-direct", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed },
        .{ .id = "p-toolbox", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{}}", .provenance = .provider_executed },
        .{ .id = "p-payload", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed, .provider_result = answers },
        .{ .id = "l-direct", .name = "ask_user_question", .arguments_json = "{}", .provenance = .fx_local },
        .{ .id = "l-toolbox", .name = "toolbox", .arguments_json = "{\"run\":\"ask_user_question\",\"arguments\":{}}", .provenance = .fx_local },
    };
    const mk = struct {
        fn res(id: []const u8, name: []const u8, out: []const u8) session.PersistedToolResult {
            return .{ .tool_call_id = @constCast(id), .tool_name = @constCast(name), .status = .success, .output = @constCast(out), .output_bytes = out.len, .stored_output_bytes = out.len };
        }
    }.res;
    var results = [_]session.PersistedToolResult{
        mk("p-direct", "ask_user_question", answers),
        mk("p-toolbox", "toolbox", answers),
        mk("p-payload", "ask_user_question", answers),
        mk("l-direct", "ask_user_question", answers),
        mk("l-toolbox", "toolbox", answers),
    };
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const assistant_turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("check") },
        .assistant = @constCast("done"),
        .execution = .{ .tool_steps = &steps },
    } };
    const interrupted_turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("stop") },
        .tool_call = .{ .id = "i-prov", .name = "ask_user_question", .arguments_json = "{}", .provenance = .provider_executed },
        .execution = .{ .tool_steps = &steps },
    } };
    const state: DurableSessionState = .{
        .id = @constCast("prov-state"),
        .origin_workspace_root = @constCast("/tmp/w"),
        .workspace_root = @constCast("/tmp/w"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{ .model = @constCast("openai/gpt-test"), .effort = .auto, .fast_mode = false },
        .history = @constCast(&[_]session.HistoryTurn{ assistant_turn, interrupted_turn }),
        .total_input_tokens = 1,
        .total_output_tokens = 1,
        .recovery_checkpoint = .{
            .turn_id = 3,
            .user = .{ .text = @constCast("open") },
            .assistant_source = @constCast(""),
            .execution = .{ .tool_steps = &steps },
            .cause = .response_interrupted,
            .action = .continuing_response,
            .authority = .{ .provider = .gateway, .model = @constCast("openai/gpt-test") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 2,
            .consumed_provider_attempts = 1,
        },
    };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    var reader = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &reader, .{});
    defer decoded.deinit(alloc);

    const execs = [_]session.ExecutionMemory{
        decoded.history[0].assistant.execution,
        decoded.history[1].interrupted.execution,
        decoded.recovery_checkpoint.?.execution,
    };
    const expected_prov = [_]types.ToolExecutionProvenance{ .provider_executed, .provider_executed, .provider_executed, .fx_local, .fx_local };
    const expected_ans = [_]bool{ false, false, false, true, true };
    var scratch_state = std.heap.ArenaAllocator.init(alloc);
    defer scratch_state.deinit();
    for (execs) |exec| {
        const step = exec.tool_steps[0];
        for (step.tool_calls, expected_prov) |call, want| {
            try std.testing.expectEqual(want, call.provenance);
            try std.testing.expectEqual(want, call.executionProvenance());
        }
        try std.testing.expect(!try isStoppedQuestion(scratch_state.allocator(), step.tool_calls[0], answeredResult("p-direct", "ask_user_question", null)));
        try std.testing.expect(!try isStoppedQuestion(scratch_state.allocator(), step.tool_calls[1], answeredResult("p-toolbox", "toolbox", null)));
        try std.testing.expect(try isStoppedQuestion(scratch_state.allocator(), step.tool_calls[3], answeredResult("l-direct", "ask_user_question", null)));
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try session.appendExecutionMemoryChatMessages(alloc, &messages, exec);
        for (messages.items[1..], expected_ans) |rebuilt, want| {
            try std.testing.expectEqual(want, rebuilt.user_answer);
            try std.testing.expectEqual(want, rebuilt.user_answer_source != null);
        }
    }
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, decoded.history[1].interrupted.tool_call.?.provenance);

    // writeToolCalls / parseToolCalls (used by journal tool_intent).
    var intent_buf: std.Io.Writer.Allocating = .init(alloc);
    defer intent_buf.deinit();
    try writeToolCalls(&intent_buf.writer, &calls);
    var intent_parsed = try std.json.parseFromSlice(std.json.Value, alloc, intent_buf.written(), .{});
    defer intent_parsed.deinit();
    const intent_calls = try parseToolCalls(alloc, intent_parsed.value);
    defer session.freeToolCallSlice(alloc, intent_calls);
    for (intent_calls, expected_prov) |call, want| try std.testing.expectEqual(want, call.provenance);

    // Non-object arguments on a provider_executed call with null provider_result
    // and provider_native == false are preserved (both step and interrupted).
    var prov_non_obj = [_]session.ToolCall{.{ .id = "p-arr", .name = "native_tool", .arguments_json = "[]", .provenance = .provider_executed }};
    var prov_res = [_]session.PersistedToolResult{mk("p-arr", "native_tool", "ok")};
    var prov_steps = [_]session.ToolExecutionStep{.{ .tool_calls = &prov_non_obj, .tool_results = &prov_res }};
    const prov_turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("arr") },
        .tool_call = prov_non_obj[0],
        .execution = .{ .tool_steps = &prov_steps },
    } };
    var prov_enc: std.Io.Writer.Allocating = .init(alloc);
    defer prov_enc.deinit();
    try writeHistoryTurn(&prov_enc.writer, prov_turn);
    var prov_parsed = try std.json.parseFromSlice(std.json.Value, alloc, prov_enc.written(), .{});
    defer prov_parsed.deinit();
    const prov_dec = try parseHistoryTurn(alloc, prov_parsed.value);
    defer session.freeHistoryTurn(alloc, prov_dec);
    try std.testing.expectEqualStrings("[]", prov_dec.interrupted.execution.tool_steps[0].tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, prov_dec.interrupted.execution.tool_steps[0].tool_calls[0].provenance);
    try std.testing.expect(prov_dec.interrupted.execution.tool_steps[0].tool_calls[0].provenance_known);
    try std.testing.expectEqualStrings("[]", prov_dec.interrupted.tool_call.?.arguments_json);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, prov_dec.interrupted.tool_call.?.provenance);
    try std.testing.expect(prov_dec.interrupted.tool_call.?.provenance_known);
}

test "legacy durable tool call without provenance opens and stays untrusted as user answer" {
    const alloc = std.testing.allocator;
    const legacy =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"old\",\"images\":[]},\"assistant\":\"done\"," ++
        "\"execution\":{\"schema_version\":1,\"tool_steps\":[{\"assistant\":null," ++
        "\"tool_calls\":[" ++
        "{\"id\":\"q1\",\"name\":\"ask_user_question\",\"arguments_json\":\"{\\\"questions\\\":[]}\",\"provider_result\":null}," ++
        "{\"id\":\"q2\",\"name\":\"toolbox\",\"arguments_json\":\"{\\\"run\\\":\\\"ask_user_question\\\",\\\"arguments\\\":{\\\"questions\\\":[]}}\",\"provider_result\":null}," ++
        "{\"id\":\"r1\",\"name\":\"read_file\",\"arguments_json\":\"{\\\"path\\\":\\\"a.txt\\\"}\",\"provider_result\":null}" ++
        "],\"tool_results\":[" ++
        "{\"tool_call_id\":\"q1\",\"tool_name\":\"ask_user_question\",\"status\":\"success\",\"output\":\"[{\\\"question\\\":\\\"Q?\\\",\\\"answer\\\":\\\"OLD\\\"}]\",\"output_handle\":null,\"preview\":null,\"output_bytes\":32,\"stored_output_bytes\":32,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1}," ++
        "{\"tool_call_id\":\"q2\",\"tool_name\":\"toolbox\",\"status\":\"success\",\"output\":\"[{\\\"question\\\":\\\"Q?\\\",\\\"answer\\\":\\\"OLD\\\"}]\",\"output_handle\":null,\"preview\":null,\"output_bytes\":32,\"stored_output_bytes\":32,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1}," ++
        "{\"tool_call_id\":\"r1\",\"tool_name\":\"read_file\",\"status\":\"success\",\"output\":\"ok\",\"output_handle\":null,\"preview\":null,\"output_bytes\":2,\"stored_output_bytes\":2,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1}" ++
        "]}],\"files\":[]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const first = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, first);

    // Re-encoding and decoding must not promote unknown provenance to fx_local.
    var reencoded: std.Io.Writer.Allocating = .init(alloc);
    defer reencoded.deinit();
    try writeHistoryTurn(&reencoded.writer, first);
    try std.testing.expect(std.mem.find(u8, reencoded.written(), "\"provenance\"") == null);
    var reparsed = try std.json.parseFromSlice(std.json.Value, alloc, reencoded.written(), .{});
    defer reparsed.deinit();
    const second = try parseHistoryTurn(alloc, reparsed.value);
    defer session.freeHistoryTurn(alloc, second);

    for ([_]session.HistoryTurn{ first, second }) |turn| {
        const calls = turn.assistant.execution.tool_steps[0].tool_calls;
        for (calls) |call| {
            // Wire provenance stays fx_local so old non-question calls still replay to strict providers.
            try std.testing.expectEqual(types.ToolExecutionProvenance.fx_local, call.provenance);
            try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, call.executionProvenance());
        }
        try std.testing.expect(!try isStoppedQuestion(alloc, calls[0], answeredResult("q1", "ask_user_question", null)));
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try session.appendExecutionMemoryChatMessages(alloc, &messages, turn.assistant.execution);
        for (messages.items[1..]) |rebuilt| {
            try std.testing.expect(!rebuilt.user_answer);
            try std.testing.expect(rebuilt.user_answer_source == null);
        }
    }
}

test "legacy saved tool calls with removed for_edit and edit_range open and replay" {
    const alloc = std.testing.allocator;
    const legacy =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"old\",\"images\":[]},\"assistant\":\"done\"," ++
        "\"execution\":{\"schema_version\":1,\"tool_steps\":[{\"assistant\":null," ++
        "\"tool_calls\":[" ++
        "{\"id\":\"r1\",\"name\":\"read_file\",\"arguments_json\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"start_line\\\":1,\\\"line_count\\\":1,\\\"for_edit\\\":true}\",\"provider_result\":null}," ++
        "{\"id\":\"e1\",\"name\":\"edit_file\",\"arguments_json\":\"{\\\"path\\\":\\\"a.txt\\\",\\\"old_string\\\":\\\"a\\\",\\\"edit_range\\\":\\\"v1:1:1:00\\\",\\\"new_string\\\":\\\"b\\\"}\",\"provider_result\":null}" ++
        "],\"tool_results\":[" ++
        "{\"tool_call_id\":\"r1\",\"tool_name\":\"read_file\",\"status\":\"success\",\"output\":\"<path>a.txt</path>\\n<content>\\n1\\ta\\n</content>\\n<edit_range>v1:1:1:00</edit_range>\",\"output_handle\":null,\"preview\":null,\"output_bytes\":78,\"stored_output_bytes\":78,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1}," ++
        "{\"tool_call_id\":\"e1\",\"tool_name\":\"edit_file\",\"status\":\"success\",\"output\":\"Edited a.txt\",\"output_handle\":null,\"preview\":null,\"output_bytes\":12,\"stored_output_bytes\":12,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":2}" ++
        "]}],\"files\":[]}}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, legacy, .{});
    defer parsed.deinit();
    const turn = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, turn);
    var messages: std.ArrayList(types.ChatMessage) = .empty;
    defer messages.deinit(alloc);
    try session.appendExecutionMemoryChatMessages(alloc, &messages, turn.assistant.execution);
    try std.testing.expectEqual(@as(usize, 2), turn.assistant.execution.tool_steps[0].tool_calls.len);
    try std.testing.expect(messages.items.len >= 3);
}

test "durable tool call rejects invalid provenance values without leaking" {
    const alloc = std.testing.allocator;
    const bad_values = [_][]const u8{ "null", "true", "false", "0", "\"\"", "\"unknown\"", "\"FX_LOCAL\"", "[102,120]", "{}" };
    for ([_][]const u8{ "null", "\"payload\"" }) |provider_result| {
        for (bad_values) |bad| {
            const raw = try alloc.print("{{\"id\":\"c\",\"name\":\"read_file\",\"arguments_json\":\"{{}}\",\"provider_result\":{s},\"provenance\":{s}}}", .{ provider_result, bad });
            defer alloc.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
            defer parsed.deinit();
            try std.testing.expectError(error.InvalidSessionFormat, parseToolCall(alloc, parsed.value));
        }
    }
    // Contradictory provider_result with fx_local provenance normalizes fail-closed.
    const raw_conflict = "{\"id\":\"c\",\"name\":\"ask_user_question\",\"arguments_json\":\"{}\",\"provider_result\":\"[]\",\"provenance\":\"fx_local\"}";
    var conflict_parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw_conflict, .{});
    defer conflict_parsed.deinit();
    const conflict = try parseToolCall(alloc, conflict_parsed.value);
    defer session.freeToolCall(alloc, conflict);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, conflict.provenance);
    try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, conflict.executionProvenance());
}

test "seeded fuzz: tool call provenance round-trip and legacy records stay fail-closed" {
    const alloc = std.testing.allocator;
    var prng = std.Random.DefaultPrng.init(0x5f201408);
    const rand = prng.random();
    const answers = "[{\"question\":\"Q?\",\"answer\":\"A\"}]";
    const names = [_][]const u8{ "ask_user_question", "toolbox", "read_file", "exa_search" };
    const args_list = [_][]const u8{
        "{}",
        "{\"questions\":[]}",
        "{\"run\":\"ask_user_question\",\"arguments\":{\"questions\":[]}}",
        "{\"search\":\"ask_user_question\"}",
    };
    for (0..400) |trial| {
        const name = names[rand.uintLessThan(usize, names.len)];
        const args = if (std.mem.eql(u8, name, "toolbox") and rand.boolean()) args_list[2] else args_list[rand.uintLessThan(usize, args_list.len)];
        const is_provider = rand.boolean();
        const has_payload = rand.boolean();
        const provider_native = rand.boolean();
        const legacy_omitted = rand.boolean();
        const id = try alloc.print("f{d}", .{trial});
        defer alloc.free(id);

        if (legacy_omitted) {
            const pr_json = if (has_payload) "\"[]\"" else "null";
            const raw = try alloc.print("[{{\"id\":\"{s}\",\"name\":\"{s}\",\"arguments_json\":\"{{}}\",\"provider_result\":{s}}}]", .{ id, name, pr_json });
            defer alloc.free(raw);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, raw, .{});
            defer parsed.deinit();
            const decoded = try parseToolCalls(alloc, parsed.value);
            defer session.freeToolCallSlice(alloc, decoded);
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try writeToolCalls(&out.writer, decoded);
            var reparsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer reparsed.deinit();
            const again = try parseToolCalls(alloc, reparsed.value);
            defer session.freeToolCallSlice(alloc, again);
            try std.testing.expectEqual(has_payload, std.mem.find(u8, out.written(), "\"provenance\":\"provider_executed\"") != null);
            try std.testing.expect(std.mem.find(u8, out.written(), "\"provenance\":\"fx_local\"") == null);
            try std.testing.expectEqual(types.ToolExecutionProvenance.provider_executed, again[0].executionProvenance());
            continue;
        }

        var calls = [_]session.ToolCall{.{
            .id = id,
            .name = name,
            .arguments_json = args,
            .provenance = if (is_provider) .provider_executed else .fx_local,
            .provider_result = if (has_payload) answers else null,
        }};
        var results = [_]session.PersistedToolResult{.{
            .tool_call_id = id,
            .tool_name = @constCast(name),
            .status = .success,
            .output = @constCast(answers),
            .output_bytes = answers.len,
            .stored_output_bytes = answers.len,
            .provider_native = provider_native,
        }};
        var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        const turn: session.HistoryTurn = if (rand.boolean())
            .{ .assistant = .{ .user = .{ .text = @constCast("u") }, .assistant = @constCast("a"), .execution = .{ .tool_steps = &steps } } }
        else
            .{ .interrupted = .{ .user = .{ .text = @constCast("u") }, .tool_call = calls[0], .execution = .{ .tool_steps = &steps } } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const exec = switch (decoded) {
            .assistant => |e| e.execution,
            .interrupted => |e| e.execution,
            else => unreachable,
        };
        const want_prov: types.ToolExecutionProvenance = if (is_provider or has_payload) .provider_executed else .fx_local;
        try std.testing.expectEqual(want_prov, exec.tool_steps[0].tool_calls[0].provenance);
        try std.testing.expectEqual(want_prov, exec.tool_steps[0].tool_calls[0].executionProvenance());
        if (decoded == .interrupted) try std.testing.expectEqual(want_prov, decoded.interrupted.tool_call.?.provenance);
        var messages: std.ArrayList(types.ChatMessage) = .empty;
        defer messages.deinit(alloc);
        try session.appendExecutionMemoryChatMessages(alloc, &messages, exec);
        const is_q = std.mem.eql(u8, name, "ask_user_question") or (std.mem.eql(u8, name, "toolbox") and std.mem.eql(u8, args, args_list[2]));
        const want_ans = is_q and !is_provider and !has_payload and !provider_native;
        try std.testing.expectEqual(want_ans, messages.items[1].user_answer);
        try std.testing.expectEqual(want_ans, messages.items[1].user_answer_source != null);
        // Re-encoding after decode is byte-identical.
        var reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer reencoded.deinit();
        try writeHistoryTurn(&reencoded.writer, decoded);
        try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
    }
}

test "appendAnsweredRunning splits cumulative prefixes, skips represented, and preserves empty vs null deltas" {
    const alloc = std.testing.allocator;
    const c1: types.ToolCall = .{ .id = "s1", .name = "exa_search", .arguments_json = "{\"q\":\"1\"}", .provenance = .provider_executed };
    const c2: types.ToolCall = .{ .id = "s2", .name = "exa_search", .arguments_json = "{\"q\":\"2\"}", .provenance = .provider_executed };
    const c3: types.ToolCall = .{ .id = "s3", .name = "exa_search", .arguments_json = "{\"q\":\"3\"}", .provenance = .provider_executed };
    const c4: types.ToolCall = .{ .id = "local", .name = "shell", .arguments_json = "{}" };
    const entries = [_]AnsweredRunning{
        .{ .call = c1, .recorded = .{ .failed = false, .output = "r1" } },
        .{ .call = c2, .recorded = .{ .failed = false, .output = "r2" } },
        .{ .call = c3, .recorded = .{ .failed = true, .output = "err3" } },
        .{ .call = c4, .recorded = null },
    };

    // Cumulative prefixes, duplicate same-string delta (""), and skipped unrecorded in recorded_only mode.
    {
        var exec: types.ExecutionMemory = .{};
        defer types.freeExecutionMemory(alloc, exec);
        const prefixes = [_]RunningPrefix{
            .{ .first = 0, .text = "A" },
            .{ .first = 1, .text = "A" },
            .{ .first = 2, .text = "AB" },
        };
        const res = try appendAnsweredRunning(alloc, &exec, &entries, &.{}, &prefixes, true);
        try std.testing.expectEqual(@as(usize, 3), res.count);
        try std.testing.expectEqualStrings("AB", res.consumed_prefix);
        try std.testing.expectEqual(@as(usize, 3), exec.tool_steps.len);
        try std.testing.expectEqualStrings("A", exec.tool_steps[0].assistant.?);
        try std.testing.expectEqualStrings("", exec.tool_steps[1].assistant.?);
        try std.testing.expectEqualStrings("B", exec.tool_steps[2].assistant.?);
        try std.testing.expectEqual(types.PersistedToolStatus.failure, exec.tool_steps[2].tool_results[0].status);
    }

    // Skipped represented entry still advances cumulative `previous` prefix for later entries.
    {
        var exec: types.ExecutionMemory = .{};
        defer types.freeExecutionMemory(alloc, exec);
        const prefixes = [_]RunningPrefix{
            .{ .first = 0, .text = "Head" },
            .{ .first = 2, .text = "HeadTail" },
        };
        const res = try appendAnsweredRunning(alloc, &exec, entries[0..3], &.{ "s1", "s2" }, &prefixes, true);
        try std.testing.expectEqual(@as(usize, 1), res.count);
        try std.testing.expectEqualStrings("HeadTail", res.consumed_prefix);
        try std.testing.expectEqual(@as(usize, 1), exec.tool_steps.len);
        try std.testing.expectEqualStrings("Tail", exec.tool_steps[0].assistant.?);
        try std.testing.expectEqualStrings("s3", exec.tool_steps[0].tool_calls[0].id);
    }

    // Non-prefix reset keeps the new text; when no prefix existed, assistant stays null.
    {
        var exec: types.ExecutionMemory = .{};
        defer types.freeExecutionMemory(alloc, exec);
        const prefixes = [_]RunningPrefix{
            .{ .first = 1, .text = "First" },
            .{ .first = 2, .text = "Reset" },
        };
        const res = try appendAnsweredRunning(alloc, &exec, entries[0..3], &.{}, &prefixes, true);
        try std.testing.expectEqual(@as(usize, 3), res.count);
        try std.testing.expect(exec.tool_steps[0].assistant == null);
        try std.testing.expectEqualStrings("First", exec.tool_steps[1].assistant.?);
        try std.testing.expectEqualStrings("Reset", exec.tool_steps[2].assistant.?);
    }

    // When all entries are represented, nothing is appended and consumed_prefix stays empty.
    {
        var exec: types.ExecutionMemory = .{};
        defer types.freeExecutionMemory(alloc, exec);
        const prefixes = [_]RunningPrefix{.{ .first = 0, .text = "Head" }};
        const res = try appendAnsweredRunning(alloc, &exec, entries[0..1], &.{"s1"}, &prefixes, true);
        try std.testing.expectEqual(@as(usize, 0), res.count);
        try std.testing.expectEqualStrings("", res.consumed_prefix);
        try std.testing.expectEqual(@as(usize, 0), exec.tool_steps.len);
    }
}

/// The checkpoint that goes on from an interrupted history turn: its user
/// turn and finished steps, with no partial reply and nothing sent yet.
/// Owned by `alloc`; the caller calls `deinit`.
pub fn stoppedTurnCheckpoint(
    alloc: Allocator,
    entry: types.InterruptedHistoryTurn,
    provider: model_provider.ProviderId,
    model: []const u8,
    stop: continuation.Stop,
) !RecoveryCheckpoint {
    const pending = unsentTurnCheckpoint(entry.user, entry.execution, provider, model);
    return resumedCheckpoint(alloc, pending, stop, &.{});
}

/// The checkpoint of an unsent turn, as the agent loop saves it. It borrows
/// `user`, `execution`, and `model`; a caller that keeps it copies it.
pub fn unsentTurnCheckpoint(
    user: types.UserTurn,
    execution: types.ExecutionMemory,
    provider: model_provider.ProviderId,
    model: []const u8,
) RecoveryCheckpoint {
    return .{
        .turn_id = debug_trace.nextTurnId(),
        .user = user,
        .assistant_source = @constCast(""),
        .execution = execution,
        .cause = .network_interrupted,
        .action = .retrying_request,
        .tool_state = .none,
        .authority = .{ .provider = provider, .model = @constCast(model) },
        .requested_fast_mode = false,
        .fast_mode = false,
        // As the agent loop saves it: no cap of its own.
        .max_provider_attempts = std.math.maxInt(u16) + 1,
        .consumed_provider_attempts = 0,
        .outstanding_reservation = false,
    };
}

test "a stopped turn's checkpoint adds the resume notice only after an interruption" {
    const alloc = std.testing.allocator;
    var steps = [_]types.ToolExecutionStep{ .{}, .{} };
    const entry: types.InterruptedHistoryTurn = .{
        .user = .{ .text = @constCast("work") },
        .execution = .{ .tool_steps = &steps },
    };

    var yielded = try stoppedTurnCheckpoint(alloc, entry, .gateway, "test/model", .yielded);
    defer yielded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), yielded.execution.steering.len);
    try std.testing.expect(!yielded.outstanding_reservation);

    var interrupted = try stoppedTurnCheckpoint(alloc, entry, .gateway, "test/model", .interrupted);
    defer interrupted.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), interrupted.execution.steering.len);
    try std.testing.expectEqualStrings(continuation.resume_notice, interrupted.execution.steering[0].text);
    try std.testing.expectEqual(@as(usize, 2), interrupted.execution.steering[0].after_tool_step_count);
}

test "a resumed checkpoint keeps its steering, then the notice and the inputs after the finished steps" {
    const alloc = std.testing.allocator;
    var steps = [_]types.ToolExecutionStep{ .{}, .{} };
    var old = [_]types.PersistedSteering{.{ .text = @constCast("old note"), .after_tool_step_count = 1 }};
    const pending: RecoveryCheckpoint = .{
        .turn_id = 1,
        .user = .{ .text = @constCast("work") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &steps, .steering = &old },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 2,
        .outstanding_reservation = true,
    };

    var resumed = try resumedCheckpoint(alloc, pending, .interrupted, &.{"first input"});
    defer resumed.deinit(alloc);
    const steering = resumed.execution.steering;
    try std.testing.expectEqual(@as(usize, 3), steering.len);
    try std.testing.expectEqualStrings("old note", steering[0].text);
    try std.testing.expectEqualStrings(continuation.resume_notice, steering[1].text);
    try std.testing.expectEqual(@as(usize, 2), steering[1].after_tool_step_count);
    try std.testing.expectEqualStrings("first input", steering[2].text);
    try std.testing.expectEqual(@as(usize, 2), steering[2].after_tool_step_count);
    try std.testing.expectEqual(@as(usize, 0), resumed.consumed_provider_attempts);
    try std.testing.expect(!resumed.outstanding_reservation);

    var quiet = try resumedCheckpoint(alloc, pending, .yielded, &.{});
    defer quiet.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), quiet.execution.steering.len);
    try std.testing.expectEqualStrings("old note", quiet.execution.steering[0].text);
}

test "a turn resumed again keeps its one resume notice where the model first saw it" {
    const alloc = std.testing.allocator;
    var steps = [_]types.ToolExecutionStep{.{}};
    const pending: RecoveryCheckpoint = .{
        .turn_id = 1,
        .user = .{ .text = @constCast("work") },
        .assistant_source = @constCast(""),
        .execution = .{ .tool_steps = &steps },
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };

    var first = try resumedCheckpoint(alloc, pending, .interrupted, &.{});
    defer first.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 1), first.execution.steering.len);
    try std.testing.expectEqual(@as(usize, 1), first.execution.steering[0].after_tool_step_count);

    // The turn finishes another step, then is interrupted again.
    var more_steps = [_]types.ToolExecutionStep{ .{}, .{} };
    var later = first;
    later.execution.tool_steps = &more_steps;
    var third = try resumedCheckpoint(alloc, later, .interrupted, &.{"steer"});
    defer third.deinit(alloc);
    const steering = third.execution.steering;
    try std.testing.expectEqual(@as(usize, 2), steering.len);
    try std.testing.expectEqualStrings(continuation.resume_notice, steering[0].text);
    try std.testing.expectEqual(@as(usize, 1), steering[0].after_tool_step_count);
    try std.testing.expectEqualStrings("steer", steering[1].text);
    try std.testing.expectEqual(@as(usize, 2), steering[1].after_tool_step_count);

    var yielded = try resumedCheckpoint(alloc, third, .yielded, &.{});
    defer yielded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 2), yielded.execution.steering.len);
    try std.testing.expectEqualStrings(continuation.resume_notice, yielded.execution.steering[0].text);
    try std.testing.expectEqualStrings("steer", yielded.execution.steering[1].text);
}

test "an answered call keeps its recorded result, or says it may have partly run" {
    var images = [_]types.ToolImage{.{ .data = @constCast("png-bytes"), .mime_type = @constCast("image/png") }};
    const recorded = answeredResult("call-1", "read", .{ .failed = false, .output = "done", .images = &images });
    try std.testing.expectEqualStrings("call-1", recorded.tool_call_id);
    try std.testing.expectEqualStrings("read", recorded.tool_name);
    try std.testing.expectEqual(types.PersistedToolStatus.success, recorded.status);
    try std.testing.expectEqualStrings("done", recorded.output);
    try std.testing.expectEqual(@as(usize, 4), recorded.stored_output_bytes);
    try std.testing.expectEqual(@as(usize, 1), recorded.tool_images.len);

    const partly_run = answeredResult("call-2", "bash", null);
    try std.testing.expectEqualStrings("call-2", partly_run.tool_call_id);
    try std.testing.expectEqualStrings("bash", partly_run.tool_name);
    try std.testing.expectEqual(types.PersistedToolStatus.failure, partly_run.status);
    try std.testing.expectEqualStrings(continuation.unfinished_call_output, partly_run.output);
    try std.testing.expectEqual(continuation.unfinished_call_output.len, partly_run.output_bytes);
    try std.testing.expectEqual(@as(usize, 0), partly_run.tool_images.len);
}

test "a resumed turn that stopped between steps carries no tool-state prompt" {
    const alloc = std.testing.allocator;
    var steps = [_]types.ToolExecutionStep{.{}};
    for ([_]RecoveryToolState{ .confirmed, .proven_unexecuted }) |state| {
        const pending: RecoveryCheckpoint = .{
            .turn_id = 1,
            .user = .{ .text = @constCast("work") },
            .assistant_source = @constCast("Let me check."),
            .execution = .{ .tool_steps = &steps },
            .cause = .network_interrupted,
            .action = .retrying_request,
            .tool_state = state,
            .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 0,
        };
        var resumed = try resumedCheckpoint(alloc, pending, .interrupted, &.{});
        defer resumed.deinit(alloc);
        try std.testing.expectEqual(RecoveryToolState.none, resumed.tool_state);
    }
}

pub const DurableSessionState = struct {
    id: []u8,
    origin_workspace_root: []u8,
    workspace_root: []u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    conversation_language: session.ConversationLanguage,
    preferences: DurableSessionPreferences,
    history: []session.HistoryTurn,
    context_history_start: usize = 0,
    total_input_tokens: u64,
    total_output_tokens: u64,
    permission_state: session_permission_state.State = .{},
    /// Last ordinary history commit correlated to durable subagent work. This
    /// control-only marker is not included in model history.
    last_subagent_work_id: ?[]u8 = null,
    /// True only for a parent-owned subagent session. This durable identity
    /// keeps the session private even if owner sidecar publication is
    /// interrupted immediately after creation.
    subagent_child: bool = false,
    /// Active control state. It is never projected into model history and a
    /// restored checkpoint requires explicit host authority before any send.
    recovery_checkpoint: ?RecoveryCheckpoint = null,

    pub fn deinit(self: *DurableSessionState, alloc: Allocator) void {
        alloc.free(self.id);
        alloc.free(self.origin_workspace_root);
        alloc.free(self.workspace_root);
        self.preferences.deinit(alloc);
        session.freeHistoryTurnSlice(alloc, self.history);
        self.permission_state.deinit(alloc);
        if (self.last_subagent_work_id) |id| alloc.free(id);
        if (self.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        self.* = undefined;
    }

    /// Retains legacy recovery evidence without granting permission to replay its route.
    pub fn archive_legacy_recovery(self: *DurableSessionState, alloc: Allocator) !bool {
        const checkpoint = if (self.recovery_checkpoint) |*value| value else return false;
        if (checkpoint.disposition != .history_only) return false;
        const turn = try session.dupeHistoryTurn(alloc, checkpoint.interruptedTurn());
        errdefer session.freeHistoryTurn(alloc, turn);
        const len = try std.math.add(usize, self.history.len, 1);
        self.history = try alloc.realloc(self.history, len);
        self.history[len - 1] = turn;
        checkpoint.deinit(alloc);
        self.recovery_checkpoint = null;
        return true;
    }

    pub fn dupe(self: DurableSessionState, alloc: Allocator) !DurableSessionState {
        const id = try alloc.dupe(u8, self.id);
        errdefer alloc.free(id);
        const origin_workspace_root = try alloc.dupe(u8, self.origin_workspace_root);
        errdefer alloc.free(origin_workspace_root);
        const workspace_root = try alloc.dupe(u8, self.workspace_root);
        errdefer alloc.free(workspace_root);
        const preferences = try self.preferences.dupe(alloc);
        errdefer {
            var owned_preferences = preferences;
            owned_preferences.deinit(alloc);
        }
        const history = try dupeHistory(alloc, self.history);
        errdefer session.freeHistoryTurnSlice(alloc, history);
        const last_subagent_work_id = if (self.last_subagent_work_id) |work_id|
            try alloc.dupe(u8, work_id)
        else
            null;
        errdefer if (last_subagent_work_id) |work_id| alloc.free(work_id);
        const recovery_checkpoint = if (self.recovery_checkpoint) |checkpoint|
            try checkpoint.dupe(alloc)
        else
            null;
        const permission_state = try session_permission_state.dupe(
            alloc,
            self.permission_state,
        );

        return .{
            .id = id,
            .origin_workspace_root = origin_workspace_root,
            .workspace_root = workspace_root,
            .created_at_ms = self.created_at_ms,
            .updated_at_ms = self.updated_at_ms,
            .conversation_language = self.conversation_language,
            .preferences = preferences,
            .history = history,
            .context_history_start = self.context_history_start,
            .total_input_tokens = self.total_input_tokens,
            .total_output_tokens = self.total_output_tokens,
            .permission_state = permission_state,
            .last_subagent_work_id = last_subagent_work_id,
            .subagent_child = self.subagent_child,
            .recovery_checkpoint = recovery_checkpoint,
        };
    }
};

pub const session_metadata_schema_version: u8 = 4;
pub const max_session_metadata_bytes: usize = 64 * 1024;
pub const max_session_title_bytes: usize = 240;

pub const SessionMetadata = struct {
    schema_version: u8 = session_metadata_schema_version,
    id: []const u8,
    origin_workspace_root: []const u8,
    workspace_root: []const u8,
    created_at_ms: i64,
    updated_at_ms: i64,
    conversation_language: []const u8,
    provider: model_provider.ProviderId,
    model: []const u8,
    effort: []const u8,
    fast_mode: bool,
    /// Omitted when false so schema-v4 headers remain readable by old binaries.
    ultrafast_mode: ?bool = null,
    title: ?[]const u8 = null,
    subagent_child: bool = false,
};

pub const DecodedSessionMetadata = std.json.Parsed(SessionMetadata);
pub const max_permission_state_bytes: usize = 1024 * 1024;
pub const max_recovery_checkpoint_bytes: usize = context_limits.emergency_ceiling_bytes;

pub fn decodeSessionMetadata(
    alloc: Allocator,
    bytes: []const u8,
) !DecodedSessionMetadata {
    if (bytes.len == 0 or bytes.len > max_session_metadata_bytes) {
        return error.SessionMetadataTooLarge;
    }
    // Every text field must be UTF-8 (`validateSessionMetadata`), which a
    // JSON writer saves as a string, so one saved as an array of numbers is
    // not fx's.
    var parsed = json_decode.text_only.parseFromSlice(SessionMetadata, alloc, bytes, .{
        .allocate = .alloc_always,
        .ignore_unknown_fields = false,
        .max_value_len = max_session_metadata_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidSessionMetadata,
    };
    errdefer parsed.deinit();
    validateSessionMetadata(parsed.value) catch return error.InvalidSessionMetadata;
    return parsed;
}

pub fn encodePermissionState(
    alloc: Allocator,
    state: session_permission_state.State,
) ![]u8 {
    try session_permission_state.validate(state);
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    try writePermissionState(&out.writer, state);
    if (out.written().len == 0 or out.written().len > max_permission_state_bytes) {
        return error.PermissionStateTooLarge;
    }
    return out.toOwnedSlice() catch return error.OutOfMemory;
}

pub fn decodePermissionState(
    alloc: Allocator,
    bytes: []const u8,
) !session_permission_state.State {
    if (bytes.len == 0 or bytes.len > max_permission_state_bytes) {
        return error.PermissionStateTooLarge;
    }
    var parsed = std.json.parseFromSlice(std.json.Value, alloc, bytes, .{
        .max_value_len = max_permission_state_bytes,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPermissionState,
    };
    defer parsed.deinit();
    return parsePermissionState(alloc, parsed.value) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidPermissionState,
    };
}

fn validateSessionMetadata(metadata: SessionMetadata) !void {
    if (metadata.schema_version != session_metadata_schema_version) {
        return error.UnsupportedSessionSchema;
    }
    try validateSessionId(metadata.id);
    try validateWorkspaceRoot(metadata.origin_workspace_root);
    try validateWorkspaceRoot(metadata.workspace_root);
    if (metadata.created_at_ms < 0 or metadata.updated_at_ms < metadata.created_at_ms) {
        return error.InvalidSessionMetadata;
    }
    try validateConversationLanguageBytes(metadata.conversation_language);
    if (metadata.provider == .configured and metadata.provider.configured.binding == null) return error.InvalidSessionMetadata;
    try validateModel(metadata.model);
    if (types.ReasoningEffort.parse(metadata.effort) == null) {
        return error.InvalidSessionMetadata;
    }
    if (metadata.title) |title| {
        if (title.len == 0 or
            title.len > max_session_title_bytes or
            !std.unicode.utf8ValidateSlice(title))
        {
            return error.InvalidSessionMetadata;
        }
    }
}

const DecodeLimits = struct {
    max_history_turns: usize = std.math.maxInt(usize),
    max_value_bytes: usize = std.math.maxInt(usize) / 2,
};

pub fn writeDurableBytes(writer: *std.Io.Writer, bytes: []const u8) !void {
    if (std.unicode.utf8ValidateSlice(bytes)) {
        return writeJsonString(writer, bytes);
    }

    try writer.writeAll("{\"encoding\":\"base64\",\"data\":\"");
    try std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encodeWriter(writer, bytes);
    try writer.writeAll("\"}");
}

pub fn parseDurableBytes(alloc: Allocator, value: std.json.Value) ![]u8 {
    switch (value) {
        .string => |text| return try alloc.dupe(u8, text),
        .object => |object| {
            if (object.count() != 2) return error.InvalidDurableBytes;
            var iterator = object.iterator();
            const encoding_entry = iterator.next() orelse return error.InvalidDurableBytes;
            const data_entry = iterator.next() orelse return error.InvalidDurableBytes;
            if (!std.mem.eql(u8, encoding_entry.key_ptr.*, "encoding") or
                !std.mem.eql(u8, data_entry.key_ptr.*, "data"))
            {
                return error.InvalidDurableBytes;
            }
            if (encoding_entry.value_ptr.* != .string or
                !std.mem.eql(u8, encoding_entry.value_ptr.string, "base64") or
                data_entry.value_ptr.* != .string)
            {
                return error.InvalidDurableBytes;
            }

            const encoded = data_entry.value_ptr.string;
            const decoder = @import("../shared/base64_decode.zig").standard;
            const decoded_len = decoder.calcSizeForSlice(encoded) catch
                return error.InvalidDurableBytes;
            const decoded = try alloc.alloc(u8, decoded_len);
            errdefer alloc.free(decoded);
            decoder.decode(decoded, encoded) catch
                return error.InvalidDurableBytes;
            if (std.unicode.utf8ValidateSlice(decoded)) return error.InvalidDurableBytes;

            return decoded;
        },
        else => return error.InvalidDurableBytes,
    }
}

test "durable binary decoding uses only decoded storage" {
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, "{\"encoding\":\"base64\",\"data\":\"/w==\"}", .{});
    defer parsed.deinit();
    var storage: [1]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&storage);
    const alloc = fixed.allocator();
    const decoded = try parseDurableBytes(alloc, parsed.value);
    defer alloc.free(decoded);
    try std.testing.expectEqualSlices(u8, "\xff", decoded);
}

pub fn encodeState(state: DurableSessionState, writer: *std.Io.Writer) !void {
    try validateState(state);
    try writeState(writer, state);
}

/// Reads a persisted state, old or new. Caller owns the state.
pub fn decodeState(alloc: Allocator, source: *std.Io.Reader, limits: DecodeLimits) !DurableSessionState {
    return decodeStateImpl(alloc, source, limits) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidDurableField => return error.InvalidDurableField,
        error.InvalidDurableBytes => return error.InvalidDurableBytes,
        else => return error.InvalidSessionFormat,
    };
}

/// Collects inline image bytes outside the JSON. Durable session files embed
/// those bytes; the libfx kernel checkpoint stores them raw in its blob
/// section and writes each image's blob index instead.
pub const ImageBlobs = struct {
    alloc: Allocator,
    items: *std.ArrayList([]const u8),
};

/// Hands out a libfx kernel checkpoint's raw image blobs in the order
/// `ImageBlobs` collected them. Each image must name the next unread blob, so a
/// checkpoint cannot decode one blob into many images.
pub const ImageBlobReader = struct {
    blobs: []const []const u8,
    next: usize = 0,

    fn take(self: *ImageBlobReader, index: usize) ![]const u8 {
        if (index != self.next or index >= self.blobs.len) return error.InvalidSessionFormat;
        self.next += 1;
        return self.blobs[index];
    }

    pub fn consumedAll(self: ImageBlobReader) bool {
        return self.next == self.blobs.len;
    }
};

/// An image's name in a libfx host's store: the lowercase hex SHA-256 of its
/// bytes, as `ImageAttachment.snapshot_sha256` holds it for an inline image.
const image_name_len = 2 * Sha256.digest_length;
pub const ImageName = [image_name_len]u8;

/// `text` as an image name, or null when it is not 64 lowercase hex digits.
pub fn imageName(text: []const u8) ?ImageName {
    if (text.len != image_name_len) return null;
    for (text) |char| switch (char) {
        '0'...'9', 'a'...'f' => {},
        else => return null,
    };
    return text[0..image_name_len].*;
}

pub fn imageNameOf(bytes: []const u8) ImageName {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(bytes, &digest, .{});
    return std.fmt.bytesToHex(digest, .lower);
}

/// The images a libfx host's store holds, by name.
pub const StoredImages = struct {
    names: std.array_hash_map.Auto(ImageName, void) = .empty,

    pub fn deinit(self: *StoredImages, alloc: Allocator) void {
        self.names.deinit(alloc);
        self.* = undefined;
    }

    pub fn add(self: *StoredImages, alloc: Allocator, name: ImageName) Allocator.Error!void {
        try self.names.put(alloc, name, {});
    }

    /// Whether `image` has bytes the store holds under its name.
    pub fn holds(self: *const StoredImages, image: types.ImageAttachment) bool {
        if (image.inline_data == null) return false;
        const name = imageName(image.snapshot_sha256 orelse return false) orelse return false;
        return self.names.contains(name);
    }
};

/// Whether writing `user` names an image instead of holding its bytes, which
/// only the naming format can: one `stored` holds, or one the session
/// dropped, which keeps only its name with or without a store.
fn namesImages(user: session.UserTurn, stored: ?*const StoredImages) bool {
    for (user.images) |image| {
        if (image.droppedFromSession()) return true;
        if (stored) |names| if (names.holds(image)) return true;
    }
    return false;
}

/// Whether `execution` is written as schema 11, 12, 13, 14 or 15, with
/// context notes (D93), a saved runtime context (D94), a toolbox record
/// (D103), a saved turn effort (D106) or saved rules (D93), which an fx from
/// before them rejects. A journal event, checkpoint, or snapshot that holds
/// one says so in its own version, so an older reader reports a newer format
/// instead of a corrupt one. Matches the choice in
/// `writeExecutionMemoryJsonFrom`.
pub fn executionUsesNotesSchema(execution: session.ExecutionMemory) bool {
    return execution.runtime_context != null or execution.context_notes.len > 0 or executionHasToolbox(execution) or executionHasEffort(execution) or execution.sent_rules != null;
}

pub fn turnUsesNotesSchema(turn: session.HistoryTurn) bool {
    return switch (turn) {
        .assistant => |entry| executionUsesNotesSchema(entry.execution),
        .interrupted => |entry| executionUsesNotesSchema(entry.execution),
        .compacted_summary => false,
    };
}

/// Whether `turn` is written with `steering_handoff`, which an fx from
/// before handoffs rejects. A journal event or checkpoint that holds one says
/// so in its own version, so an older reader reports a newer format instead
/// of a corrupt one. A v2 session log keeps it in an item older fx skips
/// instead (`session_adapter.zig` `steering_handoff_type`).
pub fn turnHasSteeringHandoff(turn: session.HistoryTurn) bool {
    return turn == .interrupted and turn.interrupted.steering_handoff;
}

/// Whether durable encoding emits `provenance` on any call in `calls`.
pub fn callsHavePersistedProvenance(calls: []const session.ToolCall) bool {
    for (calls) |call| if (call.persistedProvenance() != null) return true;
    return false;
}

/// Whether durable encoding emits `provenance` on any step from `from_step` onward.
pub fn executionHasPersistedProvenance(execution: session.ExecutionMemory, from_step: usize) bool {
    for (execution.tool_steps[from_step..]) |step| if (callsHavePersistedProvenance(step.tool_calls)) return true;
    return false;
}

/// Whether durable encoding emits `provenance` on any tool call in `turn`.
pub fn turnHasPersistedProvenance(turn: session.HistoryTurn) bool {
    return switch (turn) {
        .assistant => |entry| executionHasPersistedProvenance(entry.execution, 0),
        .interrupted => |entry| (if (entry.tool_call) |call| call.persistedProvenance() != null else false) or executionHasPersistedProvenance(entry.execution, 0),
        .compacted_summary => false,
    };
}

pub fn turnNamesImages(turn: session.HistoryTurn, stored: ?*const StoredImages) bool {
    return switch (turn) {
        .assistant => |entry| namesImages(entry.user, stored) or executionNamesImages(entry.execution, .{}, stored),
        .interrupted => |entry| namesImages(entry.user, stored) or executionNamesImages(entry.execution, .{}, stored),
        .compacted_summary => false,
    };
}

/// Whether writing the items of `execution` after `from` names a tool image:
/// one the host stored, when `stored` is given, or one the session dropped.
fn executionNamesImages(execution: session.ExecutionMemory, from: ExecutionCounts, stored: ?*const StoredImages) bool {
    for (execution.tool_steps[from.tool_steps..]) |step| for (step.tool_results) |result| {
        if (toolImagesNameImages(result.tool_images, stored)) return true;
    };
    return false;
}

/// Whether writing `images` names one: one the host stored, when `stored` is
/// given, or one the session dropped.
pub fn toolImagesNameImages(images: []const types.ToolImage, stored: ?*const StoredImages) bool {
    for (images) |image| {
        if (image.droppedFromSession() or (stored != null and image.name != null)) return true;
    }
    return false;
}

/// Whether writing `checkpoint` names an image; with `delta`, only the
/// execution items after it, which is all a delta progress writes.
pub fn checkpointNamesImages(checkpoint: RecoveryCheckpoint, delta: ?ExecutionCounts, stored: ?*const StoredImages) bool {
    if (delta == null and namesImages(checkpoint.user, stored)) return true;
    return executionNamesImages(checkpoint.execution, delta orelse .{}, stored);
}

/// The images a libfx session with an image store keeps: its newest, at most
/// `max_images` of them holding at most `max_bytes`. An open stages these from
/// the host's store, with the open turn's, which the window leaves out. Older
/// images leave the session and keep only their names, so a session never
/// grows past what it can reopen.
pub const ImageWindow = struct {
    max_images: usize = 4096,
    max_bytes: usize = 512 * 1024 * 1024,

    /// How many of the oldest images leave the window. `sizes` holds each
    /// image's bytes, oldest first, or null for one that already left, which
    /// keeps it and every older one out. Once an image does not fit, it and
    /// every older one leave.
    pub fn oldestOutside(self: ImageWindow, sizes: []const ?usize) usize {
        var kept: usize = 0;
        var bytes: usize = 0;
        var start = sizes.len;
        while (start > 0) : (start -= 1) {
            const size = sizes[start - 1] orelse break;
            if (kept == self.max_images or size > self.max_bytes - bytes) break;
            kept += 1;
            bytes += size;
        }
        return start;
    }
};

/// Writes images the host stored as `inline_ref` names. Every other image
/// keeps its bytes: in `blobs`, a libfx kernel checkpoint's blob section,
/// when given, else inline.
const ImageNames = struct {
    stored: *const StoredImages,
    blobs: ?ImageBlobs = null,
};

/// The most staged image bytes one open keeps in memory: the largest image
/// window plus one prompt's images.
pub const max_staged_image_bytes: usize = (ImageWindow{}).max_bytes + image_attachments.max_libfx_prompt_images_bytes;

/// Images a libfx host staged from its store for an open, by name. Owns the
/// bytes.
pub const StagedImages = struct {
    images: std.array_hash_map.Auto(ImageName, []u8) = .empty,
    bytes: usize = 0,

    pub fn deinit(self: *StagedImages, alloc: Allocator) void {
        for (self.images.values()) |bytes| alloc.free(bytes);
        self.images.deinit(alloc);
        self.* = undefined;
    }

    /// Stages `bytes`, `alloc`-owned, as `name`. A staged image must be
    /// exactly the bytes its name is the hash of. On success it owns `bytes`,
    /// freeing them when it already holds the name; on error the caller
    /// still owns them.
    pub fn add(self: *StagedImages, alloc: Allocator, name: ImageName, bytes: []u8) error{ OutOfMemory, ImageNameMismatch }!void {
        if (!std.mem.eql(u8, &imageNameOf(bytes), &name)) return error.ImageNameMismatch;
        if (self.images.contains(name)) {
            alloc.free(bytes);
            return;
        }
        try self.images.put(alloc, name, bytes);
        self.bytes += bytes.len;
    }

    pub fn clear(self: *StagedImages, alloc: Allocator) void {
        for (self.images.values()) |bytes| alloc.free(bytes);
        self.images.clearRetainingCapacity();
        self.bytes = 0;
    }
};

/// Resolves `inline_ref` names to staged bytes while a libfx journal or
/// checkpoint is read. A name it cannot resolve is recorded in `missing` with
/// the size its record gives, and parses as an image without bytes, so one
/// read names every image an open needs; a caller that needs any of them
/// discards what it read.
pub const ImageResolver = struct {
    alloc: Allocator,
    staged: *const StagedImages,
    missing: std.array_hash_map.Auto(ImageName, usize) = .empty,
    /// The names it resolved, which the store therefore holds.
    resolved: std.array_hash_map.Auto(ImageName, void) = .empty,
    resolved_bytes: usize = 0,
    max_resolved_bytes: usize = max_staged_image_bytes,

    pub fn deinit(self: *ImageResolver) void {
        self.missing.deinit(self.alloc);
        self.resolved.deinit(self.alloc);
        self.* = undefined;
    }

    /// A copy of the bytes named `name`, owned by `alloc`, or null when none
    /// were staged. `size` is the image's size as its record gives it.
    fn resolve(self: *ImageResolver, alloc: Allocator, name: ImageName, size: usize) error{ OutOfMemory, InvalidSessionFormat }!?[]u8 {
        const bytes = self.staged.images.get(name) orelse {
            try self.missing.put(self.alloc, name, size);
            return null;
        };
        if (bytes.len > self.max_resolved_bytes - self.resolved_bytes) return error.InvalidSessionFormat;
        const copy = try alloc.dupe(u8, bytes);
        errdefer alloc.free(copy);
        try self.resolved.put(self.alloc, name, {});
        self.resolved_bytes += bytes.len;
        return copy;
    }
};

/// Where a parse finds image bytes kept outside the image object.
pub const ImageSources = struct {
    blobs: ?*ImageBlobReader = null,
    names: ?*ImageResolver = null,
};

const ImageWriteMode = union(enum) {
    embed,
    blobs: ImageBlobs,
    names: ImageNames,
};

pub fn writeHistoryTurn(writer: *std.Io.Writer, turn: session.HistoryTurn) !void {
    return writeHistoryTurnTo(writer, turn, .embed) catch |err| switch (err) {
        error.OutOfMemory => unreachable,
        else => |e| return e,
    };
}

/// Like `writeHistoryTurn`, but appends inline image bytes to `image_blobs`
/// and writes their indexes. The appended slices borrow from `turn`.
pub fn writeHistoryTurnWithImageBlobs(
    writer: *std.Io.Writer,
    turn: session.HistoryTurn,
    image_blobs: ImageBlobs,
) !void {
    return writeHistoryTurnTo(writer, turn, .{ .blobs = image_blobs });
}

/// Like `writeHistoryTurn`, but names the images `names.stored` holds
/// instead of writing their bytes.
pub fn writeHistoryTurnNamingImages(writer: *std.Io.Writer, turn: session.HistoryTurn, names: ImageNames) !void {
    return writeHistoryTurnTo(writer, turn, .{ .names = names });
}

noinline fn writeHistoryTurnTo(writer: *std.Io.Writer, turn: session.HistoryTurn, image_mode: ImageWriteMode) !void {
    switch (turn) {
        .compacted_summary => |entry| {
            try writer.writeAll("{\"kind\":\"compacted_summary\",\"summary\":");
            try writeDurableBytes(writer, entry.summary);
            try writer.print(",\"removed_turn_count\":{d},\"compaction_count\":{d}", .{
                entry.removed_turn_count,
                entry.compaction_count,
            });
            try writer.writeByte('}');
        },
        .assistant => |entry| {
            try writer.writeAll("{\"kind\":\"assistant\",\"user\":");
            try writeUserTurn(writer, entry.user, image_mode);
            try writer.writeAll(",\"assistant\":");
            try writeDurableBytes(writer, entry.assistant);
            try writer.writeAll(",\"provider_replay\":");
            try text_utils.writeJsonCompact(entry.provider_replay, writer);
            try writer.writeAll(",\"execution\":");
            try writeExecutionMemoryJsonFrom(writer, entry.execution, .durable, .{}, image_mode == .names);
            try writer.writeByte('}');
        },
        .interrupted => |entry| {
            try writer.writeAll("{\"kind\":\"interrupted\",\"user\":");
            try writeUserTurn(writer, entry.user, image_mode);
            try writer.writeAll(",\"assistant\":");
            try writeOptionalDurableBytes(writer, entry.assistant);
            try writer.writeAll(",\"tool_call\":");
            if (entry.tool_call) |tool_call| {
                try writeExecutionToolCall(writer, tool_call, .durable);
            } else {
                try writer.writeAll("null");
            }
            try writer.writeAll(",\"completed_tool_names\":[");
            for (entry.completed_tool_names, 0..) |name, i| {
                if (i > 0) try writer.writeByte(',');
                try writeDurableBytes(writer, name);
            }
            try writer.writeByte(']');
            try writer.writeAll(",\"terminal_reason\":");
            try writeJsonString(writer, @tagName(entry.terminal_reason));
            if (entry.steering_handoff) try writer.writeAll(",\"steering_handoff\":true");
            if (entry.cancellation_origin == .compaction) {
                try writer.writeAll(",\"cancellation_origin\":\"compaction\"");
            }
            if (hasDurableExecutionMemory(entry.execution)) {
                try writer.writeAll(",\"execution\":");
                try writeExecutionMemoryJsonFrom(writer, entry.execution, .durable, .{}, image_mode == .names);
            }
            if (entry.cancelled_command) |presentation| {
                try writer.writeAll(",\"cancelled_command\":");
                try writeCancelledCommandPresentation(writer, presentation);
            }
            try writer.writeByte('}');
        },
    }
}

pub fn formatLegacyBackgroundAssistant(
    alloc: Allocator,
    assistant: ?[]const u8,
    log_path: []const u8,
    url: ?[]const u8,
) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(alloc);
    errdefer out.deinit();
    if (assistant) |text| {
        if (text.len != 0) {
            try out.writer.writeAll(text);
            if (!std.mem.endsWith(u8, text, "\n")) try out.writer.writeByte('\n');
        }
    }
    try out.writer.writeAll(
        "[Historical command record: fx no longer owns or controls this process",
    );
    if (log_path.len != 0) try out.writer.print("; former log={s}", .{log_path});
    if (url) |value| try out.writer.print("; recorded url={s}", .{value});
    try out.writer.writeAll("]");
    return out.toOwnedSlice();
}

pub fn parseHistoryTurn(alloc: Allocator, value: std.json.Value) !session.HistoryTurn {
    return parseHistoryTurnWithImageBlobs(alloc, value, null);
}

/// Like `parseHistoryTurn`, but resolves `inline_blob` image references
/// against `image_blobs`, the raw blob section of a libfx kernel checkpoint.
fn parseHistoryTurnWithImageBlobs(
    alloc: Allocator,
    value: std.json.Value,
    image_blobs: ?*ImageBlobReader,
) !session.HistoryTurn {
    return parseHistoryTurnWithImages(alloc, value, .{ .blobs = image_blobs });
}

inline fn failHistoryTurn(err: anytype) @TypeOf(err)!session.HistoryTurn {
    return @errorCast(failHistoryTurnDynamic(err));
}

noinline fn failHistoryTurnDynamic(err: anyerror) anyerror!session.HistoryTurn {
    return err;
}

/// Like `parseHistoryTurn`, but reads the image bytes a libfx journal or
/// checkpoint keeps outside each image from `sources`.
pub fn parseHistoryTurnWithImages(
    alloc: Allocator,
    value: std.json.Value,
    sources: ImageSources,
) !session.HistoryTurn {
    const kind = try requireString(try requireObject(value), "kind");
    if (std.mem.eql(u8, kind, "compacted_summary")) {
        const raw_object = try requireObject(value);
        const has_root_user_messages = raw_object.get("root_user_messages") != null;
        const has_completeness = raw_object.get("root_user_messages_complete") != null;
        const has_permission_feedback = raw_object.get("permission_feedback") != null;
        const has_feedback_completeness = raw_object.get("permission_feedback_complete") != null;
        if (has_permission_feedback != has_feedback_completeness) {
            return failHistoryTurn(error.InvalidSessionFormat);
        }
        const object = if (has_feedback_completeness)
            try exactObject(value, &.{ "kind", "summary", "removed_turn_count", "compaction_count", "root_user_messages", "root_user_messages_complete", "permission_feedback", "permission_feedback_complete" })
        else if (has_completeness)
            try exactObject(value, &.{ "kind", "summary", "removed_turn_count", "compaction_count", "root_user_messages", "root_user_messages_complete" })
        else if (has_root_user_messages)
            try exactObject(value, &.{ "kind", "summary", "removed_turn_count", "compaction_count", "root_user_messages" })
        else
            try exactObject(value, &.{ "kind", "summary", "removed_turn_count", "compaction_count" });
        const summary = try parseRequiredDurableBytes(alloc, object, "summary");
        errdefer mem_utils.free(alloc, summary);
        if (has_root_user_messages) {
            const root_user_messages = try parseDurableBytesArray(
                alloc,
                object.get("root_user_messages") orelse return failHistoryTurn(error.InvalidSessionFormat),
            );
            types.freeCompletedToolNames(alloc, root_user_messages);
        }
        const permission_feedback: [][]u8 = if (has_permission_feedback)
            try parseDurableBytesArray(
                alloc,
                object.get("permission_feedback") orelse return failHistoryTurn(error.InvalidSessionFormat),
            )
        else
            &.{};
        errdefer types.freePermissionFeedback(alloc, permission_feedback);
        const removed_turn_count = try requireUsize(object, "removed_turn_count");
        const compaction_count = try requireUsize(object, "compaction_count");
        if (has_completeness) _ = try requireBool(object, "root_user_messages_complete");
        if (has_feedback_completeness) _ = try requireBool(object, "permission_feedback_complete");
        return .{ .compacted_summary = .{
            .summary = summary,
            .removed_turn_count = removed_turn_count,
            .compaction_count = compaction_count,
            .permission_feedback = permission_feedback,
        } };
    }
    if (std.mem.eql(u8, kind, "assistant")) {
        const shape = try exactVariantObject(value, &.{ "kind", "user", "assistant", "execution" }, &.{ "kind", "user", "assistant", "execution", "provider_replay" });
        const object = shape.object;
        const user = try parseUserTurn(alloc, object.get("user") orelse return failHistoryTurn(error.InvalidSessionFormat), sources);
        errdefer session.freeUserTurn(alloc, user);
        const assistant = try parseRequiredDurableBytes(alloc, object, "assistant");
        errdefer mem_utils.free(alloc, assistant);
        const execution = try parseExecutionMemoryWith(alloc, object.get("execution") orelse return failHistoryTurn(error.InvalidSessionFormat), sources);
        errdefer session.freeExecutionMemory(alloc, execution);
        const replay = try parseProviderReplay(alloc, object.get("provider_replay") orelse .null);
        return .{ .assistant = .{
            .user = user,
            .assistant = assistant,
            .execution = execution,
            .provider_replay = replay,
        } };
    }
    if (std.mem.eql(u8, kind, "background_command")) {
        const shape = try exactVariantObject(
            value,
            &.{ "kind", "user", "log_path", "expect_url", "url", "background_record_id" },
            &.{ "kind", "user", "log_path", "expect_url", "url", "background_record_id", "assistant", "execution" },
        );
        const object = shape.object;
        const user = try parseUserTurn(alloc, object.get("user") orelse return failHistoryTurn(error.InvalidSessionFormat), sources);
        errdefer session.freeUserTurn(alloc, user);
        const legacy_assistant = if (shape.extended)
            try parseOptionalDurableBytes(alloc, object.get("assistant") orelse return failHistoryTurn(error.InvalidSessionFormat))
        else
            null;
        defer if (legacy_assistant) |owned| mem_utils.free(alloc, owned);
        const execution = if (shape.extended)
            try parseExecutionMemoryWith(alloc, object.get("execution") orelse return failHistoryTurn(error.InvalidSessionFormat), sources)
        else
            session.ExecutionMemory{};
        errdefer session.freeExecutionMemory(alloc, execution);
        const log_path = try parseRequiredDurableBytes(alloc, object, "log_path");
        defer mem_utils.free(alloc, log_path);
        const url = try parseOptionalDurableBytes(alloc, object.get("url") orelse return failHistoryTurn(error.InvalidSessionFormat));
        defer if (url) |owned| mem_utils.free(alloc, owned);
        _ = try requireBool(object, "expect_url");
        _ = try parseOptionalIdentifier(object.get("background_record_id") orelse return failHistoryTurn(error.InvalidSessionFormat));
        const assistant = try formatLegacyBackgroundAssistant(
            alloc,
            legacy_assistant,
            log_path,
            url,
        );
        return .{ .assistant = .{
            .user = user,
            .assistant = assistant,
            .execution = execution,
        } };
    }
    if (std.mem.eql(u8, kind, "interrupted")) {
        const source = try requireObject(value);
        const has_execution = source.get("execution") != null;
        const has_presentation = source.get("cancelled_command") != null;
        const has_terminal_reason = source.get("terminal_reason") != null;
        const has_cancellation_origin = source.get("cancellation_origin") != null;
        const object = try exactInterruptedHistoryObject(
            value,
            has_execution,
            has_presentation,
            has_terminal_reason,
            has_cancellation_origin,
            source.get("steering_handoff") != null,
        );
        const user = try parseUserTurn(alloc, object.get("user") orelse return failHistoryTurn(error.InvalidSessionFormat), sources);
        errdefer session.freeUserTurn(alloc, user);
        const assistant = try parseOptionalDurableBytes(alloc, object.get("assistant") orelse return failHistoryTurn(error.InvalidSessionFormat));
        errdefer if (assistant) |owned| mem_utils.free(alloc, owned);
        const tool_call = try parseOptionalToolCall(alloc, object.get("tool_call") orelse return failHistoryTurn(error.InvalidSessionFormat));
        errdefer if (tool_call) |call| session.freeToolCall(alloc, call);
        const completed_tool_names = try parseDurableBytesArray(
            alloc,
            object.get("completed_tool_names") orelse return failHistoryTurn(error.InvalidSessionFormat),
        );
        errdefer session.freeCompletedToolNames(alloc, completed_tool_names);
        const terminal_reason = if (has_terminal_reason)
            try parseInterruptedTerminalReason(object, "terminal_reason")
        else
            types.InterruptedTerminalReason.cancelled;
        const steering_handoff = object.get("steering_handoff") != null and try requireBool(object, "steering_handoff");
        if (steering_handoff and (terminal_reason != .cancelled or tool_call != null)) return failHistoryTurn(error.InvalidSessionFormat);
        const cancellation_origin: types.CancellationOrigin = if (has_cancellation_origin)
            std.meta.stringToEnum(types.CancellationOrigin, try requireString(object, "cancellation_origin")) orelse
                return failHistoryTurn(error.InvalidSessionFormat)
        else
            .turn;
        const execution = if (has_execution)
            try parseExecutionMemoryWith(alloc, object.get("execution") orelse return failHistoryTurn(error.InvalidSessionFormat), sources)
        else
            session.ExecutionMemory{};
        errdefer session.freeExecutionMemory(alloc, execution);
        const cancelled_command = if (has_presentation)
            try parseCancelledCommandPresentation(
                alloc,
                object.get("cancelled_command") orelse return failHistoryTurn(error.InvalidSessionFormat),
            )
        else
            null;
        errdefer if (cancelled_command) |presentation| {
            types.freeCancelledCommandPresentation(alloc, presentation);
        };
        if (cancelled_command != null and
            (terminal_reason != .cancelled or
                tool_call == null or
                !try isCapturedCommandToolCall(alloc, tool_call.?)))
        {
            return failHistoryTurn(error.InvalidSessionFormat);
        }
        return .{ .interrupted = .{
            .user = user,
            .assistant = assistant,
            .tool_call = tool_call,
            .completed_tool_names = completed_tool_names,
            .execution = execution,
            .cancelled_command = cancelled_command,
            .terminal_reason = terminal_reason,
            .cancellation_origin = cancellation_origin,
            .steering_handoff = steering_handoff,
        } };
    }
    return failHistoryTurn(error.InvalidSessionFormat);
}

fn isCapturedCommandToolCall(alloc: Allocator, call: types.ToolCall) !bool {
    return captured_command.isToolCall(alloc, call.name, call.arguments_json);
}

pub fn validateState(state: DurableSessionState) !void {
    return validateStateWithPermissionMigration(state, false);
}

fn validateStateWithPermissionMigration(
    state: DurableSessionState,
    allow_legacy_permission_state: bool,
) !void {
    try validateSessionId(state.id);
    try validateWorkspaceRoot(state.origin_workspace_root);
    try validateWorkspaceRoot(state.workspace_root);
    if (state.created_at_ms < 0 or state.updated_at_ms < 0) return error.InvalidDurableField;
    try validateConversationLanguage(state.conversation_language);
    try validateModel(state.preferences.model);
    if (state.context_history_start > state.history.len) return error.InvalidDurableField;
    if (state.last_subagent_work_id) |id| {
        session.validateWorkId(id) catch return error.InvalidDurableField;
    }
    for (state.history) |turn| {
        if (session.historyTurnWorkId(turn)) |id| {
            session.validateWorkId(id) catch return error.InvalidDurableField;
        }
        if (types.historyTurnSummary(turn)) |summary| {
            if (summary.started_at_ms < 0 or
                summary.completed_at_ms < summary.started_at_ms)
            {
                return error.InvalidDurableField;
            }
        }
    }
    if (allow_legacy_permission_state and state.permission_state.version == 1) {
        session_permission_state.validateSchema(state.permission_state, 1) catch
            return error.InvalidDurableField;
    } else {
        session_permission_state.validate(state.permission_state) catch
            return error.InvalidDurableField;
    }
    if (state.recovery_checkpoint) |checkpoint| {
        if (checkpoint.version != 2 or
            checkpoint.turn_id == 0 or
            checkpoint.max_provider_attempts == 0 or
            checkpoint.consumed_provider_attempts > checkpoint.max_provider_attempts or
            (checkpoint.outstanding_reservation and
                checkpoint.consumed_provider_attempts >= checkpoint.max_provider_attempts))
        {
            return error.InvalidDurableField;
        }
        try validateModel(checkpoint.authority.model);
        if (checkpoint.authority.credential_identity != null and
            checkpoint.authority.credential_source == null)
        {
            return error.InvalidDurableField;
        }
        if (checkpoint.authority.credential_source) |source| {
            if (!model_provider.authorizesCredential(checkpoint.authority.provider, source)) {
                return error.InvalidDurableField;
            }
        }
    }
}

pub fn validateModelPreference(value: []const u8) !void {
    try validateModel(value);
}

pub fn parseConversationLanguage(raw: []const u8) !session.ConversationLanguage {
    try validateConversationLanguageBytes(raw);
    return session.ConversationLanguage.fromSlice(raw) catch error.InvalidDurableField;
}

fn writeState(writer: *std.Io.Writer, state: DurableSessionState) !void {
    try writer.writeAll("{\"id\":");
    try writeJsonString(writer, state.id);
    try writer.writeAll(",\"origin_workspace_root\":");
    try writeJsonString(writer, state.origin_workspace_root);
    try writer.writeAll(",\"workspace_root\":");
    try writeJsonString(writer, state.workspace_root);
    try writer.print(",\"created_at_ms\":{d},\"updated_at_ms\":{d}", .{
        state.created_at_ms,
        state.updated_at_ms,
    });
    try writer.writeAll(",\"conversation_language\":");
    try writeJsonString(writer, state.conversation_language.view());
    try writer.writeAll(",\"preferences\":{\"model\":");
    try writeJsonString(writer, state.preferences.model);
    try writer.writeAll(",\"effort\":");
    try writeJsonString(writer, state.preferences.effort.label());
    try writer.print(",\"fast_mode\":{s}", .{
        if (state.preferences.fast_mode) "true" else "false",
    });
    if (state.preferences.ultrafast_mode) {
        try writer.writeAll(",\"ultrafast_mode\":true");
    }
    try writer.writeAll(",\"provider\":");
    try text_utils.writeJsonCompact(state.preferences.provider, writer);
    try writer.writeAll("},\"history\":[");
    for (state.history, 0..) |turn, i| {
        if (i > 0) try writer.writeByte(',');
        try writeHistoryTurn(writer, turn);
    }
    try writer.print("],\"total_input_tokens\":{d},\"total_output_tokens\":{d},\"context_history_start\":{d}", .{
        state.total_input_tokens,
        state.total_output_tokens,
        state.context_history_start,
    });
    try writer.writeAll(",\"permission_state\":");
    try writePermissionState(writer, state.permission_state);
    if (state.last_subagent_work_id) |id| {
        try writer.writeAll(",\"last_subagent_work_id\":");
        try writeJsonString(writer, id);
    }
    if (state.subagent_child) {
        try writer.writeAll(",\"subagent_child\":true");
    }
    if (state.recovery_checkpoint) |checkpoint| {
        try writer.writeAll(",\"recovery_checkpoint\":");
        try writeRecoveryCheckpoint(writer, checkpoint);
    }
    try writer.writeByte('}');
}

fn writePermissionState(
    writer: *std.Io.Writer,
    state: session_permission_state.State,
) !void {
    try writer.print("{{\"schema_version\":{d},\"next_generation\":{d},\"rules\":[", .{
        state.version,
        state.next_generation,
    });
    for (state.rules.items, 0..) |rule, index| {
        if (index > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":{d},\"kind\":", .{rule.id.value});
        try writeJsonString(writer, @tagName(rule.key.kind));
        try writer.writeAll(",\"canonical\":");
        try writeDurableBytes(writer, rule.key.canonical);
        try writer.writeAll(",\"display_identity\":");
        try writeDurableBytes(writer, rule.display_identity);
        try writer.writeAll(",\"decision\":");
        try writeJsonString(writer, @tagName(rule.decision));
        try writer.print(",\"generation\":{d}}}", .{rule.generation});
    }
    try writer.writeAll("]}");
}

fn parsePermissionState(
    alloc: Allocator,
    value: std.json.Value,
) !session_permission_state.State {
    const object = try exactObject(value, &.{
        "schema_version",
        "next_generation",
        "rules",
    });
    const version = std.math.cast(
        u8,
        try requireU64(object, "schema_version"),
    ) orelse return error.InvalidDurableField;
    const rules_value = object.get("rules") orelse
        return error.InvalidSessionFormat;
    if (rules_value != .array) return error.InvalidSessionFormat;

    var state: session_permission_state.State = .{
        .version = version,
        .next_generation = try requireU64(object, "next_generation"),
    };
    errdefer state.deinit(alloc);
    try state.rules.ensureTotalCapacity(
        alloc,
        @min(rules_value.array.items.len, session_permission_state.max_rules),
    );
    for (rules_value.array.items) |rule_value| {
        if (state.rules.items.len == session_permission_state.max_rules) {
            return error.InvalidDurableField;
        }
        const rule_object = try exactObject(rule_value, &.{
            "id",
            "kind",
            "canonical",
            "display_identity",
            "decision",
            "generation",
        });
        const kind = std.meta.stringToEnum(
            session_permission_state.RuleKey.Kind,
            try requireString(rule_object, "kind"),
        ) orelse return error.InvalidDurableField;
        const canonical = try parseRequiredDurableBytes(
            alloc,
            rule_object,
            "canonical",
        );
        errdefer alloc.free(canonical);
        const key = session_permission_state.RuleKey.init(
            kind,
            canonical,
        ) catch return error.InvalidDurableField;
        const display_identity = try parseRequiredDurableBytes(
            alloc,
            rule_object,
            "display_identity",
        );
        errdefer alloc.free(display_identity);
        const decision = std.meta.stringToEnum(
            session_permission_state.Decision,
            try requireString(rule_object, "decision"),
        ) orelse return error.InvalidDurableField;
        try state.rules.append(alloc, .{
            .id = .{ .value = try requireU64(rule_object, "id") },
            .key = key,
            .display_identity = display_identity,
            .decision = decision,
            .generation = try requireU64(rule_object, "generation"),
        });
    }
    session_permission_state.validateSchema(state, version) catch
        return error.InvalidDurableField;
    return state;
}

pub fn writeRecoveryCheckpoint(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint) !void {
    return writeRecoveryCheckpointFrom(writer, checkpoint, null, .embed) catch |err| switch (err) {
        error.OutOfMemory => unreachable,
        else => |e| return e,
    };
}

/// Like `writeRecoveryCheckpoint`, but names the images `names.stored` holds
/// instead of writing their bytes.
pub fn writeRecoveryCheckpointNamingImages(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint, names: ImageNames) !void {
    return writeRecoveryCheckpointFrom(writer, checkpoint, null, .{ .names = names });
}

/// How many items of each list in an open turn's execution an earlier
/// progress already holds.
pub const ExecutionCounts = struct {
    tool_steps: usize = 0,
    files: usize = 0,
    steering: usize = 0,
};

/// `writeRecoveryCheckpoint` without the user's turn, and with only the
/// execution items after `from`: what a progress adds to the one before it,
/// which holds the rest.
pub fn writeRecoveryCheckpointDelta(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint, from: ExecutionCounts) !void {
    return writeRecoveryCheckpointFrom(writer, checkpoint, from, .embed) catch |err| switch (err) {
        error.OutOfMemory => unreachable,
        else => |e| return e,
    };
}

/// Like `writeRecoveryCheckpointDelta`, but names the tool images the host
/// stored instead of writing their bytes.
pub fn writeRecoveryCheckpointDeltaNamingImages(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint, from: ExecutionCounts, names: ImageNames) !void {
    return writeRecoveryCheckpointFrom(writer, checkpoint, from, .{ .names = names });
}

noinline fn writeRecoveryCheckpointFrom(writer: *std.Io.Writer, checkpoint: RecoveryCheckpoint, delta: ?ExecutionCounts, image_mode: ImageWriteMode) !void {
    if (checkpoint.disposition == .history_only) return error.InvalidDurableField;
    if (delta) |from| {
        const execution = checkpoint.execution;
        if (from.tool_steps > execution.tool_steps.len or from.files > execution.files.len or from.steering > execution.steering.len) {
            return error.InvalidDurableField;
        }
    }
    try writer.print("{{\"version\":{d},\"turn_id\":{d}", .{
        checkpoint.version,
        checkpoint.turn_id,
    });
    if (delta == null) {
        try writer.writeAll(",\"user\":");
        try writeUserTurn(writer, checkpoint.user, image_mode);
    }
    try writer.writeAll(",\"assistant_source\":");
    try writeDurableBytes(writer, checkpoint.assistant_source);
    try writer.writeAll(",\"execution\":");
    try writeExecutionMemoryJsonFrom(writer, checkpoint.execution, .durable, delta orelse .{}, image_mode == .names);
    try writer.writeAll(",\"cause\":");
    try writeJsonString(writer, @tagName(checkpoint.cause));
    try writer.writeAll(",\"action\":");
    try writeJsonString(writer, @tagName(checkpoint.action));
    try writer.writeAll(",\"tool_state\":");
    try writeJsonString(writer, @tagName(checkpoint.tool_state));
    try writer.writeAll(",\"authority\":{\"provider\":");
    try text_utils.writeJsonCompact(checkpoint.authority.provider, writer);
    try writer.writeAll(",\"model\":");
    try writeDurableBytes(writer, checkpoint.authority.model);
    try writer.writeAll(",\"credential_source\":");
    if (checkpoint.authority.credential_source) |source| {
        try writeJsonString(writer, @tagName(source));
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"credential_identity\":");
    if (checkpoint.authority.credential_identity) |identity| {
        const hex = std.fmt.bytesToHex(identity.bytes, .lower);
        try writeJsonString(writer, &hex);
    } else {
        try writer.writeAll("null");
    }
    try writer.writeByte('}');
    try writer.print(",\"requested_fast_mode\":{s},\"fast_mode\":{s}", .{
        if (checkpoint.requested_fast_mode) "true" else "false",
        if (checkpoint.fast_mode) "true" else "false",
    });
    // Old readers exact-match the v2 checkpoint keys. Keep the optional pair
    // absent at its all-false default, but preserve both values once either
    // reports an Ultra selection.
    if (checkpoint.requested_ultrafast_mode or checkpoint.ultrafast_mode) {
        try writer.print(",\"requested_ultrafast_mode\":{s},\"ultrafast_mode\":{s}", .{
            if (checkpoint.requested_ultrafast_mode) "true" else "false",
            if (checkpoint.ultrafast_mode) "true" else "false",
        });
    }
    try writer.print(",\"max_provider_attempts\":{d},\"consumed_provider_attempts\":{d},\"outstanding_reservation\":{s}}}", .{
        checkpoint.max_provider_attempts,
        checkpoint.consumed_provider_attempts,
        if (checkpoint.outstanding_reservation) "true" else "false",
    });
}

const DecodedStateTail = struct {
    total_input_tokens: u64,
    total_output_tokens: u64,
    context_history_start: usize,
    permission_state: session_permission_state.State,
    last_subagent_work_id: ?[]u8,
    subagent_child: bool,
    recovery_checkpoint: ?RecoveryCheckpoint,

    fn deinit(self: *DecodedStateTail, alloc: Allocator) void {
        if (self.recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
        if (self.last_subagent_work_id) |work_id| mem_utils.free(alloc, work_id);
        self.permission_state.deinit(alloc);
        self.* = undefined;
    }
};

fn decodeHistory(
    alloc: Allocator,
    json_reader: *std.json.Reader,
    limits: DecodeLimits,
) ![]session.HistoryTurn {
    try expectKey(json_reader, alloc, "history");
    try expectToken(try json_reader.next(), .array_begin);
    var history: std.ArrayList(session.HistoryTurn) = .empty;
    errdefer {
        for (history.items) |turn| session.freeHistoryTurn(alloc, turn);
        mem_utils.deinitList(alloc, &history);
    }
    while (try json_reader.peekNextTokenType() != .array_end) {
        if (history.items.len == limits.max_history_turns) {
            return error.InvalidSessionFormat;
        }
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
            .max_value_len = limits.max_value_bytes,
            .allocate = .alloc_always,
            .parse_numbers = false,
        });
        const turn = try parseHistoryTurn(alloc, value);
        errdefer session.freeHistoryTurn(alloc, turn);
        try history.append(alloc, turn);
    }
    try expectToken(try json_reader.next(), .array_end);
    return history.toOwnedSlice(alloc);
}

fn decodeStateTail(
    alloc: Allocator,
    json_reader: *std.json.Reader,
    limits: DecodeLimits,
) !DecodedStateTail {
    try expectKey(json_reader, alloc, "total_input_tokens");
    const total_input_tokens = try readU64(json_reader, alloc);
    try expectKey(json_reader, alloc, "total_output_tokens");
    const total_output_tokens = try readU64(json_reader, alloc);
    var context_history_start: usize = 0;
    var context_seen = false;
    var permission_state: session_permission_state.State = .{};
    errdefer permission_state.deinit(alloc);
    var permission_state_seen = false;
    var usage_seen = false;
    var last_subagent_work_id: ?[]u8 = null;
    errdefer if (last_subagent_work_id) |work_id| mem_utils.free(alloc, work_id);
    var subagent_child = false;
    var subagent_child_seen = false;
    var recovery_checkpoint: ?RecoveryCheckpoint = null;
    errdefer if (recovery_checkpoint) |*checkpoint| checkpoint.deinit(alloc);
    while (try json_reader.peekNextTokenType() != .object_end) {
        const key = try readStringOwned(json_reader, alloc, 64);
        defer mem_utils.free(alloc, key);
        if (std.mem.eql(u8, key, "context_history_start")) {
            if (context_seen or permission_state_seen or usage_seen or last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) {
                return error.InvalidSessionFormat;
            }
            const raw = try readU64(json_reader, alloc);
            context_history_start = std.math.cast(usize, raw) orelse
                return error.InvalidSessionFormat;
            context_seen = true;
        } else if (std.mem.eql(u8, key, "permission_state")) {
            if (permission_state_seen or usage_seen or last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) {
                return error.InvalidSessionFormat;
            }
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
                .max_value_len = limits.max_value_bytes,
                .allocate = .alloc_always,
                .parse_numbers = false,
            });
            permission_state = try parsePermissionState(alloc, value);
            permission_state_seen = true;
        } else if (std.mem.eql(u8, key, "usage")) {
            // Sessions saved before /usage read provider reports kept their
            // own usage here. It is skipped, in the place it always had.
            if (usage_seen or last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            try json_reader.skipValue();
            usage_seen = true;
        } else if (std.mem.eql(u8, key, "last_subagent_work_id")) {
            if (last_subagent_work_id != null or subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            last_subagent_work_id = try readStringOwned(json_reader, alloc, 128);
        } else if (std.mem.eql(u8, key, "subagent_child")) {
            if (subagent_child_seen or recovery_checkpoint != null) return error.InvalidSessionFormat;
            subagent_child = try readBool(json_reader);
            if (!subagent_child) return error.InvalidDurableField;
            subagent_child_seen = true;
        } else if (std.mem.eql(u8, key, "recovery_checkpoint")) {
            if (recovery_checkpoint != null) return error.InvalidSessionFormat;
            var arena = std.heap.ArenaAllocator.init(alloc);
            defer arena.deinit();
            const value = try std.json.Value.jsonParse(arena.allocator(), json_reader, .{
                .max_value_len = limits.max_value_bytes,
                .allocate = .alloc_always,
                .parse_numbers = false,
            });
            recovery_checkpoint = try parseRecoveryCheckpoint(alloc, value);
        } else return error.InvalidSessionFormat;
    }
    try expectToken(try json_reader.next(), .object_end);
    try expectToken(try json_reader.next(), .end_of_document);
    return .{
        .total_input_tokens = total_input_tokens,
        .total_output_tokens = total_output_tokens,
        .context_history_start = context_history_start,
        .permission_state = permission_state,
        .last_subagent_work_id = last_subagent_work_id,
        .subagent_child = subagent_child,
        .recovery_checkpoint = recovery_checkpoint,
    };
}

fn decodeStateImpl(alloc: Allocator, source: *std.Io.Reader, limits: DecodeLimits) !DurableSessionState {
    var json_reader = std.json.Reader.init(alloc, source);
    defer json_reader.deinit();

    try expectToken(try json_reader.next(), .object_begin);
    try expectKey(&json_reader, alloc, "id");
    const id = try readStringOwned(&json_reader, alloc, 255);
    errdefer mem_utils.free(alloc, id);
    try expectKey(&json_reader, alloc, "origin_workspace_root");
    const origin_workspace_root = try readStringOwned(&json_reader, alloc, std.Io.Dir.max_path_bytes);
    errdefer mem_utils.free(alloc, origin_workspace_root);
    try expectKey(&json_reader, alloc, "workspace_root");
    const workspace_root = try readStringOwned(&json_reader, alloc, std.Io.Dir.max_path_bytes);
    errdefer mem_utils.free(alloc, workspace_root);
    try expectKey(&json_reader, alloc, "created_at_ms");
    const created_at_ms = try readI64(&json_reader, alloc);
    try expectKey(&json_reader, alloc, "updated_at_ms");
    const updated_at_ms = try readI64(&json_reader, alloc);
    try expectKey(&json_reader, alloc, "conversation_language");
    const language_raw = try readStringOwned(&json_reader, alloc, session.ConversationLanguage.max_len);
    defer mem_utils.free(alloc, language_raw);
    const conversation_language = try parseConversationLanguage(language_raw);

    try expectKey(&json_reader, alloc, "preferences");
    var preferences = preferences: {
        var buffer: [8 * 1024]u8 = undefined;
        var fixed = std.heap.FixedBufferAllocator.init(&buffer);
        const value = std.json.Value.jsonParse(fixed.allocator(), &json_reader, .{
            .max_value_len = 1024,
            .allocate = .alloc_always,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.InvalidSessionFormat,
            else => return err,
        };
        break :preferences try parse_preferences(alloc, value);
    };
    errdefer preferences.deinit(alloc);

    const history = try decodeHistory(alloc, &json_reader, limits);
    errdefer session.freeHistoryTurnSlice(alloc, history);
    var tail = try decodeStateTail(alloc, &json_reader, limits);
    errdefer tail.deinit(alloc);
    const state = DurableSessionState{
        .id = id,
        .origin_workspace_root = origin_workspace_root,
        .workspace_root = workspace_root,
        .created_at_ms = created_at_ms,
        .updated_at_ms = updated_at_ms,
        .conversation_language = conversation_language,
        .preferences = preferences,
        .history = history,
        .context_history_start = tail.context_history_start,
        .total_input_tokens = tail.total_input_tokens,
        .total_output_tokens = tail.total_output_tokens,
        .permission_state = tail.permission_state,
        .last_subagent_work_id = tail.last_subagent_work_id,
        .subagent_child = tail.subagent_child,
        .recovery_checkpoint = tail.recovery_checkpoint,
    };
    try validateStateWithPermissionMigration(state, true);
    return state;
}

pub fn parseRecoveryCheckpoint(alloc: Allocator, value: std.json.Value) !RecoveryCheckpoint {
    return parseRecoveryCheckpointWithImages(alloc, value, .{});
}

inline fn failRecoveryCheckpoint(err: anytype) @TypeOf(err)!RecoveryCheckpoint {
    return @errorCast(failRecoveryCheckpointDynamic(err));
}

noinline fn failRecoveryCheckpointDynamic(err: anyerror) anyerror!RecoveryCheckpoint {
    return err;
}

/// Like `parseRecoveryCheckpoint`, but reads the image bytes a libfx journal
/// keeps outside each image from `sources`.
pub fn parseRecoveryCheckpointWithImages(alloc: Allocator, value: std.json.Value, sources: ImageSources) !RecoveryCheckpoint {
    const raw_object = try requireObject(value);
    const version = try requireU64(raw_object, "version");
    const legacy_route = raw_object.contains("route_identity");
    const object = if (legacy_route) legacy: {
        try validate_legacy_recovery_route(raw_object.get("route_identity").?, version);
        const delivery = try requireString(raw_object, "delivery");
        if (!std.mem.eql(u8, delivery, "possibly_sent") and !std.mem.eql(u8, delivery, "definitely_unsent")) return failRecoveryCheckpoint(error.InvalidDurableField);
        break :legacy try exactObject(value, &.{
            "version",                    "route_identity",          "delivery",   "turn_id",     "user",                "assistant_source", "execution",
            "cause",                      "action",                  "tool_state", "route_model", "requested_fast_mode", "fast_mode",        "max_provider_attempts",
            "consumed_provider_attempts", "outstanding_reservation",
        });
    } else switch (version) {
        1 => if (raw_object.get("route_provider") != null)
            try exactObject(value, &.{
                "version",             "turn_id",   "user",                  "assistant_source",           "execution",
                "cause",               "action",    "tool_state",            "route_model",                "route_provider",
                "requested_fast_mode", "fast_mode", "max_provider_attempts", "consumed_provider_attempts", "outstanding_reservation",
            })
        else
            try exactObject(value, &.{
                "version",   "turn_id",               "user",                       "assistant_source",        "execution",
                "cause",     "action",                "tool_state",                 "route_model",             "requested_fast_mode",
                "fast_mode", "max_provider_attempts", "consumed_provider_attempts", "outstanding_reservation",
            }),
        2 => if (raw_object.contains("requested_ultrafast_mode") or raw_object.contains("ultrafast_mode"))
            try exactObject(value, &.{
                "version",             "turn_id",   "user",                     "assistant_source", "execution",             "cause",                      "action",                  "tool_state", "authority",
                "requested_fast_mode", "fast_mode", "requested_ultrafast_mode", "ultrafast_mode",   "max_provider_attempts", "consumed_provider_attempts", "outstanding_reservation",
            })
        else
            try exactObject(value, &.{
                "version",   "turn_id",               "user",                       "assistant_source",        "execution",
                "cause",     "action",                "tool_state",                 "authority",               "requested_fast_mode",
                "fast_mode", "max_provider_attempts", "consumed_provider_attempts", "outstanding_reservation",
            }),
        else => return failRecoveryCheckpoint(error.InvalidDurableField),
    };
    const user = try parseUserTurn(alloc, object.get("user") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat), sources);
    errdefer session.freeUserTurn(alloc, user);
    const assistant_source = try parseDurableBytes(alloc, object.get("assistant_source") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat));
    errdefer alloc.free(assistant_source);
    const execution = try parseExecutionMemoryWith(alloc, object.get("execution") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat), sources);
    errdefer session.freeExecutionMemory(alloc, execution);
    const authority = if (legacy_route) TurnAuthority{
        .provider = .gateway,
        .model = try parseDurableBytes(alloc, object.get("route_model") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat)),
    } else if (version == 1) legacy: {
        const model = try parseDurableBytes(alloc, object.get("route_model") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat));
        errdefer alloc.free(model);
        break :legacy TurnAuthority{
            .provider = if (object.get("route_provider")) |provider_value| blk: {
                if (provider_value != .string) return failRecoveryCheckpoint(error.InvalidDurableField);
                break :blk model_provider.parse(provider_value.string) orelse return failRecoveryCheckpoint(error.InvalidDurableField);
            } else .gateway,
            .model = model,
        };
    } else try parseTurnAuthority(alloc, object.get("authority") orelse return failRecoveryCheckpoint(error.InvalidSessionFormat));
    errdefer {
        var owned_authority = authority;
        owned_authority.deinit(alloc);
    }
    const max_provider_attempts = std.math.cast(usize, try requireU64(object, "max_provider_attempts")) orelse
        return failRecoveryCheckpoint(error.InvalidDurableField);
    const consumed_provider_attempts = std.math.cast(usize, try requireU64(object, "consumed_provider_attempts")) orelse
        return failRecoveryCheckpoint(error.InvalidDurableField);
    return .{
        .version = 2,
        .disposition = if (legacy_route) .history_only else .continuable,
        .turn_id = try requireU64(object, "turn_id"),
        .user = user,
        .assistant_source = assistant_source,
        .execution = execution,
        .cause = recoveryCauseFromText(try requireString(object, "cause")) orelse
            return failRecoveryCheckpoint(error.InvalidDurableField),
        .action = std.meta.stringToEnum(types.ModelRecoveryAction, try requireString(object, "action")) orelse
            return failRecoveryCheckpoint(error.InvalidDurableField),
        .tool_state = std.meta.stringToEnum(RecoveryToolState, try requireString(object, "tool_state")) orelse
            return failRecoveryCheckpoint(error.InvalidDurableField),
        .authority = authority,
        .requested_fast_mode = try requireBool(object, "requested_fast_mode"),
        .fast_mode = try requireBool(object, "fast_mode"),
        .requested_ultrafast_mode = if (object.contains("requested_ultrafast_mode")) try requireBool(object, "requested_ultrafast_mode") else false,
        .ultrafast_mode = if (object.contains("ultrafast_mode")) try requireBool(object, "ultrafast_mode") else false,
        .max_provider_attempts = max_provider_attempts,
        .consumed_provider_attempts = consumed_provider_attempts,
        .outstanding_reservation = try requireBool(object, "outstanding_reservation"),
    };
}

/// Checkpoints from before fx stopped closing connections when the Mac wakes
/// can name the cause `system_resumed`. fx recovered from it exactly like a
/// lost connection, so it loads as one.
fn recoveryCauseFromText(text: []const u8) ?types.ModelRecoveryCause {
    if (std.mem.eql(u8, text, "system_resumed")) return .connectivity_lost;
    return std.meta.stringToEnum(types.ModelRecoveryCause, text);
}

test "legacy route checkpoints retain history without resumable authority" {
    const alloc = std.testing.allocator;
    const routes = [_][]const u8{
        "{\"connection_id\":\"vercel\",\"adapter_kind\":\"vercel_ai_gateway\",\"permission_review_model_id\":\"review\"}",
        "{\"connection_id\":\"vercel\",\"adapter_kind\":\"vercel_ai_gateway\",\"permission_review_model_id\":\"review\",\"vision_model_id\":\"vision\",\"subagent_model_id\":\"child\"}",
        "{\"version\":1,\"connection_id\":\"vercel\",\"adapter_kind\":\"vercel_ai_gateway\",\"endpoint\":\"https://unused.invalid\",\"protocol\":\"vercel_ai_gateway\",\"credential_ref\":\"unused\",\"permission_review_model_id\":\"review\",\"vision_model_id\":\"vision\",\"subagent_model_id\":\"child\"}",
    };
    const fields = "\"turn_id\":1,\"user\":{\"text\":\"saved request\",\"images\":[]},\"assistant_source\":\"saved partial\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]},\"cause\":\"response_interrupted\",\"action\":\"continuing_response\",\"tool_state\":\"uncertain\",\"route_model\":\"test/model\",\"requested_fast_mode\":false,\"fast_mode\":false,\"max_provider_attempts\":3,\"consumed_provider_attempts\":0,\"outstanding_reservation\":false}";
    for (routes, 2..) |route, version| {
        for ([_][]const u8{ "possibly_sent", "definitely_unsent" }) |delivery| {
            const bytes = try alloc.print("{{\"version\":{d},\"route_identity\":{s},\"delivery\":\"{s}\",{s}", .{ version, route, delivery, fields });
            defer alloc.free(bytes);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
            defer parsed.deinit();
            var checkpoint = try parseRecoveryCheckpoint(alloc, parsed.value);
            defer checkpoint.deinit(alloc);
            try std.testing.expectEqual(.history_only, checkpoint.disposition);
            try std.testing.expect(checkpoint.authority.credential_source == null);
            try std.testing.expect(checkpoint.authority.credential_identity == null);
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            try std.testing.expectError(error.InvalidDurableField, writeRecoveryCheckpoint(&out.writer, checkpoint));
            try std.testing.expectEqual(@as(usize, 0), out.written().len);
            const borrowed = DurableSessionState{
                .id = @constCast("legacy"),
                .origin_workspace_root = @constCast("/workspace"),
                .workspace_root = @constCast("/workspace"),
                .created_at_ms = 1,
                .updated_at_ms = 2,
                .conversation_language = .literal("en"),
                .preferences = .{ .model = @constCast("test/model"), .effort = .auto, .fast_mode = false },
                .history = &.{},
                .total_input_tokens = 0,
                .total_output_tokens = 0,
                .recovery_checkpoint = checkpoint,
            };
            try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
                fn check(a: Allocator, original: DurableSessionState) !void {
                    var state = try original.dupe(a);
                    defer state.deinit(a);
                    try std.testing.expect(try state.archive_legacy_recovery(a));
                    try std.testing.expect(!(try state.archive_legacy_recovery(a)));
                    try std.testing.expect(state.recovery_checkpoint == null);
                    try std.testing.expectEqual(@as(usize, 1), state.history.len);
                    try std.testing.expectEqualStrings("saved request", state.history[0].interrupted.user.text);
                    try std.testing.expectEqualStrings("saved partial", state.history[0].interrupted.assistant.?);
                }
            }.check, .{borrowed});
        }
    }
}

fn validate_legacy_recovery_route(value: std.json.Value, version: u64) !void {
    const object = switch (version) {
        2 => try exactObject(value, &.{ "connection_id", "adapter_kind", "permission_review_model_id" }),
        3 => try exactObject(value, &.{ "connection_id", "adapter_kind", "permission_review_model_id", "vision_model_id", "subagent_model_id" }),
        4 => try exactObject(value, &.{ "version", "connection_id", "adapter_kind", "endpoint", "protocol", "credential_ref", "permission_review_model_id", "vision_model_id", "subagent_model_id" }),
        else => return error.InvalidDurableField,
    };
    if (!std.mem.eql(u8, try requireString(object, "connection_id"), "vercel") or
        !std.mem.eql(u8, try requireString(object, "adapter_kind"), "vercel_ai_gateway")) return error.InvalidDurableField;
    if (version == 4 and (try requireU64(object, "version") != 1 or
        !std.mem.eql(u8, try requireString(object, "protocol"), "vercel_ai_gateway"))) return error.InvalidDurableField;
    var fields = object.iterator();
    while (fields.next()) |field| {
        if (std.mem.eql(u8, field.key_ptr.*, "version")) continue;
        if (field.value_ptr.* != .string or field.value_ptr.string.len > 4096 or
            !std.unicode.utf8ValidateSlice(field.value_ptr.string)) return error.InvalidDurableField;
    }
}

fn parseTurnAuthority(alloc: Allocator, value: std.json.Value) !TurnAuthority {
    const object = try exactObject(value, &.{
        "provider",
        "model",
        "credential_source",
        "credential_identity",
    });
    const provider = model_provider.parse_saved(object.get("provider").?) catch return error.InvalidDurableField;
    const model = try parseDurableBytes(alloc, object.get("model") orelse return error.InvalidSessionFormat);
    errdefer alloc.free(model);
    const credential_source = if (object.get("credential_source")) |source| switch (source) {
        .null => null,
        .string => |text| types.parseRuntimeCredentialSource(text) orelse return error.InvalidDurableField,
        else => return error.InvalidDurableField,
    } else return error.InvalidSessionFormat;
    const credential_identity = if (object.get("credential_identity")) |identity| switch (identity) {
        .null => null,
        .string => |hex| identity: {
            var bytes: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
            _ = std.fmt.hexToBytes(&bytes, hex) catch return error.InvalidDurableField;
            const canonical = std.fmt.bytesToHex(bytes, .lower);
            if (!std.mem.eql(u8, &canonical, hex)) return error.InvalidDurableField;
            break :identity credential_authority.Identity{ .bytes = bytes };
        },
        else => return error.InvalidDurableField,
    } else return error.InvalidSessionFormat;
    if (credential_identity != null and credential_source == null) {
        return error.InvalidDurableField;
    }
    return .{
        .provider = provider,
        .model = model,
        .credential_source = credential_source,
        .credential_identity = credential_identity,
    };
}

noinline fn writeUserTurn(writer: *std.Io.Writer, user: session.UserTurn, image_mode: ImageWriteMode) !void {
    const blobs: ?ImageBlobs = switch (image_mode) {
        .blobs => |b| b,
        .names => |n| n.blobs,
        .embed => null,
    };
    try writer.writeAll("{\"text\":");
    try writeDurableBytes(writer, user.text);
    try writer.writeAll(",\"images\":[");
    for (user.images, 0..) |image, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.print("{{\"id\":{d},\"path\":", .{image.id});
        try writeDurableBytes(writer, image.path);
        try writer.writeAll(",\"media_type\":");
        try writeDurableBytes(writer, image.media_type);
        try writer.writeAll(",\"snapshot_path\":");
        try writeSnapshotLocator(writer, image.snapshot_path);
        try writer.writeAll(",\"snapshot_sha256\":");
        try writeOptionalDurableBytes(writer, image.snapshot_sha256);
        // Inline image bytes appear only for sessions without a filesystem
        // snapshot backend, so durable sessions keep their exact format. An
        // image the host stored is named instead; its name is the digest,
        // and its size lets an open choose the images it keeps unread.
        if (image.inline_data) |inline_data| {
            const is_named = switch (image_mode) {
                .names => |n| n.stored.holds(image),
                else => false,
            };
            if (is_named) {
                try writer.writeAll(",\"inline_ref\":");
                try writeJsonString(writer, image.snapshot_sha256.?);
                try writer.print(",\"inline_size\":{d}", .{inline_data.len});
            } else if (blobs) |collected| {
                try writer.print(",\"inline_blob\":{d}", .{collected.items.items.len});
                try collected.items.append(collected.alloc, inline_data);
            } else {
                try writer.writeAll(",\"inline_data\":");
                try writeDurableBytes(writer, inline_data);
            }
        } else if (image.droppedFromSession()) {
            // An image the session dropped keeps only its digest.
            try writer.writeAll(",\"dropped\":true");
        }
        if (image.source_ref) |source_ref| {
            if (!image_data.validSourceRef(source_ref)) return error.InvalidSessionFormat;
            try writer.writeAll(",\"source_ref\":");
            try writeJsonString(writer, source_ref);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
    if (user.work_id) |work_id| {
        try writer.writeAll(",\"work_id\":");
        try writeJsonString(writer, work_id);
    }
    try writer.writeByte('}');
}

fn writeSnapshotLocator(writer: *std.Io.Writer, value: ?[]const u8) !void {
    const path = value orelse {
        try writer.writeAll("null");
        return;
    };
    var locator_buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const locator = try session.projectSnapshotLocator(&locator_buffer, path);
    try writeDurableBytes(writer, locator);
}

/// Highest durable execution memory schema version written and read here.
/// Shared by `writeExecutionMemoryJsonFrom`, `parseExecutionMemoryWith`, and
/// `parseToolResultWith` so a version bump cannot leave the tool-result
/// decoder behind (D93).
const current_execution_schema_version: u64 = 15;

const ExecutionMemoryJsonFormat = enum {
    durable,
    presentation,
};

pub noinline fn writeExecutionMemoryJson(
    writer: *std.Io.Writer,
    execution: session.ExecutionMemory,
    format: ExecutionMemoryJsonFormat,
) !void {
    return writeExecutionMemoryJsonFrom(writer, execution, format, .{}, false);
}

/// `writeExecutionMemoryJson` with each list starting after `from` items.
/// The caller checks that every list holds at least that many.
noinline fn writeExecutionMemoryJsonFrom(
    writer: *std.Io.Writer,
    execution: session.ExecutionMemory,
    format: ExecutionMemoryJsonFormat,
    from: ExecutionCounts,
    name_tool_images: bool,
) !void {
    std.debug.assert(from.tool_steps <= execution.tool_steps.len and from.files <= execution.files.len and from.steering <= execution.steering.len);
    // Version 11 adds `context_notes` (D93), version 12 `runtime_context`
    // (D94), version 13 `toolbox_menu` and `toolbox_noted` (D103), version
    // 14 `turn_effort` and `effort_update` (D106) and version 15
    // `sent_rules` (D93). Only an execution that has them uses them, so one
    // without keeps version 10 and its exact bytes; an older fx rejects each
    // version as it rejects every newer version.
    const with_rules = format == .durable and execution.sent_rules != null;
    // Whether the effort keys are written: version 15 names them too.
    const with_effort = format == .durable and (executionHasEffort(execution) or with_rules);
    // Whether the toolbox keys are written: version 14 names them too.
    const with_toolbox = format == .durable and (executionHasToolbox(execution) or with_effort);
    // Whether the `runtime_context` key is written: versions 13 and 14 name
    // it too.
    const with_runtime_context = format == .durable and (execution.runtime_context != null or with_toolbox);
    try writer.writeAll(if (with_rules)
        std.fmt.comptimePrint("{{\"schema_version\":{d},\"tool_steps\":[", .{current_execution_schema_version})
    else if (with_effort)
        "{\"schema_version\":14,\"tool_steps\":["
    else if (with_toolbox)
        "{\"schema_version\":13,\"tool_steps\":["
    else if (with_runtime_context)
        "{\"schema_version\":12,\"tool_steps\":["
    else if (format == .durable and execution.context_notes.len > 0)
        "{\"schema_version\":11,\"tool_steps\":["
    else if (format == .durable)
        "{\"schema_version\":10,\"tool_steps\":["
    else
        "{\"schema_version\":3,\"tool_steps\":[");
    for (execution.tool_steps[from.tool_steps..], 0..) |step, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionToolStep(writer, step, format, name_tool_images);
    }
    try writer.writeAll("],\"files\":[");
    for (execution.files[from.files..], 0..) |file, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionFileEvidence(writer, file, format);
    }
    try writer.writeAll("],\"steering\":[");
    for (execution.steering[from.steering..], 0..) |steering, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionSteering(writer, steering, format);
    }
    if (with_runtime_context or (format == .durable and execution.context_notes.len > 0)) {
        // Only an execution with notes names them, so one without stays as
        // before (D93); version 12 always names them. A delta writes them
        // whole: the journal's merge keeps the delta's list (`journal.zig`
        // mergeDelta).
        try writer.writeAll("],\"context_notes\":[");
        for (execution.context_notes, 0..) |note, i| {
            if (i > 0) try writer.writeByte(',');
            try writer.writeAll("{\"text\":");
            try writeExecutionBytes(writer, note.text, format);
            try writer.print(",\"after_tool_step_count\":{d},\"sources\":", .{note.after_tool_step_count});
            try text_utils.writeJsonCompact(note.sources, writer);
            try writer.writeByte('}');
        }
    }
    if (with_runtime_context) {
        // Whole in every delta too, like the notes above. Version 13 always
        // names it, null when the turn captured none.
        try writer.writeByte(']');
        try writeOptionalRuntimeContext(writer, execution.runtime_context, format);
    }
    if (with_toolbox) {
        // Whole in every delta too, like the notes above.
        try writeToolboxRecords(writer, execution, format);
    }
    if (with_effort) try writeTurnEffort(writer, execution);
    if (with_rules) try writeSentRules(writer, execution.sent_rules.?, format);
    if (format == .durable) {
        try writer.writeAll(if (with_runtime_context) ",\"turn_summary\":" else "],\"turn_summary\":");
        if (execution.turn_summary) |summary| {
            try writeTurnSummary(writer, summary);
        } else {
            try writer.writeAll("null");
        }
    } else {
        try writer.writeByte(']');
    }
    try writer.writeByte('}');
}

/// Whether `execution` holds a toolbox record, which needs schema version 13
/// (D103).
fn executionHasToolbox(execution: session.ExecutionMemory) bool {
    return execution.toolbox_menu != null or execution.toolbox_noted != null;
}

/// Whether `execution` holds a saved turn effort, which needs schema version
/// 14 (D106).
fn executionHasEffort(execution: session.ExecutionMemory) bool {
    return execution.turn_effort != null or execution.effort_update != null;
}

fn writeTurnEffort(writer: *std.Io.Writer, execution: session.ExecutionMemory) !void {
    try writer.writeAll(",\"turn_effort\":");
    if (execution.turn_effort) |*effort| try text_utils.writeJsonCompact(effort.label(), writer) else try writer.writeAll("null");
    try writer.writeAll(",\"effort_update\":");
    if (execution.effort_update) |*update| try text_utils.writeJsonCompact(update.label(), writer) else try writer.writeAll("null");
}

/// Whole in every delta too, like the toolbox records.
fn writeSentRules(writer: *std.Io.Writer, saved: types.SavedSentRules, format: ExecutionMemoryJsonFormat) !void {
    try writer.writeAll(",\"sent_rules\":{\"workspace_root\":");
    try writeExecutionBytes(writer, saved.workspace_root, format);
    try writer.writeAll(",\"instructions\":");
    try writeExecutionBytes(writer, saved.instructions, format);
    try writer.writeAll(",\"copies\":[");
    for (saved.copies, 0..) |copy, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"path\":");
        try writeExecutionBytes(writer, copy.path, format);
        try writer.print(",\"stamp\":{d},\"text\":", .{copy.stamp});
        try writeOptionalExecutionBytes(writer, copy.text, format);
        try writer.print(",\"seeded\":{}}}", .{copy.seeded});
    }
    try writer.print("],\"compaction_count\":{d}}}", .{saved.compaction_count});
}

fn writeOptionalRuntimeContext(writer: *std.Io.Writer, texts: ?[]const []u8, format: ExecutionMemoryJsonFormat) !void {
    try writer.writeAll(",\"runtime_context\":");
    const captured = texts orelse return writer.writeAll("null");
    try writer.writeByte('[');
    for (captured, 0..) |text, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionBytes(writer, text, format);
    }
    try writer.writeByte(']');
}

fn writeToolboxRecords(writer: *std.Io.Writer, execution: session.ExecutionMemory, format: ExecutionMemoryJsonFormat) !void {
    try writer.writeAll(",\"toolbox_menu\":");
    if (execution.toolbox_menu) |menu| {
        try writer.writeAll("{\"text\":");
        try writeExecutionBytes(writer, menu.text, format);
        try writer.print(",\"entries_hash\":{d}}}", .{menu.entries_hash});
    } else {
        try writer.writeAll("null");
    }
    try writer.writeAll(",\"toolbox_noted\":");
    if (execution.toolbox_noted) |noted| {
        try writer.print("{{\"entries_hash\":{d},\"compaction_count\":{d}}}", .{ noted.entries_hash, noted.compaction_count });
    } else {
        try writer.writeAll("null");
    }
}

noinline fn writeExecutionToolStep(writer: *std.Io.Writer, step: session.ToolExecutionStep, format: ExecutionMemoryJsonFormat, name_tool_images: bool) !void {
    try writer.writeAll("{\"assistant\":");
    try writeOptionalExecutionBytes(writer, step.assistant, format);
    if (format == .durable) {
        try writer.writeAll(",\"provider_replay\":");
        try text_utils.writeJsonCompact(step.provider_replay, writer);
    }
    try writer.writeAll(",\"tool_calls\":[");
    for (step.tool_calls, 0..) |tool_call, call_index| {
        if (call_index > 0) try writer.writeByte(',');
        try writeExecutionToolCall(writer, tool_call, format);
    }
    try writer.writeAll("],\"tool_results\":[");
    for (step.tool_results, 0..) |result, result_index| {
        if (result_index > 0) try writer.writeByte(',');
        try writeExecutionToolResult(writer, result, format, name_tool_images);
    }
    try writer.writeAll("]}");
}

fn writeExecutionSteering(writer: *std.Io.Writer, steering: types.PersistedSteering, format: ExecutionMemoryJsonFormat) !void {
    try writer.writeAll("{\"text\":");
    try writeExecutionBytes(writer, steering.text, format);
    try writer.writeAll(",\"assistant_prefix\":");
    try writeOptionalExecutionBytes(writer, steering.assistant_prefix, format);
    try writer.print(",\"after_tool_step_count\":{d}}}", .{steering.after_tool_step_count});
}

/// A hash of an open turn's user turn and of each item its execution lists,
/// as a progress writes them. A writer keeps the last progress's, so the next
/// one can carry only what is new when every earlier item is unchanged.
pub const ExecutionHashes = struct {
    user: u64,
    tool_steps: []u64,
    files: []u64,
    steering: []u64,

    /// Whether `self`, a later progress's hashes, only appends to `earlier`.
    pub fn extends(self: ExecutionHashes, earlier: ExecutionHashes) bool {
        return self.user == earlier.user and
            startsWith(self.tool_steps, earlier.tool_steps) and
            startsWith(self.files, earlier.files) and
            startsWith(self.steering, earlier.steering);
    }

    pub fn counts(self: ExecutionHashes) ExecutionCounts {
        return .{ .tool_steps = self.tool_steps.len, .files = self.files.len, .steering = self.steering.len };
    }

    pub fn dupe(self: ExecutionHashes, alloc: Allocator) Allocator.Error!ExecutionHashes {
        const tool_steps = try alloc.dupe(u64, self.tool_steps);
        errdefer alloc.free(tool_steps);
        const files = try alloc.dupe(u64, self.files);
        errdefer alloc.free(files);
        return .{ .user = self.user, .tool_steps = tool_steps, .files = files, .steering = try alloc.dupe(u64, self.steering) };
    }

    pub fn deinit(self: *ExecutionHashes, alloc: Allocator) void {
        alloc.free(self.tool_steps);
        alloc.free(self.files);
        alloc.free(self.steering);
        self.* = undefined;
    }

    fn startsWith(items: []const u64, prefix: []const u64) bool {
        return items.len >= prefix.len and std.mem.eql(u64, items[0..prefix.len], prefix);
    }
};

/// The hashes of `checkpoint`'s user turn and execution items. Allocates in
/// `alloc`, which owns the result; an arena suits it.
pub fn executionHashes(alloc: Allocator, checkpoint: RecoveryCheckpoint) !ExecutionHashes {
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeUserTurn(&out.writer, checkpoint.user, .embed);
    const user = std.hash.Wyhash.hash(0, out.written());
    const execution = checkpoint.execution;
    const tool_steps = try alloc.alloc(u64, execution.tool_steps.len);
    errdefer alloc.free(tool_steps);
    for (execution.tool_steps, tool_steps) |step, *hash| {
        out.clearRetainingCapacity();
        // The turn's execution is rebuilt before each progress, and a result
        // whose message carries no time is stamped again then, so the
        // comparison leaves the time out: a progress that extends another
        // keeps the times it recorded.
        const results = try alloc.dupe(types.PersistedToolResult, step.tool_results);
        defer alloc.free(results);
        for (results) |*result| result.created_at_ms = 0;
        var stable = step;
        stable.tool_results = results;
        try writeExecutionToolStep(&out.writer, stable, .durable, false);
        hash.* = std.hash.Wyhash.hash(0, out.written());
    }
    const files = try alloc.alloc(u64, execution.files.len);
    errdefer alloc.free(files);
    for (execution.files, files) |file, *hash| {
        out.clearRetainingCapacity();
        try writeExecutionFileEvidence(&out.writer, file, .durable);
        hash.* = std.hash.Wyhash.hash(0, out.written());
    }
    const steering = try alloc.alloc(u64, execution.steering.len);
    errdefer alloc.free(steering);
    for (execution.steering, steering) |entry, *hash| {
        out.clearRetainingCapacity();
        try writeExecutionSteering(&out.writer, entry, .durable);
        hash.* = std.hash.Wyhash.hash(0, out.written());
    }
    return .{ .user = user, .tool_steps = tool_steps, .files = files, .steering = steering };
}

fn hasDurableExecutionMemory(execution: session.ExecutionMemory) bool {
    return !execution.isEmpty() or execution.turn_summary != null or execution.runtime_context != null or executionHasToolbox(execution) or executionHasEffort(execution) or execution.sent_rules != null;
}

fn writeTurnSummary(writer: *std.Io.Writer, summary: types.TurnSummary) !void {
    try writer.print(
        "{{\"started_at_ms\":{d},\"completed_at_ms\":{d},\"thinking_duration_ms\":{d},\"turn_duration_ms\":{d},\"token_progress\":{{\"input_tokens\":{d},\"output_tokens\":{d},\"input_exact\":{s},\"output_exact\":{s}}}}}",
        .{
            summary.started_at_ms,
            summary.completed_at_ms,
            summary.thinking_duration_ms,
            summary.turn_duration_ms,
            summary.token_progress.input_tokens,
            summary.token_progress.output_tokens,
            if (summary.token_progress.input_exact) "true" else "false",
            if (summary.token_progress.output_exact) "true" else "false",
        },
    );
}

fn writeExecutionBytes(
    writer: *std.Io.Writer,
    bytes: []const u8,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (format == .durable) {
        try writeDurableBytes(writer, bytes);
    } else {
        try writeJsonString(writer, bytes);
    }
}

fn writeOptionalExecutionBytes(
    writer: *std.Io.Writer,
    value: ?[]const u8,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (value) |bytes| {
        try writeExecutionBytes(writer, bytes, format);
    } else {
        try writer.writeAll("null");
    }
}

fn writeExecutionToolCall(
    writer: *std.Io.Writer,
    tool_call: session.ToolCall,
    format: ExecutionMemoryJsonFormat,
) !void {
    try writer.writeAll("{\"id\":");
    try writeExecutionBytes(writer, tool_call.id, format);
    try writer.writeAll(",\"name\":");
    try writeExecutionBytes(writer, tool_call.name, format);
    try writer.writeAll(",\"arguments_json\":");
    try writeExecutionBytes(writer, tool_call.arguments_json, format);
    try writer.writeAll(",\"provider_result\":");
    try writeOptionalExecutionBytes(writer, tool_call.provider_result, format);
    if (format == .durable) if (tool_call.persistedProvenance()) |provenance| {
        try writer.writeAll(",\"provenance\":");
        try writeJsonString(writer, @tagName(provenance));
    };
    try writer.writeByte('}');
}

noinline fn writeExecutionToolResult(
    writer: *std.Io.Writer,
    result: session.PersistedToolResult,
    format: ExecutionMemoryJsonFormat,
    name_tool_images: bool,
) !void {
    if (format == .durable and
        result.review_feedback and
        (result.status != .failure or result.provider_native))
    {
        return error.InvalidSessionFormat;
    }
    try writer.writeAll("{\"tool_call_id\":");
    try writeExecutionBytes(writer, result.tool_call_id, format);
    try writer.writeAll(",\"tool_name\":");
    try writeExecutionBytes(writer, result.tool_name, format);
    try writer.writeAll(",\"status\":");
    try writeJsonString(writer, @tagName(result.status));
    try writer.writeAll(",\"output\":");
    try writeExecutionBytes(writer, result.output, format);
    if (format == .durable or result.output_handle != null) {
        try writer.writeAll(",\"output_handle\":");
        try writeOptionalExecutionBytes(writer, result.output_handle, format);
    }
    if (format == .durable or result.preview != null) {
        try writer.writeAll(",\"preview\":");
        try writeOptionalExecutionBytes(writer, result.preview, format);
    }
    try writer.print(
        ",\"output_bytes\":{d},\"stored_output_bytes\":{d},\"truncated\":{s},\"provider_native\":{s}",
        .{
            result.output_bytes,
            result.stored_output_bytes,
            if (result.truncated) "true" else "false",
            if (result.provider_native) "true" else "false",
        },
    );
    if (format == .durable) {
        try writer.print(",\"review_feedback\":{s}", .{if (result.review_feedback) "true" else "false"});
    }
    try writer.print(",\"created_at_ms\":{d}", .{result.created_at_ms});
    try writer.writeAll(",\"permission_feedback\":[");
    for (result.permission_feedback, 0..) |feedback, i| {
        if (i > 0) try writer.writeByte(',');
        try writeExecutionBytes(writer, feedback, format);
    }
    if (result.committed_file_presentation) |presentation| {
        try writer.writeAll("],\"committed_file_presentation\":");
        try writeExecutionFilePresentation(writer, presentation, format);
    } else if (format == .durable) {
        try writer.writeAll("],\"committed_file_presentation\":null");
    } else {
        try writer.writeByte(']');
    }
    if (format == .durable) {
        try writer.writeAll(",\"command_output_replay\":");
        try writeOptionalCommandOutputReplay(writer, result.command_output_replay);
        try writer.writeAll(",\"command_process_presentation\":");
        try writeOptionalCommandProcessPresentation(
            writer,
            result.command_process_presentation,
        );
        try writer.writeAll(",\"terminal_action_presentation\":");
        try writeOptionalTerminalActionPresentation(
            writer,
            result.terminal_action_presentation,
        );
        if (result.tool_image_handle) |handle| {
            try writer.writeAll(",\"tool_image_handle\":");
            try writeDurableBytes(writer, handle);
        } else if (result.tool_images.len > 0) {
            try writer.writeAll(",\"tool_images\":");
            writeToolImagesTo(writer, result.tool_images, name_tool_images) catch |err| switch (err) {
                error.InvalidSourceRef, error.InvalidImage => return error.InvalidSessionFormat,
                else => |write_err| return write_err,
            };
        }
    }
    try writer.writeByte('}');
}

fn writeCancelledCommandPresentation(
    writer: *std.Io.Writer,
    presentation: session.CancelledCommandPresentation,
) !void {
    try writer.writeAll("{\"output_replay\":");
    try writeOptionalCommandOutputReplay(writer, presentation.output_replay);
    try writer.writeAll(",\"command_artifact_handle\":");
    try writeOptionalDurableBytes(writer, presentation.command_artifact_handle);
    try writer.writeByte('}');
}

fn parseCancelledCommandPresentation(
    alloc: Allocator,
    value: std.json.Value,
) !session.CancelledCommandPresentation {
    const object = try exactObject(value, &.{
        "output_replay",
        "command_artifact_handle",
    });
    const output_replay = try parseOptionalCommandOutputReplay(
        alloc,
        object.get("output_replay") orelse return error.InvalidSessionFormat,
    );
    errdefer if (output_replay) |replay| types.freeCommandOutputReplay(alloc, replay);
    return .{
        .output_replay = output_replay,
        .command_artifact_handle = try parseOptionalDurableBytes(
            alloc,
            object.get("command_artifact_handle") orelse return error.InvalidSessionFormat,
        ),
    };
}

fn writeOptionalCommandOutputReplay(
    writer: *std.Io.Writer,
    replay: ?types.CommandOutputReplay,
) !void {
    const value = replay orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .available => |descriptor| {
            try writer.writeAll("{\"kind\":\"available\",\"handle\":");
            try writeDurableBytes(writer, descriptor.handle);
            try writer.print(",\"framed_bytes\":{d}}}", .{descriptor.framed_bytes});
        },
        .unavailable => try writer.writeAll("{\"kind\":\"unavailable\"}"),
    }
}

fn writeOptionalCommandProcessPresentation(
    writer: *std.Io.Writer,
    presentation: ?types.CommandProcessPresentation,
) !void {
    const value = presentation orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .exit_code => |exit_code| try writer.print(
            "{{\"kind\":\"exit_code\",\"value\":{d}}}",
            .{exit_code},
        ),
        .signal => |signal| try writer.print(
            "{{\"kind\":\"signal\",\"value\":{d}}}",
            .{signal},
        ),
        .timed_out => try writer.writeAll("{\"kind\":\"timed_out\",\"value\":null}"),
        .output_capture_failed => try writer.writeAll("{\"kind\":\"output_capture_failed\",\"value\":null}"),
    }
}

fn writeOptionalTerminalActionPresentation(
    writer: *std.Io.Writer,
    presentation: ?types.TerminalActionPresentation,
) !void {
    const value = presentation orelse {
        try writer.writeAll("null");
        return;
    };
    switch (value) {
        .returned => |returned| {
            try writer.writeAll("{\"kind\":\"returned\",\"outcome\":");
            try writeTerminalReturnPresentation(writer, returned);
            try writer.writeByte('}');
        },
        .failed => |failed| {
            try writer.writeAll("{\"kind\":\"failed\",\"code\":");
            try writeJsonString(writer, @tagName(failed));
            try writer.writeByte('}');
        },
    }
}

fn writeTerminalReturnPresentation(
    writer: *std.Io.Writer,
    outcome: types.TerminalReturnPresentation,
) !void {
    switch (outcome) {
        .started, .condition_met, .safety_ceiling, .cancelled => {
            try writer.writeAll("{\"kind\":");
            try writeJsonString(writer, @tagName(outcome));
            try writer.writeAll(",\"value\":null}");
        },
        .exited => |code| try writer.print(
            "{{\"kind\":\"exited\",\"value\":{d}}}",
            .{code},
        ),
        .signal => |signal| try writer.print(
            "{{\"kind\":\"signal\",\"value\":{d}}}",
            .{signal},
        ),
    }
}

fn writeExecutionFilePresentation(
    writer: *std.Io.Writer,
    presentation: types.CommittedFilePresentation,
    format: ExecutionMemoryJsonFormat,
) !void {
    if (!types.committedFilePresentationContentSourceValid(presentation)) {
        return error.InvalidSessionFormat;
    }
    try writer.writeAll("{\"path\":");
    try writeExecutionBytes(writer, presentation.path, format);
    try writer.writeAll(",\"kind\":");
    try writeJsonString(writer, @tagName(presentation.kind));
    try writer.writeAll(",\"lines\":");
    try writeExecutionFilePresentationLines(writer, presentation.lines, format);
    try writer.print(
        ",\"additions\":{d},\"deletions\":{d},\"truncated\":{s},\"previous_content\":",
        .{
            presentation.additions,
            presentation.deletions,
            if (presentation.truncated) "true" else "false",
        },
    );
    try writeOptionalExecutionBytes(writer, presentation.previous_content, format);
    try writer.writeAll(",\"after_content\":");
    try writeOptionalExecutionBytes(writer, presentation.after_content, format);
    try writer.writeAll(",\"lifecycle_id\":");
    if (presentation.lifecycle_id) |lifecycle_id| {
        try writer.print("{{\"turn_id\":{d},\"call_id\":", .{lifecycle_id.turn_id});
        try writeExecutionBytes(writer, lifecycle_id.call_id, format);
        try writer.writeByte('}');
    } else {
        try writer.writeAll("null");
    }
    // Durable records omit an absent handle for compatibility with the
    // shipped 9-key shape. Presentation JSON always includes the key.
    if (presentation.content_handle) |handle| {
        try writer.writeAll(",\"content_handle\":");
        try writeExecutionBytes(writer, handle, format);
    } else if (format == .presentation) {
        try writer.writeAll(",\"content_handle\":null");
    }
    // Only presentations captured as review rows carry the key, so records
    // without rows keep their shipped shape in both formats.
    if (presentation.review_lines) |rows| {
        try writer.writeAll(",\"review_lines\":");
        try writeExecutionFilePresentationLines(writer, rows, format);
    }
    try writer.writeByte('}');
}

fn writeExecutionFilePresentationLines(
    writer: *std.Io.Writer,
    lines: []const types.CommittedFilePresentationLine,
    format: ExecutionMemoryJsonFormat,
) !void {
    try writer.writeByte('[');
    for (lines, 0..) |line, i| {
        if (i > 0) try writer.writeByte(',');
        try writer.writeAll("{\"kind\":");
        try writeJsonString(writer, @tagName(line.kind));
        try writer.writeAll(",\"old_line\":");
        try writeOptionalU32(writer, line.old_line);
        try writer.writeAll(",\"new_line\":");
        try writeOptionalU32(writer, line.new_line);
        try writer.writeAll(",\"text\":");
        try writeExecutionBytes(writer, line.text, format);
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

fn writeExecutionFileEvidence(
    writer: *std.Io.Writer,
    file: session.FileEvidence,
    format: ExecutionMemoryJsonFormat,
) !void {
    try writer.writeAll("{\"path\":");
    try writeExecutionBytes(writer, file.path, format);
    try writer.writeAll(",\"new_path\":");
    try writeOptionalExecutionBytes(writer, file.new_path, format);
    try writer.writeAll(",\"tool_call_id\":");
    try writeExecutionBytes(writer, file.tool_call_id, format);
    try writer.writeAll(",\"tool_name\":");
    try writeExecutionBytes(writer, file.tool_name, format);
    try writer.writeAll(",\"action\":");
    try writeJsonString(writer, @tagName(file.action));
    try writer.writeAll(",\"status\":");
    try writeJsonString(writer, @tagName(file.status));
    try writer.print(",\"model_view_covers_full_file\":{s},\"stale\":{s}", .{
        if (file.model_view_covers_full_file) "true" else "false",
        if (file.stale) "true" else "false",
    });
    try writer.writeByte('}');
}

fn parseUserTurn(alloc: Allocator, value: std.json.Value, sources: ImageSources) !session.UserTurn {
    const source = try requireObject(value);
    const object = if (source.count() == 2)
        try exactObject(value, &.{ "text", "images" })
    else
        try exactObject(value, &.{ "text", "images", "work_id" });
    const text = try parseRequiredDurableBytes(alloc, object, "text");
    errdefer mem_utils.free(alloc, text);
    const work_id = if (object.get("work_id")) |_|
        try alloc.dupe(u8, try requireString(object, "work_id"))
    else
        null;
    errdefer if (work_id) |id| mem_utils.free(alloc, id);
    if (work_id) |id| session.validateWorkId(id) catch return error.InvalidSessionFormat;
    const images_value = object.get("images") orelse return error.InvalidSessionFormat;
    if (images_value != .array) return error.InvalidSessionFormat;
    if (images_value.array.items.len == 0) return .{ .text = text, .work_id = work_id };

    const images = try alloc.alloc(session.ImageAttachment, images_value.array.items.len);
    errdefer mem_utils.free(alloc, images);
    var parsed_count: usize = 0;
    errdefer {
        for (images[0..parsed_count]) |image| {
            types.freeImageAttachment(alloc, image);
        }
    }
    for (images_value.array.items, 0..) |image_value, i| {
        const image = try imageAttachmentObject(image_value);
        const path = try parseRequiredDurableBytes(alloc, image, "path");
        errdefer mem_utils.free(alloc, path);
        const media_type = try parseRequiredDurableBytes(alloc, image, "media_type");
        errdefer mem_utils.free(alloc, media_type);
        const snapshot_path: ?[]u8 = if (comptime build_options.libfx_kernel) blk: {
            if ((image.get("snapshot_path") orelse .null) != .null) return error.InvalidSessionFormat;
            break :blk null;
        } else try parseOptionalDurableBytes(
            alloc,
            image.get("snapshot_path") orelse .null,
        );
        errdefer if (snapshot_path) |path_bytes| mem_utils.free(alloc, path_bytes);
        const snapshot_sha256 = try parseOptionalDurableBytes(
            alloc,
            image.get("snapshot_sha256") orelse .null,
        );
        errdefer if (snapshot_sha256) |sha256_bytes| mem_utils.free(alloc, sha256_bytes);
        const inline_image = try parseInlineImageBytes(alloc, image, sources);
        const inline_data = inline_image.bytes;
        errdefer if (inline_data) |inline_bytes| mem_utils.free(alloc, inline_bytes);
        const source_ref = if (image.get("source_ref")) |_| source: {
            const source_bytes = try requireString(image, "source_ref");
            if (!image_data.validSourceRef(source_bytes)) return error.InvalidSessionFormat;
            break :source try alloc.dupe(u8, source_bytes);
        } else null;
        errdefer if (source_ref) |source_bytes| alloc.free(source_bytes);
        const dropped = if (image.get("dropped")) |dropped_value| switch (dropped_value) {
            .bool => |flag| if (flag) true else return error.InvalidSessionFormat,
            else => return error.InvalidSessionFormat,
        } else false;
        if (dropped) {
            // An image the session dropped keeps only the digest naming it.
            if (inline_image.name != null or inline_data != null or snapshot_path != null) return error.InvalidSessionFormat;
            _ = imageName(snapshot_sha256 orelse return error.InvalidSessionFormat) orelse return error.InvalidSessionFormat;
        } else if (inline_image.name) |name| {
            // A named image is the host's stored copy of exactly the bytes
            // its digest names; with none staged, `sources` records it.
            if (snapshot_path != null) return error.InvalidSessionFormat;
            const digest = snapshot_sha256 orelse return error.InvalidSessionFormat;
            if (!std.mem.eql(u8, digest, &name)) return error.InvalidSessionFormat;
            if (inline_data) |inline_bytes| try validateInlineImageBytes(inline_bytes, media_type);
        } else if (inline_data) |inline_bytes| {
            // Inline images carry their own bytes: no snapshot file, but the
            // digest stays so request-time verification is unchanged.
            if (snapshot_path != null or snapshot_sha256 == null) return error.InvalidSessionFormat;
            try validateInlineImageBytes(inline_bytes, media_type);
        } else if ((snapshot_path == null) != (snapshot_sha256 == null)) return error.InvalidSessionFormat;
        images[i] = .{
            .id = try requireUsize(image, "id"),
            .path = path,
            .media_type = media_type,
            .snapshot_path = snapshot_path,
            .snapshot_sha256 = snapshot_sha256,
            .inline_data = inline_data,
            .source_ref = source_ref,
        };
        parsed_count += 1;
    }
    return .{ .text = text, .images = images, .work_id = work_id };
}

/// An image's bytes as a parse found them, and its name when the object
/// named it. A named image with no bytes was not staged.
const InlineImage = struct {
    bytes: ?[]u8 = null,
    name: ?ImageName = null,
};

/// Reads an inline image's bytes from `inline_data`, from the raw blob of a
/// libfx kernel checkpoint named by `inline_blob`, or from the host's staged
/// copy named by `inline_ref`. Caller owns the bytes.
fn parseInlineImageBytes(
    alloc: Allocator,
    image: std.json.ObjectMap,
    sources: ImageSources,
) !InlineImage {
    if (image.get("inline_ref")) |ref_value| {
        const resolver = sources.names orelse return error.InvalidSessionFormat;
        if (image.get("inline_data") != null or image.get("inline_blob") != null or ref_value != .string) {
            return error.InvalidSessionFormat;
        }
        const name = imageName(ref_value.string) orelse return error.InvalidSessionFormat;
        const size = try requireUsize(image, "inline_size");
        if (size == 0 or size > image_attachments.max_image_bytes) return error.InvalidSessionFormat;
        const bytes = try resolver.resolve(alloc, name, size);
        if (bytes) |staged| if (staged.len != size) {
            alloc.free(staged);
            return error.InvalidSessionFormat;
        };
        return .{ .bytes = bytes, .name = name };
    }
    if (image.get("inline_size") != null) return error.InvalidSessionFormat;
    const blob_value = image.get("inline_blob") orelse
        return .{ .bytes = try parseOptionalDurableBytes(alloc, image.get("inline_data") orelse .null) };
    const blobs = sources.blobs orelse return error.InvalidSessionFormat;
    if (image.get("inline_data") != null or blob_value != .integer) return error.InvalidSessionFormat;
    const index = std.math.cast(usize, blob_value.integer) orelse return error.InvalidSessionFormat;
    return .{ .bytes = try alloc.dupe(u8, try blobs.take(index)) };
}

fn imageAttachmentObject(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.InvalidSessionFormat;
    var has_id = false;
    var has_path = false;
    var has_media_type = false;
    var iterator = value.object.iterator();
    while (iterator.next()) |entry| {
        if (std.mem.eql(u8, entry.key_ptr.*, "id")) {
            has_id = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "path")) {
            has_path = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "media_type")) {
            has_media_type = true;
        } else if (std.mem.eql(u8, entry.key_ptr.*, "snapshot_path") or
            std.mem.eql(u8, entry.key_ptr.*, "snapshot_sha256") or
            std.mem.eql(u8, entry.key_ptr.*, "inline_data") or
            std.mem.eql(u8, entry.key_ptr.*, "inline_blob") or
            std.mem.eql(u8, entry.key_ptr.*, "inline_ref") or
            std.mem.eql(u8, entry.key_ptr.*, "inline_size") or
            std.mem.eql(u8, entry.key_ptr.*, "dropped") or
            std.mem.eql(u8, entry.key_ptr.*, "source_ref"))
        {
            continue;
        } else {
            return error.InvalidSessionFormat;
        }
    }
    if (!has_id or !has_path or !has_media_type) return error.InvalidSessionFormat;
    return value.object;
}

/// Format-level validation for image bytes embedded in a checkpoint or host
/// session: bounded, non-empty, and sniffing to the declared media type.
/// Content integrity beyond the payload envelope is verified at request time
/// by `loadVerifiedSnapshot`.
fn validateInlineImageBytes(bytes: []const u8, media_type: []const u8) !void {
    if (bytes.len == 0 or bytes.len > image_attachments.max_image_bytes) {
        return error.InvalidSessionFormat;
    }
    const detected = image_data.detectMediaTypeFromBytes(bytes) orelse
        return error.InvalidSessionFormat;
    if (!std.mem.eql(u8, detected, media_type)) return error.InvalidSessionFormat;
}

/// Parses persisted execution memory, reading named tool images from `sources`.
fn parseExecutionMemoryWith(alloc: Allocator, value: std.json.Value, sources: ImageSources) !session.ExecutionMemory {
    @branchHint(.cold);
    const source = try requireObject(value);
    const schema_version = try requireU64(source, "schema_version");
    const object = switch (schema_version) {
        1...4 => try exactObject(value, &.{ "schema_version", "tool_steps", "files" }),
        5 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "turn_summary" }),
        6...10 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "turn_summary" }),
        11 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "context_notes", "turn_summary" }),
        12 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "context_notes", "runtime_context", "turn_summary" }),
        13 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "context_notes", "runtime_context", "toolbox_menu", "toolbox_noted", "turn_summary" }),
        14 => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "context_notes", "runtime_context", "toolbox_menu", "toolbox_noted", "turn_effort", "effort_update", "turn_summary" }),
        current_execution_schema_version => try exactObject(value, &.{ "schema_version", "tool_steps", "files", "steering", "context_notes", "runtime_context", "toolbox_menu", "toolbox_noted", "turn_effort", "effort_update", "sent_rules", "turn_summary" }),
        else => return error.InvalidSessionFormat,
    };
    const tool_steps = try parseToolSteps(
        alloc,
        object.get("tool_steps") orelse return error.InvalidSessionFormat,
        schema_version,
        sources,
    );
    errdefer session.freeExecutionMemory(alloc, .{ .tool_steps = tool_steps });
    const files = try parseFiles(alloc, object.get("files") orelse return error.InvalidSessionFormat);
    errdefer types.freeFileEvidenceSlice(alloc, files);
    const steering: []types.PersistedSteering = if (schema_version >= 6)
        try parsePersistedSteering(
            alloc,
            object.get("steering") orelse return error.InvalidSessionFormat,
            schema_version,
            tool_steps.len,
        )
    else
        &.{};
    errdefer types.freePersistedSteering(alloc, steering);
    const context_notes: []types.PersistedContextNote = if (object.get("context_notes")) |notes|
        try parsePersistedContextNotes(alloc, notes, tool_steps.len)
    else
        &.{};
    errdefer types.freePersistedContextNotes(alloc, context_notes);
    const runtime_context: ?[][]u8 = if (object.get("runtime_context")) |texts|
        if (schema_version >= 13 and texts == .null) null else try parseRuntimeContext(alloc, texts)
    else
        null;
    errdefer if (runtime_context) |texts| types.freeRuntimeContext(alloc, texts);
    const toolbox_menu = if (object.get("toolbox_menu")) |menu| try parseToolboxMenu(alloc, menu) else null;
    errdefer if (toolbox_menu) |menu| alloc.free(menu.text);
    const toolbox_noted = if (object.get("toolbox_noted")) |noted| try parseToolboxNoted(noted) else null;
    const turn_effort: ?types.ReasoningEffort = if (object.get("turn_effort")) |label| try parseOptionalTurnEffort(label) else null;
    const effort_update: ?types.ReasoningEffort = if (object.get("effort_update")) |label| try parseOptionalTurnEffort(label) else null;
    // Version 14 is written only for a turn that saved an effort.
    if (schema_version == 14 and turn_effort == null and effort_update == null) return error.InvalidSessionFormat;
    // Version 15 is written only for a turn that saved its rules.
    const sent_rules: ?types.SavedSentRules = if (object.get("sent_rules")) |saved| try parseSentRules(alloc, saved) else null;
    errdefer if (sent_rules) |saved| types.freeSavedSentRules(alloc, saved);
    const turn_summary = if (schema_version >= 5)
        try parseOptionalTurnSummary(object.get("turn_summary").?)
    else
        null;
    return .{
        .tool_steps = tool_steps,
        .files = files,
        .steering = steering,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = toolbox_noted,
        .turn_effort = turn_effort,
        .effort_update = effort_update,
        .sent_rules = sent_rules,
        .turn_summary = turn_summary,
    };
}

/// Caller owns the result; free it with `types.freeSavedSentRules` (D93).
fn parseSentRules(alloc: Allocator, value: std.json.Value) !types.SavedSentRules {
    const object = try exactObject(value, &.{ "workspace_root", "instructions", "copies", "compaction_count" });
    const workspace_root = try parseRequiredDurableBytes(alloc, object, "workspace_root");
    errdefer alloc.free(workspace_root);
    const instructions = try parseRequiredDurableBytes(alloc, object, "instructions");
    errdefer alloc.free(instructions);
    const list = object.get("copies").?;
    if (list != .array) return error.InvalidSessionFormat;
    const copies = try alloc.alloc(types.SavedRuleCopy, list.array.items.len);
    var initialized: usize = 0;
    errdefer {
        for (copies[0..initialized]) |copy| {
            alloc.free(copy.path);
            if (copy.text) |text| alloc.free(text);
        }
        alloc.free(copies);
    }
    for (list.array.items, copies) |entry, *copy| {
        const fields = try exactObject(entry, &.{ "path", "stamp", "text", "seeded" });
        const path = try parseRequiredDurableBytes(alloc, fields, "path");
        errdefer alloc.free(path);
        const stamp = try requireU64(fields, "stamp");
        const seeded = try requireBool(fields, "seeded");
        const text = try parseOptionalDurableBytes(alloc, fields.get("text").?);
        copy.* = .{ .path = path, .stamp = stamp, .text = text, .seeded = seeded };
        initialized += 1;
    }
    return .{ .workspace_root = workspace_root, .instructions = instructions, .copies = copies, .compaction_count = try requireUsize(object, "compaction_count") };
}

/// A saved turn effort or update is one effort label, `auto` included, or
/// null for none (D106).
fn parseOptionalTurnEffort(value: std.json.Value) !?types.ReasoningEffort {
    if (value == .null) return null;
    if (value != .string) return error.InvalidSessionFormat;
    return types.ReasoningEffort.parse(value.string) orelse error.InvalidSessionFormat;
}

/// Caller owns the text. Null when the turn kept no menu (D103).
fn parseToolboxMenu(alloc: Allocator, value: std.json.Value) !?types.SavedToolboxMenu {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "text", "entries_hash" });
    const entries_hash = try requireU64(object, "entries_hash");
    return .{ .text = try parseRequiredDurableBytes(alloc, object, "text"), .entries_hash = entries_hash };
}

/// Null when the turn added no toolbox change note (D103).
fn parseToolboxNoted(value: std.json.Value) !?types.ToolboxNoted {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "entries_hash", "compaction_count" });
    return .{ .entries_hash = try requireU64(object, "entries_hash"), .compaction_count = try requireUsize(object, "compaction_count") };
}

/// Caller owns the result. Boundaries never decrease and never pass the
/// turn's steps.
/// Caller owns the result. A saved runtime context has at least one message.
fn parseRuntimeContext(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array or value.array.items.len == 0) return error.InvalidSessionFormat;
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidSessionFormat;
    }
    const texts = try alloc.alloc([]u8, value.array.items.len);
    var parsed_count: usize = 0;
    errdefer {
        for (texts[0..parsed_count]) |text| alloc.free(text);
        alloc.free(texts);
    }
    for (value.array.items, texts) |item, *text| {
        text.* = try alloc.dupe(u8, item.string);
        parsed_count += 1;
    }
    return texts;
}

fn parsePersistedContextNotes(
    alloc: Allocator,
    value: std.json.Value,
    tool_step_count: usize,
) ![]types.PersistedContextNote {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const notes = try alloc.alloc(types.PersistedContextNote, value.array.items.len);
    errdefer alloc.free(notes);
    var parsed_count: usize = 0;
    errdefer for (notes[0..parsed_count]) |item| types.freePersistedContextNote(alloc, item);
    var prior: usize = 0;
    for (value.array.items, notes) |item, *dest| {
        const object = try exactObject(item, &.{ "text", "after_tool_step_count", "sources" });
        const after_tool_step_count = try requireUsize(object, "after_tool_step_count");
        if (after_tool_step_count > tool_step_count or after_tool_step_count < prior) return error.InvalidSessionFormat;
        const text = try parseDurableBytes(alloc, object.get("text") orelse return error.InvalidSessionFormat);
        errdefer alloc.free(text);
        dest.* = .{
            .text = text,
            .after_tool_step_count = after_tool_step_count,
            .sources = try parseNoteSources(alloc, object.get("sources") orelse return error.InvalidSessionFormat),
        };
        parsed_count += 1;
        prior = after_tool_step_count;
    }
    return notes;
}

/// The instruction files a note delivered. Caller owns the result.
fn parseNoteSources(alloc: Allocator, value: std.json.Value) ![]types.ContextNoteSource {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const sources = try alloc.alloc(types.ContextNoteSource, value.array.items.len);
    errdefer alloc.free(sources);
    var parsed: usize = 0;
    errdefer for (sources[0..parsed]) |source| alloc.free(source.path);
    for (value.array.items, sources) |item, *dest| {
        const object = try exactObject(item, &.{ "path", "stamp" });
        const path = try requireString(object, "path");
        if (path.len == 0) return error.InvalidSessionFormat;
        const stamp = try requireU64(object, "stamp");
        dest.* = .{ .path = try alloc.dupe(u8, path), .stamp = stamp };
        parsed += 1;
    }
    return sources;
}

fn parsePersistedSteering(
    alloc: Allocator,
    value: std.json.Value,
    schema_version: u64,
    tool_step_count: usize,
) ![]types.PersistedSteering {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const steering = try alloc.alloc(types.PersistedSteering, value.array.items.len);
    errdefer alloc.free(steering);
    var parsed_count: usize = 0;
    errdefer for (steering[0..parsed_count]) |item| {
        alloc.free(item.text);
        if (item.assistant_prefix) |prefix| alloc.free(prefix);
    };
    var prior_tool_step_count: usize = 0;
    for (value.array.items, 0..) |item, index| {
        const parsed = if (schema_version == 6)
            types.PersistedSteering{
                .text = try parseDurableBytes(alloc, item),
                .after_tool_step_count = tool_step_count,
            }
        else blk: {
            const object = try exactObject(item, &.{ "text", "assistant_prefix", "after_tool_step_count" });
            const after_tool_step_count = try requireUsize(object, "after_tool_step_count");
            if (after_tool_step_count > tool_step_count or
                (index > 0 and after_tool_step_count < prior_tool_step_count))
            {
                return error.InvalidSessionFormat;
            }
            const text = try parseDurableBytes(
                alloc,
                object.get("text") orelse return error.InvalidSessionFormat,
            );
            const assistant_prefix = parseOptionalDurableBytes(
                alloc,
                object.get("assistant_prefix") orelse return error.InvalidSessionFormat,
            ) catch |err| {
                alloc.free(text);
                return err;
            };
            break :blk types.PersistedSteering{
                .text = text,
                .assistant_prefix = assistant_prefix,
                .after_tool_step_count = after_tool_step_count,
            };
        };
        steering[index] = parsed;
        parsed_count += 1;
        prior_tool_step_count = parsed.after_tool_step_count;
    }
    return steering;
}

fn parseOptionalTurnSummary(value: std.json.Value) !?types.TurnSummary {
    if (value == .null) return null;
    const object = try exactObject(value, &.{
        "started_at_ms",
        "completed_at_ms",
        "thinking_duration_ms",
        "turn_duration_ms",
        "token_progress",
    });
    const token_progress = try exactObject(
        object.get("token_progress") orelse return error.InvalidSessionFormat,
        &.{ "input_tokens", "output_tokens", "input_exact", "output_exact" },
    );
    const summary = types.TurnSummary{
        .started_at_ms = try requireI64(object, "started_at_ms"),
        .completed_at_ms = try requireI64(object, "completed_at_ms"),
        .thinking_duration_ms = try requireU64(object, "thinking_duration_ms"),
        .turn_duration_ms = try requireU64(object, "turn_duration_ms"),
        .token_progress = .{
            .input_tokens = try requireU64(token_progress, "input_tokens"),
            .output_tokens = try requireU64(token_progress, "output_tokens"),
            .input_exact = try requireBool(token_progress, "input_exact"),
            .output_exact = try requireBool(token_progress, "output_exact"),
        },
    };
    if (summary.started_at_ms < 0 or
        summary.completed_at_ms < summary.started_at_ms)
    {
        return error.InvalidSessionFormat;
    }
    return summary;
}

fn parseToolSteps(
    alloc: Allocator,
    value: std.json.Value,
    schema_version: u64,
    sources: ImageSources,
) ![]session.ToolExecutionStep {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const steps = try alloc.alloc(session.ToolExecutionStep, value.array.items.len);
    errdefer mem_utils.free(alloc, steps);
    var parsed_count: usize = 0;
    errdefer for (steps[0..parsed_count]) |step| {
        if (step.assistant) |assistant| mem_utils.free(alloc, assistant);
        if (step.provider_replay) |replay| types.freeProviderReplay(alloc, replay);
        session.freeToolCallSlice(alloc, step.tool_calls);
        session.freePersistedToolResults(alloc, step.tool_results);
    };
    for (value.array.items, 0..) |step_value, i| {
        const object = if (schema_version >= 9)
            try exactObject(step_value, &.{ "assistant", "tool_calls", "tool_results", "provider_replay" })
        else
            try exactObject(step_value, &.{ "assistant", "tool_calls", "tool_results" });
        const assistant = try parseOptionalDurableBytes(alloc, object.get("assistant") orelse return error.InvalidSessionFormat);
        errdefer if (assistant) |owned| mem_utils.free(alloc, owned);
        const tool_calls = try parseToolCalls(alloc, object.get("tool_calls") orelse return error.InvalidSessionFormat);
        errdefer session.freeToolCallSlice(alloc, tool_calls);
        const tool_results = try parseToolResults(
            alloc,
            object.get("tool_results") orelse return error.InvalidSessionFormat,
            schema_version,
            sources,
        );
        errdefer session.freePersistedToolResults(alloc, tool_results);
        try session.repairPersistedToolArguments(alloc, tool_calls, tool_results, .schema_v3);
        const replay = try parseProviderReplay(alloc, object.get("provider_replay") orelse .null);
        steps[i] = .{
            .assistant = assistant,
            .provider_replay = replay,
            .tool_calls = tool_calls,
            .tool_results = tool_results,
        };
        parsed_count += 1;
    }
    return steps;
}

/// A saved step's provider replay, or null for none. fx writes its model
/// and its parts as JSON strings, and a typed parse also takes an array of
/// numbers as text's bytes, so each must be a JSON string.
fn parseProviderReplay(alloc: Allocator, value: std.json.Value) !?types.ProviderReplay {
    if (value == .null) return null;
    const object = try requireObject(value);
    _ = try requireString(try requireObject(object.get("source") orelse return error.InvalidSessionFormat), "model");
    _ = try requireString(object, "parts_json");
    const parsed = json_decode.parseFromValue(types.ProviderReplay, alloc, value, .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidSessionFormat,
    };
    defer parsed.deinit();
    const replay = parsed.value;
    if (types.ConversationIdentity.invalidReasonWithin(replay.source.model, types.ProviderReplay.max_source_model_bytes) != null or
        replay.parts_json.len == 0 or replay.parts_json.len > types.ProviderReplay.max_bytes or
        !std.unicode.utf8ValidateSlice(replay.parts_json)) return error.InvalidSessionFormat;
    return try types.dupeProviderReplay(alloc, replay);
}

test "a saved provider replay reads its model and parts only from JSON strings" {
    const alloc = std.testing.allocator;
    const saved = "{\"source\":{\"provider\":\"gateway\",\"model\":\"m\"},\"parts_json\":\"[]\"}";
    {
        var tree = try std.json.parseFromSlice(std.json.Value, alloc, saved, .{});
        defer tree.deinit();
        const replay = (try parseProviderReplay(alloc, tree.value)).?;
        defer types.freeProviderReplay(alloc, replay);
        try std.testing.expectEqualStrings("m", replay.source.model);
        try std.testing.expectEqualStrings("[]", replay.parts_json);
    }
    // The model as the escape ESC [2J, and the parts as "[]", each as an
    // array of its bytes, which fx never writes.
    for ([_][2][]const u8{
        .{ "\"model\":\"m\"", "\"model\":[27,91,50,74]" },
        .{ "\"parts_json\":\"[]\"", "\"parts_json\":[91,93]" },
    }) |swap| {
        const bytes = try std.mem.replaceOwned(u8, alloc, saved, swap[0], swap[1]);
        defer alloc.free(bytes);
        var tree = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer tree.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseProviderReplay(alloc, tree.value));
    }
}

/// Writes `calls` as the JSON array durable history stores them in.
pub fn writeToolCalls(writer: *std.Io.Writer, calls: []const session.ToolCall) !void {
    try writer.writeByte('[');
    for (calls, 0..) |tool_call, index| {
        if (index > 0) try writer.writeByte(',');
        try writeExecutionToolCall(writer, tool_call, .durable);
    }
    try writer.writeByte(']');
}

/// Parses the array `writeToolCalls` writes. The caller owns the result.
pub fn parseToolCalls(alloc: Allocator, value: std.json.Value) ![]session.ToolCall {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const calls = try alloc.alloc(session.ToolCall, value.array.items.len);
    errdefer mem_utils.free(alloc, calls);
    var parsed_count: usize = 0;
    errdefer for (calls[0..parsed_count]) |call| session.freeToolCall(alloc, call);
    for (value.array.items, 0..) |call_value, i| {
        calls[i] = try parseToolCall(alloc, call_value);
        parsed_count += 1;
    }
    return calls;
}

/// Resolved provenance for a decoded persisted tool call.
const ResolvedToolProvenance = struct {
    provenance: types.ToolExecutionProvenance,
    known: bool,
};

/// Parses an optional JSON `provenance` field, rejecting non-strings and
/// unknown tags. A non-null `provider_result` always resolves as known
/// `.provider_executed`; an omitted field without one keeps `.fx_local` for
/// replay while leaving `known = false`.
pub fn resolveToolCallProvenance(raw: ?std.json.Value, has_provider_result: bool) error{InvalidSessionFormat}!ResolvedToolProvenance {
    const parsed: ?types.ToolExecutionProvenance = if (raw) |entry| switch (entry) {
        .string => |text| std.meta.stringToEnum(types.ToolExecutionProvenance, text) orelse return error.InvalidSessionFormat,
        else => return error.InvalidSessionFormat,
    } else null;
    return if (has_provider_result)
        .{ .provenance = .provider_executed, .known = true }
    else
        .{ .provenance = parsed orelse .fx_local, .known = parsed != null };
}

fn parseToolCall(alloc: Allocator, value: std.json.Value) !session.ToolCall {
    const object = try exactObjectWithOptionalKeys(value, &.{ "id", "name", "arguments_json", "provider_result" }, &.{"provenance"});
    const id = try parseRequiredDurableBytes(alloc, object, "id");
    errdefer mem_utils.free(alloc, id);
    const name = try parseRequiredDurableBytes(alloc, object, "name");
    errdefer mem_utils.free(alloc, name);
    var arguments_json = try parseRequiredDurableBytes(alloc, object, "arguments_json");
    errdefer mem_utils.free(alloc, arguments_json);
    const argument_integrity = try types.ToolArgumentIntegrity.classifyFunctionInput(alloc, arguments_json);
    if (argument_integrity == .malformed_json) {
        const safe_arguments = try alloc.dupe(u8, "{}");
        mem_utils.free(alloc, arguments_json);
        arguments_json = safe_arguments;
    }
    const provider_result = try parseOptionalDurableBytes(
        alloc,
        object.get("provider_result") orelse return error.InvalidSessionFormat,
    );
    errdefer if (provider_result) |result| mem_utils.free(alloc, result);
    const resolved = try resolveToolCallProvenance(object.get("provenance"), provider_result != null);
    return .{
        .id = id,
        .name = name,
        .arguments_json = arguments_json,
        .argument_integrity = argument_integrity,
        .provider_result = provider_result,
        .provenance = resolved.provenance,
        .provenance_known = resolved.known,
    };
}

fn parseOptionalToolCall(alloc: Allocator, value: std.json.Value) !?session.ToolCall {
    return switch (value) {
        .null => null,
        .object => blk: {
            var call = try parseToolCall(alloc, value);
            errdefer session.freeToolCall(alloc, call);
            try session.repairPersistedInterruptedToolArguments(alloc, &call, .schema_v3);
            break :blk call;
        },
        else => error.InvalidSessionFormat,
    };
}

fn parseToolResults(
    alloc: Allocator,
    value: std.json.Value,
    schema_version: u64,
    sources: ImageSources,
) ![]session.PersistedToolResult {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const results = try alloc.alloc(session.PersistedToolResult, value.array.items.len);
    errdefer mem_utils.free(alloc, results);
    var parsed_count: usize = 0;
    errdefer for (results[0..parsed_count]) |result| {
        mem_utils.free(alloc, result.tool_call_id);
        mem_utils.free(alloc, result.tool_name);
        mem_utils.free(alloc, result.output);
        types.freeToolImages(alloc, result.tool_images);
        if (result.tool_image_handle) |handle| mem_utils.free(alloc, handle);
        if (result.output_handle) |handle| mem_utils.free(alloc, handle);
        if (result.preview) |preview| mem_utils.free(alloc, preview);
        types.freePermissionFeedback(alloc, result.permission_feedback);
        if (result.committed_file_presentation) |presentation| {
            types.freeCommittedFilePresentation(alloc, presentation);
        }
        if (result.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
    };
    for (value.array.items, 0..) |result_value, i| {
        results[i] = try parseToolResultWith(alloc, result_value, schema_version, sources);
        parsed_count += 1;
    }
    return results;
}

fn parseToolResultWith(
    alloc: Allocator,
    value: std.json.Value,
    schema_version: u64,
    sources: ImageSources,
) !session.PersistedToolResult {
    const v1_keys = &.{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
    };
    const v2_keys = &.{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
        "permission_feedback",
    };
    const v2_extended_keys = &.{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
        "permission_feedback",
        "committed_file_presentation",
    };
    const v3_keys = &.{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
        "permission_feedback",
        "committed_file_presentation",
        "command_output_replay",
        "command_process_presentation",
    };
    const v4_keys = &[_][]const u8{
        "tool_call_id",
        "tool_name",
        "status",
        "output",
        "output_handle",
        "preview",
        "output_bytes",
        "stored_output_bytes",
        "truncated",
        "provider_native",
        "created_at_ms",
        "permission_feedback",
        "committed_file_presentation",
        "command_output_replay",
        "command_process_presentation",
        "terminal_action_presentation",
    };
    const result_shape: ExactVariantObject = switch (schema_version) {
        1 => .{ .object = try exactObject(value, v1_keys), .extended = false },
        2 => try exactVariantObject(value, v2_keys, v2_extended_keys),
        3 => .{ .object = try exactObject(value, v3_keys), .extended = true },
        4, 5, 6, 7 => .{ .object = try exactObject(value, v4_keys), .extended = true },
        8, 9 => .{ .object = if (value == .object and value.object.contains("tool_images"))
            try exactObject(value, &(v4_keys.* ++ [_][]const u8{"tool_images"}))
        else if (value == .object and value.object.contains("tool_image_handle"))
            try exactObject(value, &(v4_keys.* ++ [_][]const u8{"tool_image_handle"}))
        else
            try exactObject(value, v4_keys), .extended = true },
        // Versions 11 (D93), 12 (D94), 13 (D103), 14 (D106), and 15 (D93)
        // changed only the execution's keys; track the writer's upper bound so
        // newer versions cannot drift past the tool-result decoder.
        10...current_execution_schema_version => blk: {
            const keys = v4_keys.* ++ [_][]const u8{"review_feedback"};
            break :blk .{ .object = if (value == .object and value.object.contains("tool_images"))
                try exactObject(value, &(keys ++ [_][]const u8{"tool_images"}))
            else if (value == .object and value.object.contains("tool_image_handle"))
                try exactObject(value, &(keys ++ [_][]const u8{"tool_image_handle"}))
            else
                try exactObject(value, &keys), .extended = true };
        },
        else => return error.InvalidSessionFormat,
    };
    const object = result_shape.object;
    const status = std.meta.stringToEnum(
        session.PersistedToolStatus,
        try requireString(object, "status"),
    ) orelse return error.InvalidSessionFormat;
    const provider_native = try requireBool(object, "provider_native");
    const review_feedback = if (schema_version >= 10) try requireBool(object, "review_feedback") else false;
    if (review_feedback and (status != .failure or provider_native)) return error.InvalidSessionFormat;
    var text = try parseToolResultText(alloc, object, schema_version);
    errdefer text.deinit(alloc);
    var presentations = try parseToolResultPresentations(
        alloc,
        object,
        schema_version,
        result_shape.extended,
    );
    errdefer presentations.deinit(alloc);
    var images = try parseToolResultImages(alloc, object, &text.output, sources);
    errdefer images.deinit(alloc);
    return .{
        .tool_images = images.items,
        .tool_image_handle = images.handle,
        .tool_call_id = text.tool_call_id,
        .tool_name = text.tool_name,
        .status = status,
        .output = text.output,
        .output_handle = text.output_handle,
        .preview = text.preview,
        .output_bytes = try requireUsize(object, "output_bytes"),
        .stored_output_bytes = try requireUsize(object, "stored_output_bytes"),
        .truncated = try requireBool(object, "truncated"),
        .provider_native = provider_native,
        .review_feedback = review_feedback,
        .created_at_ms = try requireI64(object, "created_at_ms"),
        .permission_feedback = text.permission_feedback,
        .committed_file_presentation = presentations.committed_file,
        .command_output_replay = presentations.command_output_replay,
        .command_process_presentation = presentations.command_process,
        .terminal_action_presentation = presentations.terminal_action,
    };
}

const ParsedToolResultText = struct {
    tool_call_id: []u8,
    tool_name: []u8,
    output: []u8,
    output_handle: ?[]u8,
    preview: ?[]u8,
    permission_feedback: [][]u8,

    fn deinit(self: *ParsedToolResultText, alloc: Allocator) void {
        types.freePermissionFeedback(alloc, self.permission_feedback);
        if (self.preview) |preview| mem_utils.free(alloc, preview);
        if (self.output_handle) |handle| mem_utils.free(alloc, handle);
        mem_utils.free(alloc, self.output);
        mem_utils.free(alloc, self.tool_name);
        mem_utils.free(alloc, self.tool_call_id);
        self.* = undefined;
    }
};

fn parseToolResultText(
    alloc: Allocator,
    object: std.json.ObjectMap,
    schema_version: u64,
) !ParsedToolResultText {
    const tool_call_id = try parseRequiredDurableBytes(alloc, object, "tool_call_id");
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try parseRequiredDurableBytes(alloc, object, "tool_name");
    errdefer mem_utils.free(alloc, tool_name);
    const output = try parseRequiredDurableBytes(alloc, object, "output");
    errdefer mem_utils.free(alloc, output);
    const output_handle = try parseOptionalDurableBytes(
        alloc,
        object.get("output_handle") orelse return error.InvalidSessionFormat,
    );
    errdefer if (output_handle) |owned| mem_utils.free(alloc, owned);
    const preview = try parseOptionalDurableBytes(
        alloc,
        object.get("preview") orelse return error.InvalidSessionFormat,
    );
    errdefer if (preview) |owned| mem_utils.free(alloc, owned);
    const permission_feedback: [][]u8 = if (schema_version == 1)
        &.{}
    else
        try parseDurableBytesArray(
            alloc,
            object.get("permission_feedback") orelse return error.InvalidSessionFormat,
        );
    return .{
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .output = output,
        .output_handle = output_handle,
        .preview = preview,
        .permission_feedback = permission_feedback,
    };
}

const ParsedToolResultPresentations = struct {
    committed_file: ?types.CommittedFilePresentation,
    command_output_replay: ?types.CommandOutputReplay,
    command_process: ?types.CommandProcessPresentation,
    terminal_action: ?types.TerminalActionPresentation,

    fn deinit(self: *ParsedToolResultPresentations, alloc: Allocator) void {
        if (self.command_output_replay) |replay| {
            types.freeCommandOutputReplay(alloc, replay);
        }
        if (self.committed_file) |presentation| {
            types.freeCommittedFilePresentation(alloc, presentation);
        }
        self.* = undefined;
    }
};

fn parseToolResultPresentations(
    alloc: Allocator,
    object: std.json.ObjectMap,
    schema_version: u64,
    extended: bool,
) !ParsedToolResultPresentations {
    const committed_file = if (extended)
        try parseOptionalCommittedFilePresentation(
            alloc,
            object.get("committed_file_presentation") orelse return error.InvalidSessionFormat,
        )
    else
        null;
    errdefer if (committed_file) |presentation| {
        types.freeCommittedFilePresentation(alloc, presentation);
    };
    const command_output_replay = if (schema_version >= 3)
        try parseOptionalCommandOutputReplay(
            alloc,
            object.get("command_output_replay") orelse return error.InvalidSessionFormat,
        )
    else
        null;
    errdefer if (command_output_replay) |replay| {
        types.freeCommandOutputReplay(alloc, replay);
    };
    return .{
        .committed_file = committed_file,
        .command_output_replay = command_output_replay,
        .command_process = if (schema_version >= 3)
            try parseOptionalCommandProcessPresentation(
                object.get("command_process_presentation") orelse return error.InvalidSessionFormat,
            )
        else
            null,
        .terminal_action = if (schema_version >= 4)
            try parseOptionalTerminalActionPresentation(
                object.get("terminal_action_presentation") orelse return error.InvalidSessionFormat,
            )
        else
            null,
    };
}

/// Writes typed image blocks with persistence-owned source_ref spelling.
pub fn writePersistedToolImages(writer: *std.Io.Writer, images: []const types.ToolImage) !void {
    return writeToolImagesTo(writer, images, false);
}

/// `writePersistedToolImages`, but with `naming`, an image the host stored is
/// written as its name (`inline_ref`) and decoded size instead of its bytes.
/// An image the session dropped is written as its name alone either way.
/// Writes a tool result's `images` as a list: with `naming`, each the host
/// stored by its name, and every other with its bytes; one the session
/// dropped by its name alone. `parseToolImages` reads it back.
pub fn writeToolImages(writer: *std.Io.Writer, images: []const types.ToolImage, naming: bool) !void {
    return writeToolImagesTo(writer, images, naming);
}

fn writeToolImagesTo(writer: *std.Io.Writer, images: []const types.ToolImage, naming: bool) !void {
    try writer.writeByte('[');
    for (images, 0..) |image, index| {
        if (index > 0) try writer.writeByte(',');
        if (image.source_ref) |source_ref| {
            if (!image_data.validSourceRef(source_ref)) return error.InvalidSourceRef;
        } else if (image.data.len == 0 and image.name == null) return error.InvalidImage;
        try writer.writeAll("{\"type\":\"image\",\"mimeType\":");
        try writeJsonString(writer, image.mime_type);
        if (image.droppedFromSession()) {
            try writer.writeAll(",\"inline_ref\":");
            try writeJsonString(writer, &image.name.?);
            try writer.writeAll(",\"dropped\":true");
        } else if (naming and image.name != null) {
            const size = @import("../shared/base64_decode.zig").standard.calcSizeForSlice(image.data) catch return error.InvalidImage;
            try writer.writeAll(",\"inline_ref\":");
            try writeJsonString(writer, &image.name.?);
            try writer.print(",\"inline_size\":{d}", .{size});
        } else {
            try writer.writeAll(",\"data\":");
            try writeJsonString(writer, image.data);
        }
        if (image.source_ref) |source_ref| {
            try writer.writeAll(",\"source_ref\":");
            try writeJsonString(writer, source_ref);
        }
        try writer.writeByte('}');
    }
    try writer.writeByte(']');
}

/// Caller owns the images. Only field spelling is adapted; shared image
/// admission retains its byte, count, media-type, and source-ref checks.
pub fn parsePersistedToolImages(alloc: Allocator, content: []const std.json.Value) ![]types.ToolImage {
    if (content.len > image_data.max_tool_images) return error.ImageLimitExceeded;
    var has_source_ref = false;
    for (content) |item| {
        if (item != .object) return error.InvalidImage;
        if (item.object.contains("sourceRef")) return error.InvalidSourceRef;
        if (item.object.get("source_ref")) |value| {
            if (value != .string or !image_data.validSourceRef(value.string)) return error.InvalidSourceRef;
            has_source_ref = true;
        }
    }
    if (!has_source_ref) return image_data.parseToolImages(alloc, content);

    var normalized: [image_data.max_tool_images]std.json.Value = undefined;
    var initialized: usize = 0;
    defer for (normalized[0..initialized]) |*item| item.object.deinit(alloc);
    for (content, 0..) |item, index| {
        var object = try item.object.clone(alloc);
        errdefer object.deinit(alloc);
        if (object.get("source_ref")) |value| {
            try object.put(alloc, "sourceRef", value);
            _ = object.swapRemove("source_ref");
        }
        normalized[index] = .{ .object = object };
        initialized += 1;
    }
    return image_data.parseToolImages(alloc, normalized[0..initialized]);
}

/// `parsePersistedToolImages`, but an image written by name (`inline_ref`)
/// reads its bytes from the host's staged copy in `sources.names`. One the
/// session dropped, or one an open has yet to stage, parses with its name and
/// without bytes; the open's `missing` tells the two apart. Caller owns the
/// images.
/// Reads a list `writeToolImages` wrote. Caller owns the images. A name
/// `sources.names` has no bytes for reads as an image without bytes, and the
/// resolver records it as missing.
pub fn parseToolImages(alloc: Allocator, content: []const std.json.Value, sources: ImageSources) ![]types.ToolImage {
    return parseToolImagesWith(alloc, content, sources);
}

fn parseToolImagesWith(alloc: Allocator, content: []const std.json.Value, sources: ImageSources) ![]types.ToolImage {
    for (content) |item| {
        if (item == .object and item.object.contains("inline_ref")) break;
    } else return parsePersistedToolImages(alloc, content);
    if (content.len > image_data.max_tool_images) return error.ImageLimitExceeded;
    var images: std.ArrayList(types.ToolImage) = .empty;
    defer {
        for (images.items) |image| freeToolImage(alloc, image);
        images.deinit(alloc);
    }
    for (content) |item| {
        if (item != .object) return error.InvalidImage;
        if (!item.object.contains("inline_ref")) {
            // An image written inline keeps its own admission; an unsupported
            // one parses as none, which the caller notes.
            const inline_images = try parsePersistedToolImages(alloc, &[_]std.json.Value{item});
            images.ensureUnusedCapacity(alloc, inline_images.len) catch |err| {
                types.freeToolImages(alloc, inline_images);
                return err;
            };
            images.appendSliceAssumeCapacity(inline_images);
            alloc.free(inline_images);
            continue;
        }
        const image = try parseNamedToolImage(alloc, item.object, sources);
        images.append(alloc, image) catch |err| {
            freeToolImage(alloc, image);
            return err;
        };
    }
    return images.toOwnedSlice(alloc);
}

fn parseNamedToolImage(alloc: Allocator, object: std.json.ObjectMap, sources: ImageSources) !types.ToolImage {
    var keys = object.iterator();
    while (keys.next()) |entry| {
        for ([_][]const u8{ "type", "mimeType", "inline_ref", "inline_size", "dropped", "source_ref" }) |known| {
            if (std.mem.eql(u8, entry.key_ptr.*, known)) break;
        } else return error.InvalidSessionFormat;
    }
    if (!std.mem.eql(u8, try requireString(object, "type"), "image")) return error.InvalidSessionFormat;
    const mime_type = try requireString(object, "mimeType");
    if (!image_data.supportedMediaType(mime_type)) return error.InvalidSessionFormat;
    const name = imageName(try requireString(object, "inline_ref")) orelse return error.InvalidSessionFormat;
    const source_ref: ?[]const u8 = if (object.get("source_ref")) |value| ref: {
        if (value != .string or !image_data.validSourceRef(value.string)) return error.InvalidSourceRef;
        break :ref value.string;
    } else null;
    if (object.get("dropped")) |value| {
        if (value != .bool or !value.bool or object.contains("inline_size")) return error.InvalidSessionFormat;
        return ownedToolImage(alloc, try alloc.dupe(u8, ""), mime_type, source_ref, name);
    }
    const resolver = sources.names orelse return error.InvalidSessionFormat;
    const size = try requireUsize(object, "inline_size");
    if (size == 0 or size > image_data.max_encoded_image_bytes) return error.InvalidSessionFormat;
    const resolved = try resolver.resolve(alloc, name, size);
    const bytes = resolved orelse return ownedToolImage(alloc, try alloc.dupe(u8, ""), mime_type, source_ref, name);
    defer alloc.free(bytes);
    if (bytes.len != size) return error.InvalidSessionFormat;
    const encoded = try alloc.alloc(u8, std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').calcSize(bytes.len));
    _ = std.base64.Base64Encoder.init(std.base64.standard_alphabet_chars, '=').encode(encoded, bytes);
    // The same admission as an image written inline.
    image_data.validateImage(alloc, encoded, mime_type) catch |err| {
        alloc.free(encoded);
        return err;
    };
    return ownedToolImage(alloc, encoded, mime_type, source_ref, name);
}

/// A tool image owning `data`, which it takes, and copies of the rest.
fn ownedToolImage(alloc: Allocator, data: []u8, mime_type: []const u8, source_ref: ?[]const u8, name: ImageName) Allocator.Error!types.ToolImage {
    errdefer alloc.free(data);
    const owned_type = try alloc.dupe(u8, mime_type);
    errdefer alloc.free(owned_type);
    return .{
        .data = data,
        .mime_type = owned_type,
        .source_ref = if (source_ref) |value| try alloc.dupe(u8, value) else null,
        .name = name,
    };
}

fn freeToolImage(alloc: Allocator, image: types.ToolImage) void {
    alloc.free(image.data);
    alloc.free(image.mime_type);
    if (image.source_ref) |source_ref| alloc.free(source_ref);
}

const ParsedToolResultImages = struct {
    handle: ?[]u8,
    items: []types.ToolImage,

    fn deinit(self: *ParsedToolResultImages, alloc: Allocator) void {
        types.freeToolImages(alloc, self.items);
        if (self.handle) |handle| mem_utils.free(alloc, handle);
        self.* = undefined;
    }
};

fn parseToolResultImages(
    alloc: Allocator,
    object: std.json.ObjectMap,
    output: *[]u8,
    sources: ImageSources,
) !ParsedToolResultImages {
    const handle = if (object.get("tool_image_handle")) |value|
        try parseOptionalDurableBytes(alloc, value)
    else
        null;
    errdefer if (handle) |owned| mem_utils.free(alloc, owned);
    const items = if (object.get("tool_images")) |images| items: {
        if (images != .array) return error.InvalidSessionFormat;
        const parsed = parseToolImagesWith(alloc, images.array.items, sources) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            // A named image that cannot be read is a format error, not an
            // image to leave out: the record says the store holds it.
            if (err == error.InvalidSourceRef or err == error.InvalidSessionFormat) return error.InvalidSessionFormat;
            const notice = try alloc.print(
                "{s}\n[Saved tool image unavailable: {s}]",
                .{ output.*, @errorName(err) },
            );
            mem_utils.free(alloc, output.*);
            output.* = notice;
            break :items try alloc.alloc(types.ToolImage, 0);
        };
        if (parsed.len != images.array.items.len) {
            types.freeToolImages(alloc, parsed);
            const notice = try alloc.print(
                "{s}\n[Saved tool image unavailable: unsupported content]",
                .{output.*},
            );
            mem_utils.free(alloc, output.*);
            output.* = notice;
            break :items try alloc.alloc(types.ToolImage, 0);
        }
        break :items parsed;
    } else try alloc.alloc(types.ToolImage, 0);
    return .{ .handle = handle, .items = items };
}

fn parseOptionalCommandOutputReplay(
    alloc: Allocator,
    value: std.json.Value,
) !?types.CommandOutputReplay {
    if (value == .null) return null;
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidSessionFormat,
    };
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "unavailable")) {
        _ = try exactObject(value, &.{"kind"});
        return .unavailable;
    }
    if (!std.mem.eql(u8, kind, "available")) return error.InvalidSessionFormat;
    const exact = try exactObject(value, &.{ "kind", "handle", "framed_bytes" });
    const handle = try parseRequiredDurableBytes(alloc, exact, "handle");
    errdefer alloc.free(handle);
    return .{ .available = .{
        .handle = handle,
        .framed_bytes = try requireUsize(exact, "framed_bytes"),
    } };
}

fn parseOptionalCommandProcessPresentation(
    value: std.json.Value,
) !?types.CommandProcessPresentation {
    if (value == .null) return null;
    const object = try exactObject(value, &.{ "kind", "value" });
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "exit_code")) {
        return .{ .exit_code = try requireI64(object, "value") };
    }
    if (std.mem.eql(u8, kind, "signal")) {
        const signal = try requireU64(object, "value");
        return .{ .signal = std.math.cast(u32, signal) orelse
            return error.InvalidSessionFormat };
    }
    if (std.mem.eql(u8, kind, "timed_out")) {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        return .timed_out;
    }
    if (std.mem.eql(u8, kind, "output_capture_failed")) {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        return .output_capture_failed;
    }
    return error.InvalidSessionFormat;
}

fn parseOptionalTerminalActionPresentation(
    value: std.json.Value,
) !?types.TerminalActionPresentation {
    if (value == .null) return null;
    const object = switch (value) {
        .object => |object| object,
        else => return error.InvalidSessionFormat,
    };
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "returned")) {
        _ = try exactObject(value, &.{ "kind", "outcome" });
        return .{ .returned = try parseTerminalReturnPresentation(
            object.get("outcome") orelse return error.InvalidSessionFormat,
        ) };
    }
    if (std.mem.eql(u8, kind, "failed")) {
        _ = try exactObject(value, &.{ "kind", "code" });
        const code = std.meta.stringToEnum(
            types.TerminalFailurePresentation,
            try requireString(object, "code"),
        ) orelse return error.InvalidSessionFormat;
        return .{ .failed = code };
    }
    return error.InvalidSessionFormat;
}

fn parseTerminalReturnPresentation(
    value: std.json.Value,
) !types.TerminalReturnPresentation {
    const object = try exactObject(value, &.{ "kind", "value" });
    const kind = try requireString(object, "kind");
    if (std.mem.eql(u8, kind, "started") or
        std.mem.eql(u8, kind, "condition_met") or
        std.mem.eql(u8, kind, "safety_ceiling") or
        std.mem.eql(u8, kind, "cancelled"))
    {
        if (object.get("value").? != .null) return error.InvalidSessionFormat;
        if (std.mem.eql(u8, kind, "started")) return .started;
        if (std.mem.eql(u8, kind, "condition_met")) return .condition_met;
        if (std.mem.eql(u8, kind, "safety_ceiling")) return .safety_ceiling;
        return .cancelled;
    }
    if (std.mem.eql(u8, kind, "exited")) {
        return .{ .exited = std.math.cast(i32, try requireI64(object, "value")) orelse
            return error.InvalidSessionFormat };
    }
    if (std.mem.eql(u8, kind, "signal")) {
        return .{ .signal = std.math.cast(u32, try requireU64(object, "value")) orelse
            return error.InvalidSessionFormat };
    }
    return error.InvalidSessionFormat;
}

fn parseOptionalCommittedFilePresentation(
    alloc: Allocator,
    value: std.json.Value,
) !?types.CommittedFilePresentation {
    return switch (value) {
        .null => null,
        .object => try parseCommittedFilePresentation(alloc, value),
        else => error.InvalidSessionFormat,
    };
}

fn parseCommittedFilePresentation(
    alloc: Allocator,
    value: std.json.Value,
) !types.CommittedFilePresentation {
    const presentation_legacy_keys = [_][]const u8{
        "path",
        "kind",
        "lines",
        "additions",
        "deletions",
        "truncated",
        "previous_content",
        "after_content",
        "lifecycle_id",
    };
    // A handle came with externalized snapshots, and rows came after them.
    const object = try exactObjectWithOptionalKeys(
        value,
        &presentation_legacy_keys,
        &.{ "content_handle", "review_lines" },
    );
    const path = try parseRequiredDurableBytes(alloc, object, "path");
    errdefer mem_utils.free(alloc, path);
    const lines = try parseCommittedFilePresentationLines(
        alloc,
        object.get("lines") orelse return error.InvalidSessionFormat,
    );
    errdefer freeCommittedFilePresentationLines(alloc, lines);
    const previous_content = try parseOptionalDurableBytes(
        alloc,
        object.get("previous_content") orelse return error.InvalidSessionFormat,
    );
    errdefer if (previous_content) |content| mem_utils.free(alloc, content);
    const after_content = try parseOptionalDurableBytes(
        alloc,
        object.get("after_content") orelse return error.InvalidSessionFormat,
    );
    errdefer if (after_content) |content| mem_utils.free(alloc, content);
    const lifecycle_id = try parseOptionalToolLifecycleId(
        alloc,
        object.get("lifecycle_id") orelse return error.InvalidSessionFormat,
    );
    errdefer if (lifecycle_id) |id| mem_utils.free(alloc, id.call_id);
    // Older records predate externalized diff snapshots and carry no key.
    const content_handle = if (object.get("content_handle")) |handle_value|
        try parseOptionalDurableBytes(alloc, handle_value)
    else
        null;
    errdefer if (content_handle) |handle| mem_utils.free(alloc, handle);
    const review_lines = if (object.get("review_lines")) |rows_value| switch (rows_value) {
        .null => null,
        else => try parseCommittedFilePresentationLines(alloc, rows_value),
    } else null;
    errdefer if (review_lines) |rows| freeCommittedFilePresentationLines(alloc, rows);
    const presentation = types.CommittedFilePresentation{
        .path = path,
        .kind = std.meta.stringToEnum(
            types.CommittedFilePresentationKind,
            try requireString(object, "kind"),
        ) orelse return error.InvalidSessionFormat,
        .lines = lines,
        .additions = try requireUsize(object, "additions"),
        .deletions = try requireUsize(object, "deletions"),
        .truncated = try requireBool(object, "truncated"),
        .previous_content = previous_content,
        .after_content = after_content,
        .lifecycle_id = lifecycle_id,
        .content_handle = content_handle,
        .review_lines = review_lines,
    };
    if (!types.committedFilePresentationContentSourceValid(presentation)) {
        return error.InvalidSessionFormat;
    }
    return presentation;
}

fn parseCommittedFilePresentationLines(
    alloc: Allocator,
    value: std.json.Value,
) ![]types.CommittedFilePresentationLine {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const lines = try alloc.alloc(types.CommittedFilePresentationLine, value.array.items.len);
    var parsed_count: usize = 0;
    errdefer {
        for (lines[0..parsed_count]) |line| mem_utils.free(alloc, @constCast(line.text));
        mem_utils.free(alloc, lines);
    }
    for (value.array.items, 0..) |line_value, index| {
        const object = try exactObject(line_value, &.{ "kind", "old_line", "new_line", "text" });
        const text = try parseRequiredDurableBytes(alloc, object, "text");
        errdefer mem_utils.free(alloc, text);
        lines[index] = .{
            .kind = std.meta.stringToEnum(
                types.CommittedFilePresentationLineKind,
                try requireString(object, "kind"),
            ) orelse return error.InvalidSessionFormat,
            .old_line = try parseOptionalU32(object.get("old_line") orelse return error.InvalidSessionFormat),
            .new_line = try parseOptionalU32(object.get("new_line") orelse return error.InvalidSessionFormat),
            .text = text,
        };
        parsed_count += 1;
    }
    return lines;
}

fn freeCommittedFilePresentationLines(
    alloc: Allocator,
    lines: []const types.CommittedFilePresentationLine,
) void {
    for (lines) |line| mem_utils.free(alloc, @constCast(line.text));
    if (lines.len > 0) mem_utils.free(alloc, @constCast(lines));
}

fn parseOptionalToolLifecycleId(
    alloc: Allocator,
    value: std.json.Value,
) !?types.ToolLifecycleId {
    return switch (value) {
        .null => null,
        .object => {
            const object = try exactObject(value, &.{ "turn_id", "call_id" });
            const call_id = try parseRequiredDurableBytes(alloc, object, "call_id");
            errdefer mem_utils.free(alloc, call_id);
            return .{
                .turn_id = try requireU64(object, "turn_id"),
                .call_id = call_id,
            };
        },
        else => error.InvalidSessionFormat,
    };
}

fn parseFiles(alloc: Allocator, value: std.json.Value) ![]session.FileEvidence {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const files = try alloc.alloc(session.FileEvidence, value.array.items.len);
    errdefer mem_utils.free(alloc, files);
    var parsed_count: usize = 0;
    errdefer for (files[0..parsed_count]) |file| {
        mem_utils.free(alloc, file.path);
        if (file.new_path) |new_path| mem_utils.free(alloc, new_path);
        mem_utils.free(alloc, file.tool_call_id);
        mem_utils.free(alloc, file.tool_name);
    };
    for (value.array.items, 0..) |file_value, i| {
        files[i] = try parseFile(alloc, file_value);
        parsed_count += 1;
    }
    return files;
}

fn parseFile(alloc: Allocator, value: std.json.Value) !session.FileEvidence {
    const object = try exactObject(value, &.{
        "path",
        "new_path",
        "tool_call_id",
        "tool_name",
        "action",
        "status",
        "model_view_covers_full_file",
        "stale",
    });
    const path = try parseRequiredDurableBytes(alloc, object, "path");
    errdefer mem_utils.free(alloc, path);
    const new_path = try parseOptionalDurableBytes(
        alloc,
        object.get("new_path") orelse return error.InvalidSessionFormat,
    );
    errdefer if (new_path) |owned| mem_utils.free(alloc, owned);
    const tool_call_id = try parseRequiredDurableBytes(alloc, object, "tool_call_id");
    errdefer mem_utils.free(alloc, tool_call_id);
    const tool_name = try parseRequiredDurableBytes(alloc, object, "tool_name");
    errdefer mem_utils.free(alloc, tool_name);
    return .{
        .path = path,
        .new_path = new_path,
        .tool_call_id = tool_call_id,
        .tool_name = tool_name,
        .action = std.meta.stringToEnum(
            session.FileEvidenceAction,
            try requireString(object, "action"),
        ) orelse return error.InvalidSessionFormat,
        .status = std.meta.stringToEnum(
            session.PersistedToolStatus,
            try requireString(object, "status"),
        ) orelse return error.InvalidSessionFormat,
        .model_view_covers_full_file = try requireBool(object, "model_view_covers_full_file"),
        .stale = try requireBool(object, "stale"),
    };
}

fn parseDurableBytesArray(alloc: Allocator, value: std.json.Value) ![][]u8 {
    if (value != .array) return error.InvalidSessionFormat;
    if (value.array.items.len == 0) return &.{};
    const items = try alloc.alloc([]u8, value.array.items.len);
    errdefer alloc.free(items);
    var parsed_count: usize = 0;
    errdefer for (items[0..parsed_count]) |item| alloc.free(item);
    for (value.array.items, 0..) |item, i| {
        items[i] = try parseDurableBytes(alloc, item);
        parsed_count += 1;
    }
    return items;
}

noinline fn parseRequiredDurableBytes(alloc: Allocator, object: std.json.ObjectMap, key: []const u8) ![]u8 {
    return parseDurableBytes(alloc, object.get(key) orelse return error.InvalidSessionFormat);
}

noinline fn parseOptionalDurableBytes(alloc: Allocator, value: std.json.Value) !?[]u8 {
    return switch (value) {
        .null => null,
        .string, .object => try parseDurableBytes(alloc, value),
        else => error.InvalidSessionFormat,
    };
}

fn parseOptionalIdentifier(value: std.json.Value) !?[16]u8 {
    return switch (value) {
        .null => null,
        .string => |hex| try parseHexIdentifier(hex),
        else => error.InvalidSessionFormat,
    };
}

fn parseHexIdentifier(hex: []const u8) ![16]u8 {
    if (hex.len != 32) return error.InvalidSessionFormat;
    var result: [16]u8 = undefined;
    _ = std.fmt.hexToBytes(&result, hex) catch return error.InvalidSessionFormat;
    const canonical = std.fmt.bytesToHex(result, .lower);
    if (!std.mem.eql(u8, &canonical, hex)) return error.InvalidSessionFormat;
    return result;
}

noinline fn writeOptionalDurableBytes(writer: *std.Io.Writer, value: ?[]const u8) !void {
    if (value) |bytes| {
        try writeDurableBytes(writer, bytes);
    } else {
        try writer.writeAll("null");
    }
}

fn writeOptionalU32(writer: *std.Io.Writer, value: ?u32) !void {
    if (value) |number| {
        try writer.print("{d}", .{number});
    } else {
        try writer.writeAll("null");
    }
}

noinline fn writeJsonString(writer: *std.Io.Writer, bytes: []const u8) !void {
    try text_utils.writeJsonCompact(bytes, writer);
}

noinline fn validateSessionId(value: []const u8) !void {
    if (value.len == 0 or value.len > 255 or
        std.mem.eql(u8, value, ".") or std.mem.eql(u8, value, ".."))
    {
        return error.InvalidDurableField;
    }
    for (value) |byte| {
        if (!std.ascii.isAlphanumeric(byte) and byte != '.' and byte != '_' and byte != '-') {
            return error.InvalidDurableField;
        }
    }
}

fn validateWorkspaceRoot(value: []const u8) !void {
    if (value.len == 0 or value.len > std.Io.Dir.max_path_bytes or
        !std.unicode.utf8ValidateSlice(value) or !std.Io.Dir.path.isAbsolute(value))
    {
        return error.InvalidDurableField;
    }
}

fn validateModel(value: []const u8) !void {
    if (value.len == 0 or value.len > durable_model.max_bytes or !std.unicode.utf8ValidateSlice(value)) {
        return error.InvalidDurableField;
    }
    if (std.ascii.isWhitespace(value[0]) or std.ascii.isWhitespace(value[value.len - 1])) {
        return error.InvalidDurableField;
    }
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidDurableField;
}

fn validateConversationLanguage(language: session.ConversationLanguage) !void {
    try validateConversationLanguageBytes(language.view());
}

fn validateConversationLanguageBytes(value: []const u8) !void {
    if (value.len == 0 or value.len > session.ConversationLanguage.max_len or
        !std.unicode.utf8ValidateSlice(value) or
        !std.mem.eql(u8, value, std.mem.trim(u8, value, " \t\r\n")))
    {
        return error.InvalidDurableField;
    }
    for (value) |byte| if (std.ascii.isControl(byte)) return error.InvalidDurableField;
}

fn dupeHistory(alloc: Allocator, history: []const session.HistoryTurn) ![]session.HistoryTurn {
    if (history.len == 0) return &.{};
    const copy = try alloc.alloc(session.HistoryTurn, history.len);
    errdefer alloc.free(copy);
    var copied: usize = 0;
    errdefer for (copy[0..copied]) |turn| session.freeHistoryTurn(alloc, turn);
    for (history, 0..) |turn, i| {
        copy[i] = try session.dupeHistoryTurn(alloc, turn);
        copied += 1;
    }
    return copy;
}

fn expectKey(reader: *std.json.Reader, alloc: Allocator, expected: []const u8) !void {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 64);
    defer freeToken(alloc, token);
    const actual = switch (token) {
        .string => |value| value,
        .allocated_string => |value| value,
        else => return error.InvalidSessionFormat,
    };
    if (!std.mem.eql(u8, actual, expected)) return error.InvalidSessionFormat;
}

pub fn readStringOwned(reader: *std.json.Reader, alloc: Allocator, max_len: usize) ![]u8 {
    const token = try reader.nextAllocMax(alloc, .alloc_always, max_len);
    return switch (token) {
        .allocated_string => |value| value,
        .string => |value| try alloc.dupe(u8, value),
        else => {
            freeToken(alloc, token);
            return error.InvalidSessionFormat;
        },
    };
}

pub fn readI64(reader: *std.json.Reader, alloc: Allocator) !i64 {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 32);
    defer freeToken(alloc, token);
    const raw = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return error.InvalidSessionFormat,
    };
    return std.fmt.parseInt(i64, raw, 10) catch error.InvalidSessionFormat;
}

pub fn readU64(reader: *std.json.Reader, alloc: Allocator) !u64 {
    const token = try reader.nextAllocMax(alloc, .alloc_if_needed, 32);
    defer freeToken(alloc, token);
    const raw = switch (token) {
        .number => |value| value,
        .allocated_number => |value| value,
        else => return error.InvalidSessionFormat,
    };
    return std.fmt.parseUnsigned(u64, raw, 10) catch error.InvalidSessionFormat;
}

fn readBool(reader: *std.json.Reader) !bool {
    return switch (try reader.next()) {
        .true => true,
        .false => false,
        else => error.InvalidSessionFormat,
    };
}

pub fn freeToken(alloc: Allocator, token: std.json.Token) void {
    switch (token) {
        .allocated_number => |value| alloc.free(value),
        .allocated_string => |value| alloc.free(value),
        else => {},
    }
}

pub fn expectToken(actual: std.json.Token, comptime expected: std.meta.Tag(std.json.Token)) !void {
    if (std.meta.activeTag(actual) != expected) return error.InvalidSessionFormat;
}

noinline fn requireObject(value: std.json.Value) !std.json.ObjectMap {
    if (value != .object) return error.InvalidSessionFormat;
    return value.object;
}

/// Accepts an object that has every `required` key, any subset of the
/// `optional` keys, and no other key.
fn exactObjectWithOptionalKeys(
    value: std.json.Value,
    required: []const []const u8,
    optional: []const []const u8,
) !std.json.ObjectMap {
    const object = try requireObject(value);
    for (required) |key| {
        if (!object.contains(key)) return error.InvalidSessionFormat;
    }
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        const key = entry.key_ptr.*;
        const known = for (required) |candidate| {
            if (std.mem.eql(u8, key, candidate)) break true;
        } else for (optional) |candidate| {
            if (std.mem.eql(u8, key, candidate)) break true;
        } else false;
        if (!known) return error.InvalidSessionFormat;
    }
    return object;
}

pub fn exactObject(value: std.json.Value, keys: []const []const u8) !std.json.ObjectMap {
    const object = try requireObject(value);
    if (object.count() != keys.len) return error.InvalidSessionFormat;
    var iterator = object.iterator();
    while (iterator.next()) |entry| {
        var known = false;
        for (keys) |key| {
            if (std.mem.eql(u8, entry.key_ptr.*, key)) {
                known = true;
                break;
            }
        }
        if (!known) return error.InvalidSessionFormat;
    }
    return object;
}

fn exactInterruptedHistoryObject(
    value: std.json.Value,
    has_execution: bool,
    has_presentation: bool,
    has_terminal_reason: bool,
    has_cancellation_origin: bool,
    has_steering_handoff: bool,
) !std.json.ObjectMap {
    var keys: [10][]const u8 = undefined;
    keys[0] = "kind";
    keys[1] = "user";
    keys[2] = "assistant";
    keys[3] = "tool_call";
    keys[4] = "completed_tool_names";
    var len: usize = 5;
    if (has_execution) {
        keys[len] = "execution";
        len += 1;
    }
    if (has_presentation) {
        keys[len] = "cancelled_command";
        len += 1;
    }
    if (has_terminal_reason) {
        keys[len] = "terminal_reason";
        len += 1;
    }
    if (has_steering_handoff) {
        keys[len] = "steering_handoff";
        len += 1;
    }
    if (has_cancellation_origin) {
        keys[len] = "cancellation_origin";
        len += 1;
    }
    return exactObject(value, keys[0..len]);
}

fn parseInterruptedTerminalReason(
    object: std.json.ObjectMap,
    key: []const u8,
) !types.InterruptedTerminalReason {
    const raw = try requireString(object, key);
    if (std.mem.eql(u8, raw, "cancelled")) return .cancelled;
    if (std.mem.eql(u8, raw, "failed")) return .failed;
    return error.InvalidSessionFormat;
}

const ExactVariantObject = struct {
    object: std.json.ObjectMap,
    extended: bool,
};

fn exactVariantObject(
    value: std.json.Value,
    legacy_keys: []const []const u8,
    extended_keys: []const []const u8,
) !ExactVariantObject {
    const object = try requireObject(value);
    if (object.count() == legacy_keys.len) {
        return .{
            .object = try exactObject(value, legacy_keys),
            .extended = false,
        };
    }
    if (object.count() == extended_keys.len) {
        return .{
            .object = try exactObject(value, extended_keys),
            .extended = true,
        };
    }
    return error.InvalidSessionFormat;
}

fn requireString(object: std.json.ObjectMap, key: []const u8) ![]const u8 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    if (value != .string) return error.InvalidSessionFormat;
    return value.string;
}

fn requireBool(object: std.json.ObjectMap, key: []const u8) !bool {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    if (value != .bool) return error.InvalidSessionFormat;
    return value.bool;
}

fn requireI64(object: std.json.ObjectMap, key: []const u8) !i64 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    return switch (value) {
        .integer => |number| number,
        .number_string => |raw| std.fmt.parseInt(i64, raw, 10) catch error.InvalidSessionFormat,
        else => error.InvalidSessionFormat,
    };
}

fn requireU64(object: std.json.ObjectMap, key: []const u8) !u64 {
    const value = object.get(key) orelse return error.InvalidSessionFormat;
    return switch (value) {
        .integer => |number| if (number >= 0) @intCast(number) else error.InvalidSessionFormat,
        .number_string => |raw| std.fmt.parseUnsigned(u64, raw, 10) catch error.InvalidSessionFormat,
        else => error.InvalidSessionFormat,
    };
}

noinline fn requireUsize(object: std.json.ObjectMap, key: []const u8) !usize {
    const number = try requireU64(object, key);
    if (number > std.math.maxInt(usize)) return error.InvalidSessionFormat;
    return @intCast(number);
}

fn parseOptionalU32(value: std.json.Value) !?u32 {
    const number: u64 = switch (value) {
        .null => return null,
        .integer => |integer| if (integer >= 0) @intCast(integer) else return error.InvalidSessionFormat,
        .number_string => |raw| std.fmt.parseUnsigned(u64, raw, 10) catch return error.InvalidSessionFormat,
        else => return error.InvalidSessionFormat,
    };
    if (number > std.math.maxInt(u32)) return error.InvalidSessionFormat;
    return @intCast(number);
}

test "durable byte fields use canonical string or padded base64 representation" {
    const alloc = std.testing.allocator;

    var utf8_out: std.Io.Writer.Allocating = .init(alloc);
    defer utf8_out.deinit();
    try writeDurableBytes(&utf8_out.writer, "hello\nworld");
    try std.testing.expectEqualStrings("\"hello\\nworld\"", utf8_out.written());

    const invalid = [_]u8{ 0xff, 0x00 };
    var binary_out: std.Io.Writer.Allocating = .init(alloc);
    defer binary_out.deinit();
    try writeDurableBytes(&binary_out.writer, &invalid);
    try std.testing.expectEqualStrings("{\"encoding\":\"base64\",\"data\":\"/wA=\"}", binary_out.written());

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, binary_out.written(), .{});
    defer parsed.deinit();
    const decoded = try parseDurableBytes(alloc, parsed.value);
    defer alloc.free(decoded);
    try std.testing.expectEqualSlices(u8, &invalid, decoded);

    const invalid_values = [_][]const u8{
        "{\"encoding\":\"base64\",\"data\":\"/wA\"}",
        "{\"encoding\":\"base64\",\"data\":\"***=\"}",
        "{\"encoding\":\"base64\",\"data\":\"aGk=\"}",
        "{\"data\":\"/wA=\",\"encoding\":\"base64\"}",
        "{\"encoding\":\"base64\",\"data\":\"/wA=\",\"extra\":true}",
    };
    for (invalid_values) |json_text| {
        var bad = try std.json.parseFromSlice(std.json.Value, alloc, json_text, .{});
        defer bad.deinit();
        try std.testing.expectError(error.InvalidDurableBytes, parseDurableBytes(alloc, bad.value));
    }
}

test "durable tool image validation preserves the session format error contract" {
    const alloc = std.testing.allocator;
    const invalid_images = [_]types.ToolImage{
        .{ .data = @constCast(""), .mime_type = @constCast("image/png"), .source_ref = @constCast("bad\nref") },
        .{ .data = @constCast(""), .mime_type = @constCast("image/png") },
    };
    for (invalid_images) |image| {
        var images = [_]types.ToolImage{image};
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, writeExecutionToolResult(&out.writer, .{
            .tool_call_id = @constCast("call"),
            .tool_name = @constCast("host_image"),
            .status = .success,
            .output = @constCast(""),
            .output_bytes = 0,
            .stored_output_bytes = 0,
            .truncated = false,
            .provider_native = false,
            .created_at_ms = 0,
            .tool_images = &images,
        }, .durable, false));
    }
}

test "durable state round trips live history while discarding legacy authority" {
    const alloc = std.testing.allocator;
    const invalid_a = [_]u8{ 'a', 0xff };
    const invalid_b = [_]u8{ 0xfe, 'b', 0x00 };
    const invalid_c = [_]u8{ 'c', 0xf8 };
    const exact_arguments = " \n{\"number\":1e+02}\t";
    var images = [_]session.ImageAttachment{.{
        .id = 7,
        .path = @constCast(invalid_a[0..]),
        .media_type = @constCast(invalid_b[0..]),
        .snapshot_path = @constCast(invalid_c[0..]),
        .snapshot_sha256 = @constCast(invalid_a[0..]),
    }};
    var tool_calls = [_]session.ToolCall{.{
        .id = invalid_a[0..],
        .name = invalid_b[0..],
        .arguments_json = @constCast(exact_arguments),
        .provider_result = invalid_a[0..],
    }};
    var tool_results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast(invalid_a[0..]),
        .tool_name = @constCast(invalid_b[0..]),
        .status = .failure,
        .output = @constCast(invalid_c[0..]),
        .output_handle = @constCast(invalid_a[0..]),
        .preview = @constCast(invalid_b[0..]),
        .output_bytes = 99,
        .stored_output_bytes = 42,
        .truncated = true,
        .provider_native = true,
        .created_at_ms = 123,
    }};
    var tool_steps = [_]session.ToolExecutionStep{.{
        .assistant = @constCast(invalid_c[0..]),
        .tool_calls = tool_calls[0..],
        .tool_results = tool_results[0..],
    }};
    var files = [_]session.FileEvidence{.{
        .path = @constCast(invalid_a[0..]),
        .new_path = @constCast(invalid_b[0..]),
        .tool_call_id = @constCast(invalid_c[0..]),
        .tool_name = @constCast(invalid_a[0..]),
        .action = .rename,
        .status = .failure,
        .model_view_covers_full_file = true,
        .stale = true,
    }};
    var completed_tool_names = [_][]u8{
        @constCast(invalid_a[0..]),
        @constCast(invalid_b[0..]),
    };
    const history = [_]session.HistoryTurn{
        .{ .assistant = .{
            .user = .{
                .text = @constCast(invalid_a[0..]),
                .images = images[0..],
                .work_id = @constCast("work-assistant"),
            },
            .assistant = @constCast(invalid_b[0..]),
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .assistant = .{
            .user = .{
                .text = @constCast(invalid_b[0..]),
                .work_id = @constCast("work-background"),
            },
            .assistant = @constCast(invalid_a[0..]),
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .interrupted = .{
            .user = .{
                .text = @constCast(invalid_c[0..]),
                .work_id = @constCast("work-interrupted"),
            },
            .assistant = @constCast(invalid_a[0..]),
            .tool_call = tool_calls[0],
            .completed_tool_names = completed_tool_names[0..],
            .execution = .{
                .tool_steps = tool_steps[0..],
                .files = files[0..],
            },
        } },
        .{ .compacted_summary = .{
            .summary = @constCast(invalid_b[0..]),
            .removed_turn_count = 3,
            .compaction_count = 2,
        } },
    };
    const state = DurableSessionState{
        .id = @constCast("1700000000000-42-session"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 100,
        .updated_at_ms = 90,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = types.ReasoningEffort.literal("future-tier"),
            .fast_mode = true,
        },
        .history = @constCast(history[0..]),
        .context_history_start = 3,
        .total_input_tokens = 1234,
        .total_output_tokens = 567,
        .last_subagent_work_id = @constCast("work-17"),
        .subagent_child = true,
    };

    var first: std.Io.Writer.Allocating = .init(alloc);
    defer first.deinit();
    try encodeState(state, &first.writer);
    try std.testing.expect(first.written().len > 0);
    try std.testing.expect(first.written()[first.written().len - 1] != '\n');

    var second: std.Io.Writer.Allocating = .init(alloc);
    defer second.deinit();
    try encodeState(state, &second.writer);
    try std.testing.expectEqualStrings(first.written(), second.written());

    var source = std.Io.Reader.fixed(first.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try expectStateEqual(state, decoded);
}

test "durable state repairs duplicate-key execution and interrupted tool arguments" {
    const alloc = std.testing.allocator;
    const duplicate_arguments = "{\"depth\":1,\"depth\":2}";

    var calls = [_]session.ToolCall{.{
        .id = "call_bad",
        .name = "read_file",
        .arguments_json = duplicate_arguments,
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_bad"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("stale success"),
        .output_bytes = 13,
        .stored_output_bytes = 13,
        .truncated = false,
        .provider_native = false,
        .created_at_ms = 1,
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const history = [_]session.HistoryTurn{
        .{ .assistant = .{
            .user = .{ .text = @constCast("inspect") },
            .assistant = @constCast("failed"),
            .execution = .{ .tool_steps = steps[0..] },
        } },
        .{ .interrupted = .{
            .user = .{ .text = @constCast("continue") },
            .tool_call = .{
                .id = "call_interrupted",
                .name = "glob_files",
                .arguments_json = duplicate_arguments,
            },
        } },
    };
    const state = DurableSessionState{
        .id = @constCast("session-1"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = @constCast(history[0..]),
        .total_input_tokens = 3,
        .total_output_tokens = 4,
    };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);

    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);

    const decoded_step = decoded.history[0].assistant.execution.tool_steps[0];
    try std.testing.expectEqualStrings("{}", decoded_step.tool_calls[0].arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, decoded_step.tool_calls[0].argument_integrity);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, decoded_step.tool_results[0].status);
    try std.testing.expect(std.mem.find(u8, decoded_step.tool_results[0].output, "tool_execution_failed") != null);
    try std.testing.expect(std.mem.find(u8, decoded_step.tool_results[0].output, duplicate_arguments) == null);

    const interrupted = decoded.history[1].interrupted.tool_call.?;
    try std.testing.expectEqualStrings("{}", interrupted.arguments_json);
    try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, interrupted.argument_integrity);
}

test "non-object saved function inputs are repaired without changing recorded outcomes" {
    const alloc = std.testing.allocator;
    for ([_][]const u8{ "[]", "42", "null", "true", "\"text\"" }) |arguments| {
        for ([_]session.PersistedToolStatus{ .success, .failure }) |status| {
            for (0..3) |native_kind| {
                var calls = [_]session.ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = arguments }};
                calls[0].provider_result = if (native_kind == 1) "provider result" else null;
                var results = [_]session.PersistedToolResult{persistedResultForTest("call", "read_file")};
                results[0].status = status;
                results[0].provider_native = native_kind == 2;
                results[0].output_handle = @constCast("retained-handle");
                results[0].preview = @constCast("retained-preview");
                var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
                const turn: session.HistoryTurn = .{ .assistant = .{
                    .user = .{ .text = @constCast("read") },
                    .assistant = @constCast("done"),
                    .execution = .{ .tool_steps = &steps },
                } };
                var encoded: std.Io.Writer.Allocating = .init(alloc);
                defer encoded.deinit();
                try writeHistoryTurn(&encoded.writer, turn);
                var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
                defer parsed.deinit();
                const decoded = try parseHistoryTurn(alloc, parsed.value);
                defer session.freeHistoryTurn(alloc, decoded);
                const step = decoded.assistant.execution.tool_steps[0];
                try std.testing.expectEqualStrings(if (native_kind == 0) "{}" else arguments, step.tool_calls[0].arguments_json);
                try std.testing.expectEqual(if (native_kind == 0) types.ToolExecutionProvenance.fx_local else .provider_executed, step.tool_calls[0].provenance);
                try std.testing.expectEqual(types.ToolArgumentIntegrity.valid, step.tool_calls[0].argument_integrity);
                try std.testing.expectEqual(status, step.tool_results[0].status);
                try std.testing.expectEqualStrings("stale", step.tool_results[0].output);
                try std.testing.expectEqualStrings("retained-handle", step.tool_results[0].output_handle.?);
                try std.testing.expectEqualStrings("retained-preview", step.tool_results[0].preview.?);
                try std.testing.expectEqualStrings(arguments, calls[0].arguments_json);
                try session.repairPersistedToolArguments(alloc, step.tool_calls, step.tool_results, .schema_v3);
                try std.testing.expectEqualStrings(if (native_kind == 0) "{}" else arguments, step.tool_calls[0].arguments_json);
                if (native_kind == 0 and status == .failure and std.mem.eql(u8, arguments, "[]")) {
                    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkNonObjectHistoryAllocationFailures, .{parsed.value});
                }
            }
        }
    }
}

fn checkNonObjectHistoryAllocationFailures(alloc: Allocator, value: std.json.Value) !void {
    const decoded = try parseHistoryTurn(alloc, value);
    defer session.freeHistoryTurn(alloc, decoded);
    try std.testing.expectEqualStrings("{}", decoded.assistant.execution.tool_steps[0].tool_calls[0].arguments_json);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, decoded.assistant.execution.tool_steps[0].tool_results[0].status);
}

test "non-object interrupted inputs repair locally and preserve provider-owned records" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |native| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeExecutionToolCall(&out.writer, .{
            .id = "interrupted",
            .name = "read_file",
            .arguments_json = "[]",
            .provider_result = if (native) "provider result" else null,
        }, .durable);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        const repaired = (try parseOptionalToolCall(alloc, parsed.value)).?;
        defer session.freeToolCall(alloc, repaired);
        try std.testing.expectEqualStrings(if (native) "[]" else "{}", repaired.arguments_json);
        if (!native) try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, checkNonObjectInterruptedAllocationFailures, .{parsed.value});
    }
}

fn checkNonObjectInterruptedAllocationFailures(alloc: Allocator, value: std.json.Value) !void {
    const call = (try parseOptionalToolCall(alloc, value)).?;
    defer session.freeToolCall(alloc, call);
    try std.testing.expectEqualStrings("{}", call.arguments_json);
}

test "current history decode rejects ambiguous malformed tool result pairings" {
    var duplicate_calls = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var one_result = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "read_file")};
    try expectMalformedPairRejected(duplicate_calls[0..], one_result[0..]);

    var missing_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var no_results = [_]session.PersistedToolResult{};
    try expectMalformedPairRejected(missing_call[0..], no_results[0..]);

    var multiple_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var multiple_results = [_]session.PersistedToolResult{
        persistedResultForTest("call_bad", "read_file"),
        persistedResultForTest("call_bad", "read_file"),
    };
    try expectMalformedPairRejected(multiple_call[0..], multiple_results[0..]);

    var mismatched_call = [_]session.ToolCall{
        .{ .id = "call_bad", .name = "read_file", .arguments_json = "{]" },
    };
    var mismatched_result = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "glob_files")};
    try expectMalformedPairRejected(mismatched_call[0..], mismatched_result[0..]);
}

test "current history duplicate-key repair preserves allocation failures" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkCurrentToolArgumentRepairAllocationFailures,
        .{},
    );
}

test "legacy durable state defaults context history start to zero" {
    const alloc = std.testing.allocator;
    const legacy =
        "{\"id\":\"legacy\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\"," ++
        "\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\"," ++
        "\"preferences\":{\"model\":\"model\",\"effort\":\"auto\",\"fast_mode\":false}," ++
        "\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    var source = std.Io.Reader.fixed(legacy);
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), decoded.context_history_start);

    const invalid =
        "{\"id\":\"invalid\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\"," ++
        "\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\"," ++
        "\"preferences\":{\"model\":\"model\",\"effort\":\"auto\",\"fast_mode\":false}," ++
        "\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":1}";
    var invalid_source = std.Io.Reader.fixed(invalid);
    try std.testing.expectError(
        error.InvalidDurableField,
        decodeState(alloc, &invalid_source, .{}),
    );
}

test "per-turn work provenance is strict and ordinary state omits it" {
    const alloc = std.testing.allocator;
    const ordinary =
        "{\"id\":\"session\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[]},\"assistant\":\"world\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    var ordinary_source = std.Io.Reader.fixed(ordinary);
    var state = try decodeState(alloc, &ordinary_source, .{});
    defer state.deinit(alloc);
    try std.testing.expect(state.history[0].assistant.user.work_id == null);

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "work_id") == null);

    const invalid = [_][]const u8{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":\"\"},\"assistant\":\"world\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":null},\"assistant\":\"world\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"hello\",\"images\":[],\"work_id\":\"bad\\u0000id\"},\"assistant\":\"world\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(
            error.InvalidSessionFormat,
            parseHistoryTurn(alloc, parsed.value),
        );
    }

    var too_long: [session.max_work_id_bytes + 1]u8 = undefined;
    @memset(&too_long, 'x');
    state.history[0].assistant.user.work_id = &too_long;
    try std.testing.expectError(error.InvalidDurableField, validateState(state));
    state.history[0].assistant.user.work_id = null;
}

test "durable session IDs accept safe opaque basenames" {
    const valid_ids = [_][]const u8{
        "session.v3",
        ".hidden-session",
        "session..branch",
    };
    for (valid_ids) |id| try validateSessionId(id);

    var max_id: [255]u8 = undefined;
    @memset(&max_id, 'a');
    try validateSessionId(&max_id);

    const state = DurableSessionState{
        .id = max_id[0..],
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("model"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);

    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(std.testing.allocator, &source, .{});
    defer decoded.deinit(std.testing.allocator);
    try std.testing.expectEqualSlices(u8, &max_id, decoded.id);
}

test "durable session IDs reject unsafe basenames" {
    const invalid_ids = [_][]const u8{
        "",
        ".",
        "..",
        "path/session",
        "path\\session",
        "session:name",
        "session name",
    };
    for (invalid_ids) |id| {
        try std.testing.expectError(error.InvalidDurableField, validateSessionId(id));
    }

    const unsupported = [_]u8{ 0xff, 'a' };
    try std.testing.expectError(error.InvalidDurableField, validateSessionId(&unsupported));

    var too_long: [256]u8 = undefined;
    @memset(&too_long, 'a');
    try std.testing.expectError(error.InvalidDurableField, validateSessionId(&too_long));
}

test "session metadata reads its text only from JSON strings" {
    const alloc = std.testing.allocator;
    const saved = "{\"schema_version\":4,\"id\":\"s1\",\"origin_workspace_root\":\"/o\",\"workspace_root\":\"/w\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"provider\":\"gateway\",\"model\":\"m\",\"effort\":\"high\",\"fast_mode\":false,\"title\":\"t\",\"subagent_child\":false}";
    var parsed = try decodeSessionMetadata(alloc, saved);
    try std.testing.expectEqualStrings("/w", parsed.value.workspace_root);
    parsed.deinit();
    // Each text as an array of its UTF-8 bytes, which no JSON writer saves.
    for ([_][2][]const u8{
        .{ "\"s1\"", "[115,49]" },
        .{ "\"/o\"", "[47,111]" },
        .{ "\"/w\"", "[47,119]" },
        .{ "\"en\"", "[101,110]" },
        .{ "\"m\"", "[109]" },
        .{ "\"high\"", "[104,105,103,104]" },
        .{ "\"t\"", "[116]" },
    }) |swap| {
        const bytes = try std.mem.replaceOwned(u8, alloc, saved, swap[0], swap[1]);
        defer alloc.free(bytes);
        try std.testing.expectError(error.InvalidSessionMetadata, decodeSessionMetadata(alloc, bytes));
    }
}

test "durable state rejects invalid metadata fields before returning" {
    const alloc = std.testing.allocator;
    const invalid_documents = [_][]const u8{
        "{\"id\":\"../bad\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        "{\"id\":\"good\",\"origin_workspace_root\":\"relative\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\" en \",\"preferences\":{\"model\":\"m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"m\",\"effort\":\"not valid\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        "{\"id\":\"good\",\"origin_workspace_root\":\"/tmp/a\",\"workspace_root\":\"/tmp/a\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\" m\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
    };

    for (invalid_documents) |document| {
        var source = std.Io.Reader.fixed(document);
        try std.testing.expectError(error.InvalidDurableField, decodeState(alloc, &source, .{}));
    }
}

test "review feedback survives durable execution memory round trip" {
    const alloc = std.testing.allocator;
    for ([_]bool{ false, true }) |review_feedback| {
        var calls = [_]session.ToolCall{.{
            .id = "call-review",
            .name = "shell",
            .arguments_json = "{}",
        }};
        var results = [_]session.PersistedToolResult{.{
            .tool_call_id = @constCast("call-review"),
            .tool_name = @constCast("shell"),
            .status = .failure,
            .output = @constCast("Security review held this action."),
            .output_bytes = "Security review held this action.".len,
            .stored_output_bytes = "Security review held this action.".len,
            .review_feedback = review_feedback,
        }};
        var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeExecutionMemoryJson(&encoded.writer, .{ .tool_steps = &steps }, .durable);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseExecutionMemoryWith(alloc, parsed.value, .{});
        defer session.freeExecutionMemory(alloc, decoded);
        const result = decoded.tool_steps[0].tool_results[0];
        try std.testing.expectEqual(review_feedback, result.review_feedback);
        try std.testing.expectEqualStrings("Security review held this action.", result.output);
        try std.testing.expectEqual(session.PersistedToolStatus.failure, result.status);
    }
}

test "review feedback durable codec rejects invalid provenance and unknown fields" {
    const alloc = std.testing.allocator;
    var result = persistedResultForTest("call-review", "shell");
    result.status = .failure;
    result.review_feedback = true;
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeExecutionToolResult(&encoded.writer, result, .durable, false);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const cases = [_]struct { status: []const u8, provider_native: bool, marker: std.json.Value }{
        .{ .status = "success", .provider_native = false, .marker = .{ .bool = true } },
        .{ .status = "failure", .provider_native = true, .marker = .{ .bool = true } },
        .{ .status = "failure", .provider_native = false, .marker = .null },
        .{ .status = "failure", .provider_native = false, .marker = .{ .integer = 1 } },
        .{ .status = "failure", .provider_native = false, .marker = .{ .string = "true" } },
    };
    for (cases) |case| {
        parsed.value.object.getPtr("status").?.* = .{ .string = case.status };
        parsed.value.object.getPtr("provider_native").?.* = .{ .bool = case.provider_native };
        parsed.value.object.getPtr("review_feedback").?.* = case.marker;
        try std.testing.expectError(error.InvalidSessionFormat, parseToolResultWith(alloc, parsed.value, 10, .{}));
    }
    parsed.value.object.getPtr("status").?.* = .{ .string = "failure" };
    parsed.value.object.getPtr("review_feedback").?.* = .{ .bool = true };
    try parsed.value.object.put(parsed.arena.allocator(), "unknown_feedback", .{ .bool = true });
    try std.testing.expectError(error.InvalidSessionFormat, parseToolResultWith(alloc, parsed.value, 10, .{}));
    for ([_]bool{ false, true }) |native| {
        var invalid = result;
        invalid.status = if (native) .failure else .success;
        invalid.provider_native = native;
        try std.testing.expectError(
            error.InvalidSessionFormat,
            writeExecutionToolResult(&encoded.writer, invalid, .durable, false),
        );
    }
}

test "review feedback defaults old durable results without inspecting output" {
    const alloc = std.testing.allocator;
    var result = persistedResultForTest("call-review", "shell");
    result.status = .failure;
    result.output = @constCast("Security review held this action.");
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeExecutionToolResult(&encoded.writer, result, .durable, false);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expect(parsed.value.object.swapRemove("review_feedback"));
    for ([_]u64{ 8, 9 }) |version| {
        const decoded = try parseToolResultWith(alloc, parsed.value, version, .{});
        defer {
            alloc.free(decoded.tool_call_id);
            alloc.free(decoded.tool_name);
            alloc.free(decoded.output);
            types.freeToolImages(alloc, decoded.tool_images);
        }
        try std.testing.expect(!decoded.review_feedback);
        try std.testing.expectEqualStrings("Security review held this action.", decoded.output);
    }
    try parsed.value.object.put(parsed.arena.allocator(), "review_feedback", .{ .bool = true });
    try std.testing.expectError(error.InvalidSessionFormat, parseToolResultWith(alloc, parsed.value, 9, .{}));
}

test "a provider replay keeps a 300 and a 1024 byte model ID through the history codec and refuses 1025" {
    const alloc = std.testing.allocator;
    const parts = "[{\"type\":\"reasoning\",\"text\":\"kept\"}]";
    inline for (.{ 300, 1024 }) |length| {
        const replay: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = text_utils.repeat("m", length) }, .parts_json = parts };
        const turn: session.HistoryTurn = .{ .assistant = .{
            .provider_replay = replay,
            .user = .{ .text = @constCast("say hello") },
            .assistant = @constCast("done"),
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        try std.testing.expectEqualStrings(replay.source.model, decoded.assistant.provider_replay.?.source.model);
    }
    const too_long: types.ProviderReplay = .{ .source = .{ .provider = .gateway, .model = text_utils.repeat("m", 1025) }, .parts_json = parts };
    const refused_turn: session.HistoryTurn = .{ .assistant = .{
        .provider_replay = too_long,
        .user = .{ .text = @constCast("say hello") },
        .assistant = @constCast("done"),
    } };
    var refused: std.Io.Writer.Allocating = .init(alloc);
    defer refused.deinit();
    try writeHistoryTurn(&refused.writer, refused_turn);
    var refused_parsed = try std.json.parseFromSlice(std.json.Value, alloc, refused.written(), .{});
    defer refused_parsed.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, refused_parsed.value));
}

test "execution memory codec preserves feedback and reads v1 results without it" {
    const alloc = std.testing.allocator;
    const provider_state = types.ProviderReplay{ .source = .{ .provider = .gateway, .model = "test" }, .parts_json = "[{\"type\":\"reasoning\",\"text\":\"kept\"}]" };
    var feedback = [_][]u8{@constCast("read it after writing")};
    const presentation_lines = [_]types.CommittedFilePresentationLine{
        .{ .kind = .addition, .new_line = 1, .text = "persisted line" },
        .{ .kind = .notice, .text = "… 118 lines omitted" },
    };
    var calls = [_]session.ToolCall{.{
        .id = @constCast("call_feedback"),
        .name = @constCast("write_file"),
        .arguments_json = @constCast("{\"path\":\"note.txt\"}"),
    }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_feedback"),
        .tool_name = @constCast("write_file"),
        .status = .success,
        .output = @constCast("wrote note.txt"),
        .tool_image_handle = @constCast("saved-tool-image"),
        .output_bytes = 15,
        .stored_output_bytes = 15,
        .permission_feedback = feedback[0..],
        .committed_file_presentation = .{
            .path = "note.txt",
            .kind = .added,
            .lines = presentation_lines[0..],
            .additions = 120,
            .deletions = 0,
            .truncated = true,
            .after_content = "persisted line\n",
            .lifecycle_id = .{
                .turn_id = 9,
                .call_id = "call_feedback",
            },
        },
        .command_output_replay = .{ .available = .{
            .handle = "fx-command-replay-private.bin",
            .framed_bytes = 321,
        } },
        .command_process_presentation = .{ .exit_code = 7 },
    }};
    var steps = [_]session.ToolExecutionStep{.{
        .provider_replay = provider_state,
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    var steering = [_]types.PersistedSteering{.{
        .text = @constCast("focus on persistence"),
        .assistant_prefix = @constCast("partial assistant"),
        .after_tool_step_count = 1,
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .provider_replay = provider_state,
        .user = .{ .text = @constCast("write a note") },
        .assistant = @constCast("done"),
        .execution = .{
            .tool_steps = steps[0..],
            .steering = steering[0..],
            .turn_summary = .{
                .started_at_ms = 100,
                .completed_at_ms = 250,
                .thinking_duration_ms = 40,
                .turn_duration_ms = 150,
                .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
            },
        },
    } };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"schema_version\":10") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"text\":\"focus on persistence\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"assistant_prefix\":\"partial assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"after_tool_step_count\":1") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"permission_feedback\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"committed_file_presentation\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"command_output_replay\"") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "fx-command-replay-private.bin") != null);

    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const decoded_result = decoded.assistant.execution.tool_steps[0].tool_results[0];
    try std.testing.expectEqualStrings(provider_state.parts_json, decoded.assistant.provider_replay.?.parts_json);
    try std.testing.expectEqualStrings(provider_state.parts_json, decoded.assistant.execution.tool_steps[0].provider_replay.?.parts_json);
    try std.testing.expectEqualStrings("saved-tool-image", decoded_result.tool_image_handle.?);
    try std.testing.expectEqual(
        turn.assistant.execution.turn_summary,
        decoded.assistant.execution.turn_summary,
    );
    try std.testing.expectEqual(@as(usize, 1), decoded.assistant.execution.steering.len);
    try std.testing.expectEqualStrings(
        "focus on persistence",
        decoded.assistant.execution.steering[0].text,
    );
    try std.testing.expectEqual(
        @as(usize, 1),
        decoded.assistant.execution.steering[0].after_tool_step_count,
    );
    try std.testing.expectEqualStrings(
        "partial assistant",
        decoded.assistant.execution.steering[0].assistant_prefix.?,
    );
    try std.testing.expectEqual(@as(usize, 1), decoded_result.permission_feedback.len);
    try std.testing.expectEqualStrings("read it after writing", decoded_result.permission_feedback[0]);
    const presentation = decoded_result.committed_file_presentation orelse return error.TestExpectedPresentation;
    try std.testing.expectEqualStrings("note.txt", presentation.path);
    try std.testing.expectEqual(types.CommittedFilePresentationKind.added, presentation.kind);
    try std.testing.expectEqual(@as(usize, 2), presentation.lines.len);
    try std.testing.expectEqual(types.CommittedFilePresentationLineKind.notice, presentation.lines[1].kind);
    try std.testing.expectEqualStrings("… 118 lines omitted", presentation.lines[1].text);
    try std.testing.expectEqual(@as(usize, 120), presentation.additions);
    try std.testing.expectEqualStrings("persisted line\n", presentation.after_content.?);
    try std.testing.expectEqual(@as(u64, 9), presentation.lifecycle_id.?.turn_id);
    try std.testing.expectEqualStrings("call_feedback", presentation.lifecycle_id.?.call_id);
    const replay = decoded_result.command_output_replay orelse return error.TestExpectedReplay;
    const descriptor = switch (replay) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings("fx-command-replay-private.bin", descriptor.handle);
    try std.testing.expectEqual(@as(usize, 321), descriptor.framed_bytes);
    try std.testing.expectEqual(
        types.CommandProcessPresentation{ .exit_code = 7 },
        decoded_result.command_process_presentation.?,
    );

    try std.testing.expect(parsed.value.object.swapRemove("provider_replay"));
    const legacy_execution = parsed.value.object.getPtr("execution").?;
    legacy_execution.object.getPtr("schema_version").?.* = .{ .integer = 8 };
    try std.testing.expect(legacy_execution.object.getPtr("tool_steps").?.array.items[0].object.swapRemove("provider_replay"));
    try std.testing.expect(legacy_execution.object.getPtr("tool_steps").?.array.items[0].object.getPtr("tool_results").?.array.items[0].object.swapRemove("review_feedback"));
    const v8_decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, v8_decoded);
    try std.testing.expect(v8_decoded.assistant.provider_replay == null);
    try std.testing.expect(v8_decoded.assistant.execution.tool_steps[0].provider_replay == null);
    try std.testing.expectEqualStrings("saved-tool-image", v8_decoded.assistant.execution.tool_steps[0].tool_results[0].tool_image_handle.?);

    const v1 =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"write a note\",\"images\":[]},\"assistant\":\"done\",\"execution\":{\"schema_version\":1,\"tool_steps\":[{\"assistant\":null,\"tool_calls\":[{\"id\":\"call_feedback\",\"name\":\"write_file\",\"arguments_json\":\"{\\\"path\\\":\\\"note.txt\\\"}\",\"provider_result\":null}],\"tool_results\":[{\"tool_call_id\":\"call_feedback\",\"tool_name\":\"write_file\",\"status\":\"success\",\"output\":\"wrote note.txt\",\"output_handle\":null,\"preview\":null,\"output_bytes\":15,\"stored_output_bytes\":15,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1}]}],\"files\":[]}}";
    var v1_parsed = try std.json.parseFromSlice(std.json.Value, alloc, v1, .{});
    defer v1_parsed.deinit();
    const v1_decoded = try parseHistoryTurn(alloc, v1_parsed.value);
    defer session.freeHistoryTurn(alloc, v1_decoded);
    try std.testing.expectEqual(
        @as(usize, 0),
        v1_decoded.assistant.execution.tool_steps[0].tool_results[0].permission_feedback.len,
    );
    try std.testing.expect(v1_decoded.assistant.execution.tool_steps[0].tool_results[0].command_output_replay == null);
    try std.testing.expect(v1_decoded.assistant.execution.tool_steps[0].tool_results[0].command_process_presentation == null);

    const v2 =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"write a note\",\"images\":[]},\"assistant\":\"done\",\"execution\":{\"schema_version\":2,\"tool_steps\":[{\"assistant\":null,\"tool_calls\":[{\"id\":\"call_feedback\",\"name\":\"write_file\",\"arguments_json\":\"{\\\"path\\\":\\\"note.txt\\\"}\",\"provider_result\":null}],\"tool_results\":[{\"tool_call_id\":\"call_feedback\",\"tool_name\":\"write_file\",\"status\":\"success\",\"output\":\"wrote note.txt\",\"output_handle\":null,\"preview\":null,\"output_bytes\":15,\"stored_output_bytes\":15,\"truncated\":false,\"provider_native\":false,\"created_at_ms\":1,\"permission_feedback\":[]}]}],\"files\":[]}}";
    var v2_parsed = try std.json.parseFromSlice(std.json.Value, alloc, v2, .{});
    defer v2_parsed.deinit();
    const v2_decoded = try parseHistoryTurn(alloc, v2_parsed.value);
    defer session.freeHistoryTurn(alloc, v2_decoded);
    try std.testing.expect(v2_decoded.assistant.execution.tool_steps[0].tool_results[0].committed_file_presentation == null);
    try std.testing.expect(v2_decoded.assistant.execution.tool_steps[0].tool_results[0].command_output_replay == null);
    try std.testing.expect(v2_decoded.assistant.execution.tool_steps[0].tool_results[0].command_process_presentation == null);

    const v5 =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"done\",\"execution\":{\"schema_version\":5,\"tool_steps\":[],\"files\":[],\"turn_summary\":null}}";
    var v5_parsed = try std.json.parseFromSlice(std.json.Value, alloc, v5, .{});
    defer v5_parsed.deinit();
    const v5_decoded = try parseHistoryTurn(alloc, v5_parsed.value);
    defer session.freeHistoryTurn(alloc, v5_decoded);
    try std.testing.expectEqual(@as(usize, 0), v5_decoded.assistant.execution.steering.len);

    const v6 =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"done\",\"execution\":{\"schema_version\":6,\"tool_steps\":[],\"files\":[],\"steering\":[\"legacy steer\"],\"turn_summary\":null}}";
    var v6_parsed = try std.json.parseFromSlice(std.json.Value, alloc, v6, .{});
    defer v6_parsed.deinit();
    const v6_decoded = try parseHistoryTurn(alloc, v6_parsed.value);
    defer session.freeHistoryTurn(alloc, v6_decoded);
    try std.testing.expectEqualStrings("legacy steer", v6_decoded.assistant.execution.steering[0].text);
    try std.testing.expectEqual(@as(usize, 0), v6_decoded.assistant.execution.steering[0].after_tool_step_count);

    const invalid_v7 =
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"done\",\"execution\":{\"schema_version\":7,\"tool_steps\":[],\"files\":[],\"steering\":[{\"text\":\"invalid\",\"assistant_prefix\":null,\"after_tool_step_count\":1}],\"turn_summary\":null}}";
    var invalid_v7_parsed = try std.json.parseFromSlice(std.json.Value, alloc, invalid_v7, .{});
    defer invalid_v7_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(alloc, invalid_v7_parsed.value),
    );
}

test "execution memory codec writes context notes only for a turn that has them and reads data without them (D93)" {
    const alloc = std.testing.allocator;
    var calls = [_]session.ToolCall{.{ .id = "call_note", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_note"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};
    var delivered = [_]types.ContextNoteSource{
        .{ .path = "/w/sub/AGENTS.md", .stamp = 0x1F_FFFF_FFFF_FFFF },
        .{ .path = "/w/gone/AGENTS.md", .stamp = 0 },
    };
    var notes = [_]types.PersistedContextNote{
        .{ .text = @constCast("rules at start"), .after_tool_step_count = 0 },
        .{ .text = @constCast("rules after the step"), .after_tool_step_count = 1, .sources = &delivered },
    };
    for ([_]bool{ false, true }) |with_notes| {
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{ .tool_steps = steps[0..], .context_notes = if (with_notes) notes[0..] else &.{} },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        try std.testing.expectEqual(with_notes, std.mem.find(u8, encoded.written(), "\"context_notes\"") != null);
        // Only an execution with notes moves to version 11.
        const version = if (with_notes) "\"schema_version\":11" else "\"schema_version\":10";
        if (std.mem.find(u8, encoded.written(), version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = parseHistoryTurn(alloc, parsed.value) catch |err| {
            std.debug.print("turn with_notes={} did not parse ({s}): {s}\n", .{ with_notes, @errorName(err), encoded.written() });
            return err;
        };
        defer session.freeHistoryTurn(alloc, decoded);
        const decoded_notes = decoded.assistant.execution.context_notes;
        try std.testing.expectEqual(@as(usize, if (with_notes) notes.len else 0), decoded_notes.len);
        for (decoded_notes, notes[0..decoded_notes.len]) |got, want| {
            try std.testing.expectEqualStrings(want.text, got.text);
            try std.testing.expectEqual(want.after_tool_step_count, got.after_tool_step_count);
            try std.testing.expectEqual(want.sources.len, got.sources.len);
            for (want.sources, got.sources) |want_source, got_source| {
                try std.testing.expectEqualStrings(want_source.path, got_source.path);
                try std.testing.expectEqual(want_source.stamp, got_source.stamp);
            }
        }
        // Presentation JSON never shows them.
        var shown: std.Io.Writer.Allocating = .init(alloc);
        defer shown.deinit();
        try writeExecutionMemoryJson(&shown.writer, turn.assistant.execution, .presentation);
        try std.testing.expect(std.mem.find(u8, shown.written(), "context_notes") == null);
    }

    // Data an fx without notes wrote parses; notes need version 11, and notes
    // past the turn's steps do not parse.
    for ([_]struct { json: []const u8, valid: bool }{
        .{ .json = "{\"schema_version\":10,\"tool_steps\":[],\"files\":[],\"steering\":[],\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":10,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"n\",\"after_tool_step_count\":0}],\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"n\",\"after_tool_step_count\":0,\"sources\":[{\"path\":\"/w/sub/AGENTS.md\",\"stamp\":7}]}],\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"n\",\"after_tool_step_count\":1,\"sources\":[]}],\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":6,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"turn_summary\":null}", .valid = false },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (!case.valid) {
            try std.testing.expectError(error.InvalidSessionFormat, parseExecutionMemoryWith(alloc, parsed.value, .{}));
            continue;
        }
        const execution = parseExecutionMemoryWith(alloc, parsed.value, .{}) catch |err| {
            std.debug.print("case did not parse ({s}): {s}\n", .{ @errorName(err), case.json });
            return err;
        };
        defer session.freeExecutionMemory(alloc, execution);
        try std.testing.expectEqual(@as(usize, @intFromBool(std.mem.find(u8, case.json, "context_notes") != null)), execution.context_notes.len);
    }
}

test "execution memory codec writes the runtime context only for the turn that captured it (D94)" {
    const alloc = std.testing.allocator;
    var captured = [_][]u8{ @constCast("<fx-turn-context>\ngit_branch: main\n</fx-turn-context>"), @constCast("Runtime context: permission mode is ask.") };
    var notes = [_]types.PersistedContextNote{.{ .text = @constCast("rules at start"), .after_tool_step_count = 0 }};
    const Case = struct { runtime: bool, notes: bool, version: []const u8 };
    for ([_]Case{
        .{ .runtime = false, .notes = false, .version = "\"schema_version\":10" },
        .{ .runtime = false, .notes = true, .version = "\"schema_version\":11" },
        .{ .runtime = true, .notes = false, .version = "\"schema_version\":12" },
        .{ .runtime = true, .notes = true, .version = "\"schema_version\":12" },
    }) |case| {
        // A turn without tool calls still records what it captured.
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{
                .context_notes = if (case.notes) notes[0..] else &.{},
                .runtime_context = if (case.runtime) captured[0..] else null,
            },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        try std.testing.expectEqual(case.runtime, std.mem.find(u8, encoded.written(), "\"runtime_context\"") != null);
        if (std.mem.find(u8, encoded.written(), case.version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const execution = decoded.assistant.execution;
        try std.testing.expectEqual(@as(usize, if (case.notes) 1 else 0), execution.context_notes.len);
        if (case.runtime) {
            try std.testing.expectEqual(captured.len, execution.runtime_context.?.len);
            for (captured, execution.runtime_context.?) |want, got| try std.testing.expectEqualStrings(want, got);
        } else {
            try std.testing.expect(execution.runtime_context == null);
        }
        var shown: std.Io.Writer.Allocating = .init(alloc);
        defer shown.deinit();
        try writeExecutionMemoryJson(&shown.writer, turn.assistant.execution, .presentation);
        try std.testing.expect(std.mem.find(u8, shown.written(), "runtime_context") == null);
    }

    // Only version 12 names it, always with the notes, and never empty.
    for ([_]struct { json: []const u8, valid: bool }{
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\",\"b\"],\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[],\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[1],\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"runtime_context\":[\"a\"],\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"turn_summary\":null}", .valid = false },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (!case.valid) {
            try std.testing.expectError(error.InvalidSessionFormat, parseExecutionMemoryWith(alloc, parsed.value, .{}));
            continue;
        }
        const execution = try parseExecutionMemoryWith(alloc, parsed.value, .{});
        defer session.freeExecutionMemory(alloc, execution);
        try std.testing.expectEqual(@as(usize, 2), execution.runtime_context.?.len);
        try std.testing.expectEqualStrings("b", execution.runtime_context.?[1]);
    }
}

test "execution memory codec writes the toolbox menu and noted hash only for a turn that has them (D103)" {
    const alloc = std.testing.allocator;
    var calls = [_]session.ToolCall{.{ .id = "call_menu", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]session.PersistedToolResult{.{
        .tool_call_id = @constCast("call_menu"),
        .tool_name = @constCast("read_file"),
        .status = .success,
        .output = @constCast("ok"),
        .output_bytes = 2,
        .stored_output_bytes = 2,
    }};
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = calls[0..], .tool_results = results[0..] }};
    var captured = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    var notes = [_]types.PersistedContextNote{.{ .text = @constCast("toolbox change"), .after_tool_step_count = 0 }};
    // A hash past an i64, which JSON readers keep only as digits.
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("lead\n- review\n- fixture"), .entries_hash = std.math.maxInt(u64) };
    const noted: types.ToolboxNoted = .{ .entries_hash = 7, .compaction_count = 2 };
    const Case = struct { menu: bool, noted: bool, runtime: bool, notes: bool, version: []const u8 };
    for ([_]Case{
        .{ .menu = false, .noted = false, .runtime = false, .notes = false, .version = "\"schema_version\":10" },
        .{ .menu = false, .noted = false, .runtime = true, .notes = true, .version = "\"schema_version\":12" },
        .{ .menu = true, .noted = false, .runtime = false, .notes = false, .version = "\"schema_version\":13" },
        .{ .menu = false, .noted = true, .runtime = false, .notes = true, .version = "\"schema_version\":13" },
        .{ .menu = true, .noted = true, .runtime = true, .notes = true, .version = "\"schema_version\":13" },
    }) |case| {
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{
                .tool_steps = steps[0..],
                .context_notes = if (case.notes) notes[0..] else &.{},
                .runtime_context = if (case.runtime) captured[0..] else null,
                .toolbox_menu = if (case.menu) menu else null,
                .toolbox_noted = if (case.noted) noted else null,
            },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        if (std.mem.find(u8, encoded.written(), case.version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        try std.testing.expectEqual(case.menu or case.noted, std.mem.find(u8, encoded.written(), "\"toolbox_menu\"") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = parseHistoryTurn(alloc, parsed.value) catch |err| {
            std.debug.print("case did not parse ({s}): {s}\n", .{ @errorName(err), encoded.written() });
            return err;
        };
        defer session.freeHistoryTurn(alloc, decoded);
        const execution = decoded.assistant.execution;
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqual(@as(usize, @intFromBool(case.notes)), execution.context_notes.len);
        try std.testing.expectEqual(case.runtime, execution.runtime_context != null);
        if (case.menu) {
            try std.testing.expectEqualStrings(menu.text, execution.toolbox_menu.?.text);
            try std.testing.expectEqual(menu.entries_hash, execution.toolbox_menu.?.entries_hash);
        } else {
            try std.testing.expect(execution.toolbox_menu == null);
        }
        try std.testing.expectEqual(if (case.noted) noted else null, execution.toolbox_noted);
        // fx's own state for the model, never shown.
        var shown: std.Io.Writer.Allocating = .init(alloc);
        defer shown.deinit();
        try writeExecutionMemoryJson(&shown.writer, turn.assistant.execution, .presentation);
        try std.testing.expect(std.mem.find(u8, shown.written(), "toolbox") == null);
    }

    // Only version 13 names them, always both, each whole; older versions
    // still read.
    for ([_]struct { json: []const u8, rejected: ?anyerror = null }{
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":{\"text\":\"m\",\"entries_hash\":5},\"toolbox_noted\":null,\"turn_summary\":null}" },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"toolbox_menu\":null,\"toolbox_noted\":{\"entries_hash\":5,\"compaction_count\":0},\"turn_summary\":null}" },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":{\"text\":\"m\",\"entries_hash\":5},\"turn_summary\":null}", .rejected = error.InvalidSessionFormat },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":{\"text\":\"m\"},\"toolbox_noted\":null,\"turn_summary\":null}", .rejected = error.InvalidSessionFormat },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":{\"text\":1,\"entries_hash\":5},\"toolbox_noted\":null,\"turn_summary\":null}", .rejected = error.InvalidDurableBytes },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":{\"entries_hash\":-1,\"compaction_count\":0},\"turn_summary\":null}", .rejected = error.InvalidSessionFormat },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[],\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_summary\":null}", .rejected = error.InvalidSessionFormat },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_summary\":null}", .rejected = error.InvalidSessionFormat },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"turn_summary\":null}" },
        .{ .json = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"turn_summary\":null}" },
        .{ .json = "{\"schema_version\":10,\"tool_steps\":[],\"files\":[],\"steering\":[],\"turn_summary\":null}" },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (case.rejected) |expected| {
            try std.testing.expectError(expected, parseExecutionMemoryWith(alloc, parsed.value, .{}));
            continue;
        }
        const execution = parseExecutionMemoryWith(alloc, parsed.value, .{}) catch |err| {
            std.debug.print("case did not parse ({s}): {s}\n", .{ @errorName(err), case.json });
            return err;
        };
        defer session.freeExecutionMemory(alloc, execution);
        const names_menu = std.mem.find(u8, case.json, "\"toolbox_menu\":{") != null;
        try std.testing.expectEqual(names_menu, execution.toolbox_menu != null);
        if (names_menu) try std.testing.expectEqualStrings("m", execution.toolbox_menu.?.text);
    }
}

test "execution memory codec writes a turn's effort only when the turn saved one (D106)" {
    const alloc = std.testing.allocator;
    var captured = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const effort = types.ReasoningEffort.literal;
    const Case = struct { effort: ?types.ReasoningEffort, update: ?types.ReasoningEffort = null, runtime: bool, version: []const u8, field: ?[]const u8 };
    for ([_]Case{
        .{ .effort = null, .runtime = false, .version = "\"schema_version\":10", .field = null },
        .{ .effort = null, .runtime = true, .version = "\"schema_version\":12", .field = null },
        .{ .effort = effort("low"), .runtime = false, .version = "\"schema_version\":14", .field = "\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"effort_update\":null" },
        .{ .effort = effort("low"), .update = effort("low"), .runtime = false, .version = "\"schema_version\":14", .field = "\"turn_effort\":\"low\",\"effort_update\":\"low\"" },
        .{ .effort = .auto, .update = effort("medium"), .runtime = false, .version = "\"schema_version\":14", .field = "\"turn_effort\":\"auto\",\"effort_update\":\"medium\"" },
        .{ .effort = effort("high"), .runtime = true, .version = "\"schema_version\":14", .field = "\"turn_effort\":\"high\"" },
    }) |case| {
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{
                .runtime_context = if (case.runtime) captured[0..] else null,
                .turn_effort = case.effort,
                .effort_update = case.update,
            },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        if (std.mem.find(u8, encoded.written(), case.version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        if (case.field) |field| {
            try std.testing.expect(std.mem.find(u8, encoded.written(), field) != null);
        } else {
            try std.testing.expect(std.mem.find(u8, encoded.written(), "turn_effort") == null);
        }
        try std.testing.expectEqual(case.effort != null or case.runtime, executionUsesNotesSchema(turn.assistant.execution));
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const execution = decoded.assistant.execution;
        if (case.effort) |want| {
            try std.testing.expect(execution.turn_effort.?.eql(want));
        } else {
            try std.testing.expect(execution.turn_effort == null);
        }
        if (case.update) |want| {
            try std.testing.expect(execution.effort_update.?.eql(want));
        } else {
            try std.testing.expect(execution.effort_update == null);
        }
        try std.testing.expectEqual(case.runtime, execution.runtime_context != null);
        try std.testing.expect(execution.toolbox_menu == null and execution.toolbox_noted == null);
        var shown: std.Io.Writer.Allocating = .init(alloc);
        defer shown.deinit();
        try writeExecutionMemoryJson(&shown.writer, turn.assistant.execution, .presentation);
        try std.testing.expect(std.mem.find(u8, shown.written(), "turn_effort") == null);
    }

    // An interrupted turn with nothing else saves its effort too.
    const interrupted: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("prompt") },
        .execution = .{ .turn_effort = effort("low"), .effort_update = effort("low") },
    } };
    var interrupted_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer interrupted_encoded.deinit();
    try writeHistoryTurn(&interrupted_encoded.writer, interrupted);
    try std.testing.expect(std.mem.find(u8, interrupted_encoded.written(), "\"turn_effort\":\"low\",\"effort_update\":\"low\"") != null);

    // Only version 14 names them, with every key version 13 names, and a
    // readable value; older versions read as before.
    const keys13 = "\"schema_version\":14,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],";
    for ([_]struct { json: []const u8, effort: ?[]const u8 = null, valid: bool }{
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"xhigh\",\"effort_update\":null,\"turn_summary\":null}", .effort = "xhigh", .valid = true },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":[\"a\"],\"toolbox_menu\":{\"text\":\"m\",\"entries_hash\":5},\"toolbox_noted\":null,\"turn_effort\":\"auto\",\"effort_update\":null,\"turn_summary\":null}", .effort = "auto", .valid = true },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"!!\",\"effort_update\":null,\"turn_summary\":null}", .valid = false },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"effort_update\":\"!!\",\"turn_summary\":null}", .valid = false },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"turn_summary\":null}", .valid = false },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":null,\"effort_update\":null,\"turn_summary\":null}", .valid = false },
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":[],\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"effort_update\":null,\"turn_summary\":null}", .valid = false },
        // Version 14 names the toolbox keys too.
        .{ .json = "{" ++ keys13 ++ "\"runtime_context\":null,\"turn_effort\":\"low\",\"effort_update\":null,\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":13,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"effort_update\":null,\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"turn_effort\":\"low\",\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":[\"a\"],\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":10,\"tool_steps\":[],\"files\":[],\"steering\":[],\"turn_summary\":null}", .valid = true },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (!case.valid) {
            try std.testing.expectError(error.InvalidSessionFormat, parseExecutionMemoryWith(alloc, parsed.value, .{}));
            continue;
        }
        const execution = try parseExecutionMemoryWith(alloc, parsed.value, .{});
        defer session.freeExecutionMemory(alloc, execution);
        if (case.effort) |label| {
            try std.testing.expectEqualStrings(label, execution.turn_effort.?.label());
        } else {
            try std.testing.expect(execution.turn_effort == null);
        }
    }
}

test "a turn's sent rules round-trip at version 15, and a turn without them keeps its version (D93)" {
    const alloc = std.testing.allocator;
    var copies = [_]types.SavedRuleCopy{
        .{ .path = @constCast("/w/AGENTS.md"), .stamp = 7, .seeded = true },
        .{ .path = @constCast("/w/sub/AGENTS.md"), .stamp = 9, .text = @constCast("sub \"rules\"\n") },
    };
    const rules: types.SavedSentRules = .{ .workspace_root = @constCast("/w"), .instructions = @constCast("<project-rules>\nUse tabs.\n"), .copies = &copies, .compaction_count = 2 };
    for ([_]?types.SavedSentRules{ rules, null }) |sent| {
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{ .sent_rules = sent },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        const version = if (sent != null) "\"schema_version\":15" else "\"schema_version\":10";
        try std.testing.expect(std.mem.find(u8, encoded.written(), version) != null);
        try std.testing.expectEqual(sent != null, std.mem.find(u8, encoded.written(), "\"sent_rules\"") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const kept = decoded.assistant.execution.sent_rules orelse {
            try std.testing.expect(sent == null);
            continue;
        };
        try std.testing.expectEqualStrings(rules.instructions, kept.instructions);
        try std.testing.expectEqualStrings("/w", kept.workspace_root);
        try std.testing.expectEqual(@as(usize, 2), kept.compaction_count);
        try std.testing.expectEqual(@as(usize, 2), kept.copies.len);
        try std.testing.expect(kept.copies[0].seeded and kept.copies[0].text == null);
        try std.testing.expectEqualStrings("sub \"rules\"\n", kept.copies[1].text.?);
        // A journal event or checkpoint that holds the turn says so in its own
        // version.
        try std.testing.expect(turnUsesNotesSchema(turn));
    }

    // An interrupted turn with nothing else saves its rules too.
    const interrupted: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("prompt") },
        .execution = .{ .sent_rules = rules },
    } };
    var interrupted_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer interrupted_encoded.deinit();
    try writeHistoryTurn(&interrupted_encoded.writer, interrupted);
    try std.testing.expect(std.mem.find(u8, interrupted_encoded.written(), "\"sent_rules\":{\"workspace_root\":\"/w\"") != null);

    // Only version 15 names them, with every key version 14 names.
    const keys14 = "\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":null,\"effort_update\":null,";
    const saved = "\"sent_rules\":{\"workspace_root\":\"/w\",\"instructions\":\"\",\"copies\":[],\"compaction_count\":0},";
    for ([_]struct { json: []const u8, valid: bool }{
        .{ .json = "{\"schema_version\":15," ++ keys14 ++ saved ++ "\"turn_summary\":null}", .valid = true },
        .{ .json = "{\"schema_version\":15," ++ keys14 ++ "\"sent_rules\":null,\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":15," ++ keys14 ++ "\"turn_summary\":null}", .valid = false },
        .{ .json = "{\"schema_version\":14,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[],\"runtime_context\":null,\"toolbox_menu\":null,\"toolbox_noted\":null,\"turn_effort\":\"low\",\"effort_update\":null," ++ saved ++ "\"turn_summary\":null}", .valid = false },
    }) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        if (!case.valid) {
            try std.testing.expectError(error.InvalidSessionFormat, parseExecutionMemoryWith(alloc, parsed.value, .{}));
            continue;
        }
        const execution = try parseExecutionMemoryWith(alloc, parsed.value, .{});
        defer session.freeExecutionMemory(alloc, execution);
        try std.testing.expectEqualStrings("", execution.sent_rules.?.instructions);
    }
}

const test_tiny_png_base64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";

fn expectOptionalEffortEqual(expected: ?types.ReasoningEffort, actual: ?types.ReasoningEffort) !void {
    try std.testing.expectEqual(expected != null, actual != null);
    if (expected) |*want| try std.testing.expectEqualStrings(want.label(), actual.?.label());
}

fn expectFullExecutionMemoryEqual(expected: session.ExecutionMemory, actual: session.ExecutionMemory) !void {
    try expectExecutionMemoryEqual(expected, actual);
    try std.testing.expectEqual(expected.context_notes.len, actual.context_notes.len);
    for (expected.context_notes, actual.context_notes) |note, got| {
        try std.testing.expectEqualSlices(u8, note.text, got.text);
        try std.testing.expectEqual(note.after_tool_step_count, got.after_tool_step_count);
        try std.testing.expectEqual(note.sources.len, got.sources.len);
        for (note.sources, got.sources) |src, got_src| {
            try std.testing.expectEqualSlices(u8, src.path, got_src.path);
            try std.testing.expectEqual(src.stamp, got_src.stamp);
        }
    }
    try std.testing.expectEqual(expected.runtime_context != null, actual.runtime_context != null);
    if (expected.runtime_context) |texts| {
        try std.testing.expectEqual(texts.len, actual.runtime_context.?.len);
        for (texts, actual.runtime_context.?) |text, got| try std.testing.expectEqualSlices(u8, text, got);
    }
    try std.testing.expectEqual(expected.toolbox_menu != null, actual.toolbox_menu != null);
    if (expected.toolbox_menu) |menu| {
        try std.testing.expectEqualSlices(u8, menu.text, actual.toolbox_menu.?.text);
        try std.testing.expectEqual(menu.entries_hash, actual.toolbox_menu.?.entries_hash);
    }
    try std.testing.expectEqual(expected.toolbox_noted != null, actual.toolbox_noted != null);
    if (expected.toolbox_noted) |noted| {
        try std.testing.expectEqual(noted.entries_hash, actual.toolbox_noted.?.entries_hash);
        try std.testing.expectEqual(noted.compaction_count, actual.toolbox_noted.?.compaction_count);
    }
    try expectOptionalEffortEqual(expected.turn_effort, actual.turn_effort);
    try expectOptionalEffortEqual(expected.effort_update, actual.effort_update);
    try std.testing.expectEqual(expected.sent_rules != null, actual.sent_rules != null);
    if (expected.sent_rules) |rules| {
        const got = actual.sent_rules.?;
        try std.testing.expectEqualSlices(u8, rules.workspace_root, got.workspace_root);
        try std.testing.expectEqualSlices(u8, rules.instructions, got.instructions);
        try std.testing.expectEqual(rules.compaction_count, got.compaction_count);
        try std.testing.expectEqual(rules.copies.len, got.copies.len);
        for (rules.copies, got.copies) |copy, got_copy| {
            try std.testing.expectEqualSlices(u8, copy.path, got_copy.path);
            try std.testing.expectEqual(copy.stamp, got_copy.stamp);
            try expectOptionalBytesEqual(copy.text, got_copy.text);
            try std.testing.expectEqual(copy.seeded, got_copy.seeded);
        }
    }
    for (expected.tool_steps, actual.tool_steps) |step, got_step| {
        for (step.tool_results, got_step.tool_results) |result, got_result| {
            try std.testing.expectEqual(result.permission_feedback.len, got_result.permission_feedback.len);
            for (result.permission_feedback, got_result.permission_feedback) |item, got_item| {
                try std.testing.expectEqualSlices(u8, item, got_item);
            }
            try expectOptionalBytesEqual(result.tool_image_handle, got_result.tool_image_handle);
            try std.testing.expectEqual(result.tool_images.len, got_result.tool_images.len);
            for (result.tool_images, got_result.tool_images) |img, got_img| {
                try std.testing.expectEqualSlices(u8, img.data, got_img.data);
                try std.testing.expectEqualSlices(u8, img.mime_type, got_img.mime_type);
                try expectOptionalBytesEqual(img.source_ref, got_img.source_ref);
                try std.testing.expectEqual(img.name != null, got_img.name != null);
                if (img.name) |name| try std.testing.expectEqualSlices(u8, &name, &got_img.name.?);
            }
        }
    }
}

test "a turn or recovery checkpoint at version 15 round-trips sent rules with tool results and rejects version 16 (D93)" {
    const alloc = std.testing.allocator;
    var copies = [_]types.SavedRuleCopy{
        .{ .path = @constCast("/w/AGENTS.md"), .stamp = 7, .seeded = true },
        .{ .path = @constCast("/w/sub/AGENTS.md"), .stamp = 9, .text = @constCast("sub \"rules\"\n") },
    };
    const populated_rules: types.SavedSentRules = .{
        .workspace_root = @constCast("/w"),
        .instructions = @constCast("&lt;project-rules>\nUse tabs.\n"),
        .copies = &copies,
        .compaction_count = 2,
    };
    const empty_rules: types.SavedSentRules = .{
        .workspace_root = @constCast("/w"),
        .instructions = @constCast(""),
    };
    var perm_feedback = [_][]u8{@constCast("needs review")};
    var inline_images = [_]types.ToolImage{.{
        .data = @constCast(test_tiny_png_base64),
        .mime_type = @constCast("image/png"),
        .source_ref = @constCast("host:img-1"),
    }};
    var calls = [_]session.ToolCall{
        .{ .id = "call_review", .name = "shell", .arguments_json = "{\"action\":\"run\",\"command\":\"echo hi\"}" },
        .{ .id = "call_img", .name = "read_file", .arguments_json = "{\"path\":\"pixel.png\"}" },
        .{ .id = "call_handle", .name = "read_file", .arguments_json = "{\"path\":\"large.png\"}" },
    };
    var results = [_]session.PersistedToolResult{
        .{
            .tool_call_id = @constCast("call_review"),
            .tool_name = @constCast("shell"),
            .status = .failure,
            .output = @constCast("held"),
            .output_handle = @constCast("blob:review"),
            .preview = @constCast("held preview"),
            .output_bytes = 64,
            .stored_output_bytes = 4,
            .truncated = true,
            .provider_native = false,
            .review_feedback = true,
            .created_at_ms = 10,
            .permission_feedback = &perm_feedback,
        },
        .{
            .tool_call_id = @constCast("call_img"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("rendered"),
            .output_bytes = 8,
            .stored_output_bytes = 8,
            .created_at_ms = 11,
            .tool_images = &inline_images,
        },
        .{
            .tool_call_id = @constCast("call_handle"),
            .tool_name = @constCast("read_file"),
            .status = .success,
            .output = @constCast("stored"),
            .output_bytes = 6,
            .stored_output_bytes = 6,
            .created_at_ms = 12,
            .tool_image_handle = @constCast("blob:img-2"),
        },
    };
    var steps = [_]session.ToolExecutionStep{.{
        .assistant = @constCast("Checking."),
        .tool_calls = &calls,
        .tool_results = &results,
    }};

    for ([_]types.SavedSentRules{ populated_rules, empty_rules }) |sent| {
        const execution: session.ExecutionMemory = .{
            .tool_steps = &steps,
            .sent_rules = sent,
        };

        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = execution,
        } };
        var turn_encoded: std.Io.Writer.Allocating = .init(alloc);
        defer turn_encoded.deinit();
        try writeHistoryTurn(&turn_encoded.writer, turn);
        try std.testing.expect(std.mem.find(u8, turn_encoded.written(), "\"schema_version\":15,\"tool_steps\":[") != null);
        var turn_parsed = try std.json.parseFromSlice(std.json.Value, alloc, turn_encoded.written(), .{ .allocate = .alloc_always });
        defer turn_parsed.deinit();
        const decoded_turn = try parseHistoryTurn(alloc, turn_parsed.value);
        defer session.freeHistoryTurn(alloc, decoded_turn);
        try expectFullExecutionMemoryEqual(execution, decoded_turn.assistant.execution);
        var turn_reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer turn_reencoded.deinit();
        try writeHistoryTurn(&turn_reencoded.writer, decoded_turn);
        try std.testing.expectEqualStrings(turn_encoded.written(), turn_reencoded.written());

        const turn_v16 = try std.mem.replaceOwned(u8, alloc, turn_encoded.written(), "\"schema_version\":15", "\"schema_version\":16");
        defer alloc.free(turn_v16);
        var turn_v16_parsed = try std.json.parseFromSlice(std.json.Value, alloc, turn_v16, .{ .allocate = .alloc_always });
        defer turn_v16_parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, turn_v16_parsed.value));

        const checkpoint: RecoveryCheckpoint = .{
            .turn_id = 3,
            .user = .{ .text = @constCast("prompt") },
            .assistant_source = @constCast("partial"),
            .execution = execution,
            .cause = .response_interrupted,
            .action = .continuing_response,
            .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 1,
        };
        var cp_encoded: std.Io.Writer.Allocating = .init(alloc);
        defer cp_encoded.deinit();
        try writeRecoveryCheckpoint(&cp_encoded.writer, checkpoint);
        try std.testing.expect(std.mem.find(u8, cp_encoded.written(), "\"schema_version\":15,\"tool_steps\":[") != null);
        var cp_parsed = try std.json.parseFromSlice(std.json.Value, alloc, cp_encoded.written(), .{ .allocate = .alloc_always });
        defer cp_parsed.deinit();
        var decoded_cp = try parseRecoveryCheckpoint(alloc, cp_parsed.value);
        defer decoded_cp.deinit(alloc);
        try expectFullExecutionMemoryEqual(execution, decoded_cp.execution);
        var cp_reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer cp_reencoded.deinit();
        try writeRecoveryCheckpoint(&cp_reencoded.writer, decoded_cp);
        try std.testing.expectEqualStrings(cp_encoded.written(), cp_reencoded.written());

        const cp_v16 = try std.mem.replaceOwned(u8, alloc, cp_encoded.written(), "\"schema_version\":15", "\"schema_version\":16");
        defer alloc.free(cp_v16);
        var cp_v16_parsed = try std.json.parseFromSlice(std.json.Value, alloc, cp_v16, .{ .allocate = .alloc_always });
        defer cp_v16_parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseRecoveryCheckpoint(alloc, cp_v16_parsed.value));
    }
}

test "durable execution schema versions 10 through current all decode tool results and reject the next version" {
    const alloc = std.testing.allocator;
    var calls = [_]session.ToolCall{.{ .id = "call_1", .name = "read_file", .arguments_json = "{}" }};
    var results = [_]session.PersistedToolResult{persistedResultForTest("call_1", "read_file")};
    var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    var note_sources = [_]types.ContextNoteSource{.{ .path = "/w/AGENTS.md", .stamp = 1 }};
    var notes = [_]types.PersistedContextNote{.{
        .text = @constCast("note"),
        .after_tool_step_count = 1,
        .sources = &note_sources,
    }};
    var runtime_ctx = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("lead\n- tool"), .entries_hash = 11 };
    const noted: types.ToolboxNoted = .{ .entries_hash = 11, .compaction_count = 1 };
    const rules: types.SavedSentRules = .{
        .workspace_root = @constCast("/w"),
        .instructions = @constCast("Use spaces.\n"),
    };

    const Case = struct {
        version: u64,
        execution: session.ExecutionMemory,
    };
    const cases = [_]Case{
        .{ .version = 10, .execution = .{ .tool_steps = &steps } },
        .{ .version = 11, .execution = .{ .tool_steps = &steps, .context_notes = &notes } },
        .{ .version = 12, .execution = .{ .tool_steps = &steps, .runtime_context = &runtime_ctx } },
        .{ .version = 13, .execution = .{ .tool_steps = &steps, .toolbox_menu = menu, .toolbox_noted = noted } },
        .{ .version = 14, .execution = .{ .tool_steps = &steps, .turn_effort = types.ReasoningEffort.literal("low"), .effort_update = types.ReasoningEffort.literal("medium") } },
        .{ .version = 15, .execution = .{ .tool_steps = &steps, .sent_rules = rules } },
    };
    comptime std.debug.assert(cases.len == current_execution_schema_version - 10 + 1);
    const current_prefix = comptime std.fmt.comptimePrint("{{\"schema_version\":{d},\"tool_steps\":[", .{current_execution_schema_version});
    try std.testing.expectEqualStrings("{\"schema_version\":15,\"tool_steps\":[", current_prefix);

    for (cases, 0..) |case, idx| {
        try std.testing.expectEqual(@as(u64, 10) + idx, case.version);
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = case.execution,
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        var tag_buf: [64]u8 = undefined;
        const tag = try std.mem.print(&tag_buf, "\"schema_version\":{d},\"tool_steps\":[", .{case.version});
        try std.testing.expect(std.mem.find(u8, encoded.written(), tag) != null);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{ .allocate = .alloc_always });
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        try expectFullExecutionMemoryEqual(case.execution, decoded.assistant.execution);

        var reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer reencoded.deinit();
        try writeHistoryTurn(&reencoded.writer, decoded);
        try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
    }

    const direct_result: session.PersistedToolResult = .{
        .tool_call_id = @constCast("direct_1"),
        .tool_name = @constCast("shell"),
        .status = .failure,
        .output = @constCast("denied"),
        .output_bytes = 6,
        .stored_output_bytes = 6,
        .review_feedback = true,
        .created_at_ms = 5,
        .tool_image_handle = @constCast("blob:direct"),
    };
    var result_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer result_encoded.deinit();
    try writeExecutionToolResult(&result_encoded.writer, direct_result, .durable, false);
    var parsed_result = try std.json.parseFromSlice(std.json.Value, alloc, result_encoded.written(), .{ .allocate = .alloc_always });
    defer parsed_result.deinit();

    var version: u64 = 10;
    while (version <= current_execution_schema_version + 1) : (version += 1) {
        if (version <= current_execution_schema_version) {
            const decoded = try parseToolResultWith(alloc, parsed_result.value, version, .{});
            defer types.freePersistedToolResult(alloc, decoded);
            try std.testing.expectEqualStrings("direct_1", decoded.tool_call_id);
            try std.testing.expectEqual(session.PersistedToolStatus.failure, decoded.status);
            try std.testing.expectEqualStrings("denied", decoded.output);
            try std.testing.expect(decoded.review_feedback);
            try std.testing.expectEqualStrings("blob:direct", decoded.tool_image_handle.?);
        } else {
            try std.testing.expectError(error.InvalidSessionFormat, parseToolResultWith(alloc, parsed_result.value, version, .{}));
        }
    }
}

test "a turn with toolbox records and an effort round-trips at version 14; toolbox alone stays 13 (D103, D106)" {
    const alloc = std.testing.allocator;
    const effort = types.ReasoningEffort.literal;
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("lead\n- review"), .entries_hash = std.math.maxInt(u64) };
    const noted: types.ToolboxNoted = .{ .entries_hash = 7, .compaction_count = 2 };
    var captured = [_][]u8{@constCast("Runtime context: permission mode is ask.")};
    const Case = struct { toolbox: bool, effort: bool, version: []const u8 };
    for ([_]Case{
        .{ .toolbox = true, .effort = true, .version = "\"schema_version\":14" },
        .{ .toolbox = true, .effort = false, .version = "\"schema_version\":13" },
        .{ .toolbox = false, .effort = true, .version = "\"schema_version\":14" },
    }) |case| {
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = .{
                .runtime_context = captured[0..],
                .toolbox_menu = if (case.toolbox) menu else null,
                .toolbox_noted = if (case.toolbox) noted else null,
                .turn_effort = if (case.effort) effort("low") else null,
                .effort_update = if (case.effort) effort("low") else null,
            },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        if (std.mem.find(u8, encoded.written(), case.version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        // Version 13 keeps its exact keys: no effort key in it.
        try std.testing.expectEqual(case.effort, std.mem.find(u8, encoded.written(), "\"turn_effort\"") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const execution = decoded.assistant.execution;
        if (case.toolbox) {
            try std.testing.expectEqualStrings(menu.text, execution.toolbox_menu.?.text);
            try std.testing.expectEqual(menu.entries_hash, execution.toolbox_menu.?.entries_hash);
            try std.testing.expectEqual(@as(?types.ToolboxNoted, noted), execution.toolbox_noted);
        } else {
            try std.testing.expect(execution.toolbox_menu == null and execution.toolbox_noted == null);
        }
        if (case.effort) {
            try std.testing.expectEqualStrings("low", execution.turn_effort.?.label());
            try std.testing.expectEqualStrings("low", execution.effort_update.?.label());
        } else {
            try std.testing.expect(execution.turn_effort == null and execution.effort_update == null);
        }
        try std.testing.expectEqualStrings(captured[0], execution.runtime_context.?[0]);
        // Writing the decoded turn again gives the same bytes.
        const again: session.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("prompt") }, .assistant = @constCast("done"), .execution = execution } };
        var reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer reencoded.deinit();
        try writeHistoryTurn(&reencoded.writer, again);
        try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
    }
}

test "a turn at version 14 reads its tool results back, with or without toolbox records (D106)" {
    // Version 14 kept the tool result keys of version 13, so a saved turn
    // with an effort and a tool step must resume.
    const alloc = std.testing.allocator;
    const effort = types.ReasoningEffort.literal;
    const menu: types.SavedToolboxMenu = .{ .text = @constCast("lead\n- review"), .entries_hash = 7 };
    const noted: types.ToolboxNoted = .{ .entries_hash = 7, .compaction_count = 0 };
    const Case = struct { toolbox: bool, effort: bool, version: []const u8 };
    for ([_]Case{
        .{ .toolbox = false, .effort = true, .version = "\"schema_version\":14" },
        .{ .toolbox = true, .effort = true, .version = "\"schema_version\":14" },
        .{ .toolbox = true, .effort = false, .version = "\"schema_version\":13" },
    }) |case| {
        var calls = [_]session.ToolCall{.{ .id = "call", .name = "read_file", .arguments_json = "{}" }};
        var results = [_]session.PersistedToolResult{persistedResultForTest("call", "read_file")};
        var steps = [_]session.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("read") },
            .assistant = @constCast("done"),
            .execution = .{
                .tool_steps = &steps,
                .toolbox_menu = if (case.toolbox) menu else null,
                .toolbox_noted = if (case.toolbox) noted else null,
                .turn_effort = if (case.effort) effort("low") else null,
                .effort_update = if (case.effort) effort("low") else null,
            },
        } };
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);
        if (std.mem.find(u8, encoded.written(), case.version) == null) {
            std.debug.print("expected {s} in {s}\n", .{ case.version, encoded.written() });
            return error.TestUnexpectedResult;
        }
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        const execution = decoded.assistant.execution;
        try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
        try std.testing.expectEqualStrings("call", execution.tool_steps[0].tool_results[0].tool_call_id);
        try std.testing.expectEqualStrings("stale", execution.tool_steps[0].tool_results[0].output);
        try std.testing.expectEqual(case.toolbox, execution.toolbox_menu != null);
        if (case.effort) {
            try std.testing.expectEqualStrings("low", execution.turn_effort.?.label());
            try std.testing.expectEqualStrings("low", execution.effort_update.?.label());
        } else {
            try std.testing.expect(execution.turn_effort == null and execution.effort_update == null);
        }
        // Writing the decoded turn again gives the same bytes.
        const again: session.HistoryTurn = .{ .assistant = .{ .user = .{ .text = @constCast("read") }, .assistant = @constCast("done"), .execution = execution } };
        var reencoded: std.Io.Writer.Allocating = .init(alloc);
        defer reencoded.deinit();
        try writeHistoryTurn(&reencoded.writer, again);
        try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
    }
}

test "version 12 execution memory reads its tool results (D94)" {
    // The shape a browser terminal saves after one shell command. Version 12
    // kept the tool result keys of version 11, so a saved session with a tool
    // step must resume.
    const alloc = std.testing.allocator;
    const json =
        \\{"schema_version":12,"tool_steps":[{"assistant":"Checking.","provider_replay":null,
        \\"tool_calls":[{"id":"s1","name":"shell","arguments_json":"{\"action\":\"run\",\"command\":\"ls\"}","provider_result":null}],
        \\"tool_results":[{"tool_call_id":"s1","tool_name":"shell","status":"success","output":"exit_code=0\n",
        \\"output_handle":null,"preview":null,"output_bytes":12,"stored_output_bytes":12,"truncated":false,
        \\"provider_native":false,"review_feedback":false,"created_at_ms":1,"permission_feedback":[],
        \\"committed_file_presentation":null,"command_output_replay":null,"command_process_presentation":null,
        \\"terminal_action_presentation":null}]}],
        \\"files":[],"steering":[],"context_notes":[],"runtime_context":["<fx-turn-context>\n</fx-turn-context>"],"turn_summary":null}
    ;
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    const execution = try parseExecutionMemoryWith(alloc, parsed.value, .{});
    defer session.freeExecutionMemory(alloc, execution);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps.len);
    try std.testing.expectEqual(@as(usize, 1), execution.tool_steps[0].tool_results.len);
    try std.testing.expectEqualStrings("exit_code=0\n", execution.tool_steps[0].tool_results[0].output);
    try std.testing.expectEqual(@as(usize, 1), execution.runtime_context.?.len);
}

test "committed file presentation codec reads shipped and spilled shapes" {
    const alloc = std.testing.allocator;

    // Shipped shape: every record written by released fx has exactly these
    // nine keys, with the snapshots inline and no content_handle key.
    const shipped =
        "{\"path\":\"note.txt\",\"kind\":\"added\",\"lines\":[{\"kind\":\"addition\",\"old_line\":null,\"new_line\":1,\"text\":\"line\"}],\"additions\":1,\"deletions\":0,\"truncated\":false,\"previous_content\":null,\"after_content\":\"line\\n\",\"lifecycle_id\":{\"turn_id\":9,\"call_id\":\"call_write\"}}";
    var shipped_parsed = try std.json.parseFromSlice(std.json.Value, alloc, shipped, .{});
    defer shipped_parsed.deinit();
    const shipped_presentation = try parseCommittedFilePresentation(alloc, shipped_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, shipped_presentation);
    try std.testing.expectEqualStrings("note.txt", shipped_presentation.path);
    try std.testing.expectEqualStrings("line\n", shipped_presentation.after_content.?);
    try std.testing.expect(shipped_presentation.content_handle == null);

    // Spilled shape: snapshots live in the result store and the record
    // carries only the handle.
    const spilled =
        "{\"path\":\"note.txt\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"}";
    var spilled_parsed = try std.json.parseFromSlice(std.json.Value, alloc, spilled, .{});
    defer spilled_parsed.deinit();
    const spilled_presentation = try parseCommittedFilePresentation(alloc, spilled_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, spilled_presentation);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        spilled_presentation.content_handle.?,
    );
    try std.testing.expect(spilled_presentation.previous_content == null);
    try std.testing.expect(spilled_presentation.after_content == null);

    const competing_sources =
        "{\"path\":\"note.txt\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,\"previous_content\":\"inline\",\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"}";
    var competing_parsed = try std.json.parseFromSlice(std.json.Value, alloc, competing_sources, .{});
    defer competing_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseCommittedFilePresentation(alloc, competing_parsed.value),
    );

    // Unknown keys still fail closed.
    const unknown_key =
        "{\"path\":\"note.txt\",\"kind\":\"added\",\"lines\":[],\"additions\":1,\"deletions\":0,\"truncated\":false,\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"surprise\":true}";
    var unknown_parsed = try std.json.parseFromSlice(std.json.Value, alloc, unknown_key, .{});
    defer unknown_parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseCommittedFilePresentation(alloc, unknown_parsed.value),
    );

    // The writer omits content_handle for unspilled presentations, keeping
    // the shipped 9-key shape readable by older builds.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeExecutionFilePresentation(&out.writer, shipped_presentation, .durable);
    try std.testing.expect(std.mem.find(u8, out.written(), "content_handle") == null);
    var roundtrip_parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer roundtrip_parsed.deinit();
    const roundtrip = try parseCommittedFilePresentation(alloc, roundtrip_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, roundtrip);
    try std.testing.expectEqualStrings("line\n", roundtrip.after_content.?);
    try std.testing.expect(roundtrip.content_handle == null);

    // The writer emits the handle only when present, and it roundtrips.
    out.clearRetainingCapacity();
    try writeExecutionFilePresentation(&out.writer, spilled_presentation, .durable);
    try std.testing.expect(std.mem.find(
        u8,
        out.written(),
        "\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\"",
    ) != null);
    var spilled_roundtrip_parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer spilled_roundtrip_parsed.deinit();
    const spilled_roundtrip = try parseCommittedFilePresentation(alloc, spilled_roundtrip_parsed.value);
    defer types.freeCommittedFilePresentation(alloc, spilled_roundtrip);
    try std.testing.expectEqualStrings(
        "diff-0123456789abcdef-0123456789abcdef.json",
        spilled_roundtrip.content_handle.?,
    );
}

test "committed file presentation codec round trips captured review rows" {
    const alloc = std.testing.allocator;
    const preview = [_]types.CommittedFilePresentationLine{
        .{ .kind = .deletion, .old_line = 4, .text = "old" },
        .{ .kind = .addition, .new_line = 4, .text = "new" },
    };
    const rows = [_]types.CommittedFilePresentationLine{
        .{ .kind = .elision, .text = "3 unchanged lines ⋯" },
        .{ .kind = .deletion, .old_line = 4, .text = "old" },
        .{ .kind = .addition, .new_line = 4, .text = "new" },
        .{ .kind = .context, .old_line = 5, .new_line = 5, .text = "tail" },
    };
    const captured: types.CommittedFilePresentation = .{
        .path = "lock.yaml",
        .kind = .edited,
        .lines = &preview,
        .additions = 1,
        .deletions = 1,
        .truncated = false,
        .lifecycle_id = .{ .turn_id = 4, .call_id = "call_edit" },
        .review_lines = &rows,
    };

    for ([_]ExecutionMemoryJsonFormat{ .durable, .presentation }) |format| {
        var out: std.Io.Writer.Allocating = .init(alloc);
        defer out.deinit();
        try writeExecutionFilePresentation(&out.writer, captured, format);
        try std.testing.expect(std.mem.find(u8, out.written(), "\"review_lines\":[") != null);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
        defer parsed.deinit();
        const decoded = try parseCommittedFilePresentation(alloc, parsed.value);
        defer types.freeCommittedFilePresentation(alloc, decoded);

        try std.testing.expect(decoded.previous_content == null);
        try std.testing.expect(decoded.after_content == null);
        try std.testing.expect(decoded.content_handle == null);
        try std.testing.expectEqualStrings("call_edit", decoded.lifecycle_id.?.call_id);
        const decoded_rows = decoded.review_lines.?;
        try std.testing.expectEqual(rows.len, decoded_rows.len);
        for (rows, decoded_rows) |expected, actual| {
            try std.testing.expectEqual(expected.kind, actual.kind);
            try std.testing.expectEqual(expected.old_line, actual.old_line);
            try std.testing.expectEqual(expected.new_line, actual.new_line);
            try std.testing.expectEqualStrings(expected.text, actual.text);
        }
    }

    // Rows are the only content source they can appear with, and each row
    // has a known kind.
    const head = "{\"path\":\"lock.yaml\",\"kind\":\"edited\",\"lines\":[],\"additions\":1,\"deletions\":1,\"truncated\":false,";
    const rejected = [_][]const u8{
        head ++ "\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"content_handle\":\"diff-0123456789abcdef-0123456789abcdef.json\",\"review_lines\":[]}",
        head ++ "\"previous_content\":\"old\",\"after_content\":\"new\",\"lifecycle_id\":null,\"review_lines\":[]}",
        head ++ "\"previous_content\":null,\"after_content\":null,\"lifecycle_id\":null,\"review_lines\":[{\"kind\":\"moved\",\"old_line\":null,\"new_line\":null,\"text\":\"x\"}]}",
    };
    for (rejected) |bytes| {
        var competing_parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer competing_parsed.deinit();
        try std.testing.expectError(
            error.InvalidSessionFormat,
            parseCommittedFilePresentation(alloc, competing_parsed.value),
        );
    }

    // A presentation without rows keeps the shipped shape.
    var without_rows = captured;
    without_rows.review_lines = null;
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeExecutionFilePresentation(&out.writer, without_rows, .durable);
    try std.testing.expect(std.mem.find(u8, out.written(), "review_lines") == null);
}

fn checkV7SteeringAllocationFailures(alloc: Allocator) !void {
    const json =
        "[{\"text\":\"first\",\"assistant_prefix\":\"prefix one\",\"after_tool_step_count\":0}," ++
        "{\"text\":\"second\",\"assistant_prefix\":\"prefix two\",\"after_tool_step_count\":1}]";
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, json, .{});
    defer parsed.deinit();
    const steering = try parsePersistedSteering(alloc, parsed.value, 7, 1);
    defer types.freePersistedSteering(alloc, steering);
    try std.testing.expectEqual(@as(usize, 2), steering.len);
}

test "v7 steering cleans up every allocation failure" {
    try std.testing.checkAllAllocationFailures(
        testing_allocator.no_resize,
        checkV7SteeringAllocationFailures,
        .{},
    );
}

test "private codec preserves summary-only interrupted turns" {
    const alloc = std.testing.allocator;
    const summary = types.TurnSummary{
        .started_at_ms = 100,
        .completed_at_ms = 250,
        .thinking_duration_ms = 40,
        .turn_duration_ms = 150,
        .token_progress = .{ .input_tokens = 12, .output_tokens = 34 },
    };

    const turns = [_]session.HistoryTurn{.{ .interrupted = .{
        .user = .{ .text = @constCast("inspect repository") },
        .execution = .{ .turn_summary = summary },
    } }};

    for (turns) |turn| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeHistoryTurn(&encoded.writer, turn);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        const decoded = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, decoded);
        try std.testing.expectEqual(summary, types.historyTurnSummary(decoded).?);
    }
}

test "command process presentation codec preserves every terminal cause" {
    const alloc = std.testing.allocator;
    const cases = [_]types.CommandProcessPresentation{
        .{ .exit_code = 7 },
        .{ .signal = 9 },
        .timed_out,
        .output_capture_failed,
    };
    for (cases) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeOptionalCommandProcessPresentation(&encoded.writer, case);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(
            case,
            (try parseOptionalCommandProcessPresentation(parsed.value)).?,
        );
    }
}

test "terminal action presentation codec preserves return and failure causes" {
    const alloc = std.testing.allocator;
    const cases = [_]types.TerminalActionPresentation{
        .{ .returned = .started },
        .{ .returned = .condition_met },
        .{ .returned = .safety_ceiling },
        .{ .returned = .cancelled },
        .{ .returned = .{ .exited = 7 } },
        .{ .returned = .{ .signal = 9 } },
        .{ .failed = .session_not_found },
        .{ .failed = .capacity_exceeded },
    };
    for (cases) |case| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        try writeOptionalTerminalActionPresentation(&encoded.writer, case);

        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed.deinit();
        try std.testing.expectEqual(
            case,
            (try parseOptionalTerminalActionPresentation(parsed.value)).?,
        );
    }
}

test "durable cancellation provenance defaults old records and preserves ordinary bytes" {
    const alloc = std.testing.allocator;
    const old = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"partial\",\"tool_call\":null,\"completed_tool_names\":[]}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, old, .{});
    defer parsed.deinit();
    const turn = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, turn);
    try std.testing.expectEqual(types.CancellationOrigin.turn, turn.interrupted.cancellation_origin);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, turn.interrupted.terminal_reason);
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeHistoryTurn(&out.writer, turn);
    try std.testing.expectEqualStrings(old[0 .. old.len - 1] ++ ",\"terminal_reason\":\"cancelled\"}", out.written());
}

test "journal and checkpoint history preserve a steering handoff" {
    const alloc = std.testing.allocator;
    const turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("start") },
        .assistant = @constCast("partial"),
        .steering_handoff = true,
    } };
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try writeHistoryTurn(&out.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    try std.testing.expect(decoded.interrupted.steering_handoff);
    try std.testing.expectEqualStrings("partial", decoded.interrupted.assistant.?);
}

// Only a cancelled turn with no tool in flight can be a handoff, and the
// field is a boolean.
test "a saved steering handoff that is not a boolean, ends a failed turn, or keeps a tool call is refused" {
    const alloc = std.testing.allocator;
    const handoff: session.InterruptedHistoryTurn = .{ .user = .{ .text = @constCast("start") }, .steering_handoff = true };
    var failed = handoff;
    failed.terminal_reason = .failed;
    var with_call = handoff;
    with_call.tool_call = .{ .id = "call-1", .name = "read_file", .arguments_json = "{}" };
    var not_bool: std.Io.Writer.Allocating = .init(alloc);
    defer not_bool.deinit();
    try writeHistoryTurn(&not_bool.writer, .{ .interrupted = handoff });
    const written = not_bool.written();
    const at = std.mem.find(u8, written, "\"steering_handoff\":true") orelse return error.TestExpectedField;
    const text_value = try std.mem.concat(alloc, u8, &.{ written[0..at], "\"steering_handoff\":\"true\"", written[at + "\"steering_handoff\":true".len ..] });
    defer alloc.free(text_value);

    var cases: [3][]const u8 = undefined;
    cases[0] = text_value;
    var failed_out: std.Io.Writer.Allocating = .init(alloc);
    defer failed_out.deinit();
    try writeHistoryTurn(&failed_out.writer, .{ .interrupted = failed });
    cases[1] = failed_out.written();
    var call_out: std.Io.Writer.Allocating = .init(alloc);
    defer call_out.deinit();
    try writeHistoryTurn(&call_out.writer, .{ .interrupted = with_call });
    cases[2] = call_out.written();
    for (cases, 0..) |json, index| {
        errdefer std.debug.print("case {d}: {s}\n", .{ index, json });
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
    }
}

test "durable cancellation provenance roundtrips and cleans allocation failures" {
    const Case = struct {
        fn run(alloc: Allocator, origin: types.CancellationOrigin, reason: types.InterruptedTerminalReason) !void {
            const turn: session.HistoryTurn = .{ .interrupted = .{
                .user = .{ .text = @constCast("request") },
                .assistant = @constCast("partial"),
                .terminal_reason = reason,
                .cancellation_origin = origin,
            } };
            const copy = try session.dupeHistoryTurn(alloc, turn);
            defer session.freeHistoryTurn(alloc, copy);
            var out: std.Io.Writer.Allocating = .init(alloc);
            defer out.deinit();
            // This in-memory writer reports injected allocation failure as WriteFailed.
            writeHistoryTurn(&out.writer, copy) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            try std.testing.expectEqual(origin == .compaction, std.mem.find(u8, out.written(), "\"cancellation_origin\"") != null);
            var parsed = try std.json.parseFromSlice(std.json.Value, alloc, out.written(), .{});
            defer parsed.deinit();
            const decoded = try parseHistoryTurn(alloc, parsed.value);
            defer session.freeHistoryTurn(alloc, decoded);
            try std.testing.expectEqual(origin, decoded.interrupted.cancellation_origin);
            try std.testing.expectEqual(reason, decoded.interrupted.terminal_reason);
            try std.testing.expectEqualStrings("request", decoded.interrupted.user.text);
            try std.testing.expectEqualStrings("partial", decoded.interrupted.assistant.?);
            var again: std.Io.Writer.Allocating = .init(alloc);
            defer again.deinit();
            writeHistoryTurn(&again.writer, decoded) catch |err|
                return if (err == error.WriteFailed) error.OutOfMemory else err;
            try std.testing.expectEqualStrings(out.written(), again.written());
        }
    };
    for (std.enums.values(types.CancellationOrigin)) |origin| {
        for (std.enums.values(types.InterruptedTerminalReason)) |reason| {
            try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, Case.run, .{ origin, reason });
        }
    }
}

test "durable cancellation provenance accepts explicit turn and rejects invalid or unknown fields" {
    const alloc = std.testing.allocator;
    const prefix = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"request\",\"images\":[]},\"assistant\":\"partial\",\"tool_call\":null,\"completed_tool_names\":[\"read_file\"],\"cancellation_origin\":";
    for ([_][]const u8{ "\"turn\"", "\"compaction\"", "\"unknown\"", "null", "0", "true", "{}", "[]", "\"compaction\",\"unknown_field\":true" }, 0..) |value, i| {
        const bytes = try alloc.print("{s}{s}}}", .{ prefix, value });
        defer alloc.free(bytes);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, bytes, .{});
        defer parsed.deinit();
        if (i < 2) {
            const turn = try parseHistoryTurn(alloc, parsed.value);
            defer session.freeHistoryTurn(alloc, turn);
            try std.testing.expectEqual(if (i == 0) types.CancellationOrigin.turn else .compaction, turn.interrupted.cancellation_origin);
        } else {
            try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
        }
    }
}

test "durable history rejects unknown fields instead of silently dropping bytes" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"kind\":\"compacted_summary\",\"summary\":\"kept\",\"removed_turn_count\":1,\"compaction_count\":1,\"future_bytes\":\"lost\"}",
        .{},
    );
    defer parsed.deinit();

    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(alloc, parsed.value),
    );
}

test "legacy compacted authority absence remains incomplete across durable reload" {
    const alloc = std.testing.allocator;
    var legacy_parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"kind\":\"compacted_summary\",\"summary\":\"legacy\",\"removed_turn_count\":2,\"compaction_count\":1}",
        .{},
    );
    defer legacy_parsed.deinit();
    const legacy = try parseHistoryTurn(alloc, legacy_parsed.value);
    defer session.freeHistoryTurn(alloc, legacy);
    try std.testing.expectEqualStrings("legacy", legacy.compacted_summary.summary);
    try std.testing.expectEqual(@as(usize, 0), legacy.compacted_summary.permission_feedback.len);

    var known_messages = [_][]u8{@constCast("newer exact request")};
    const incomplete: session.HistoryTurn = .{ .compacted_summary = .{
        .summary = @constCast("legacy plus newer context"),
        .removed_turn_count = 3,
        .compaction_count = 2,
        .permission_feedback = &known_messages,
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, incomplete);
    var reloaded_parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer reloaded_parsed.deinit();
    const reloaded = try parseHistoryTurn(alloc, reloaded_parsed.value);
    defer session.freeHistoryTurn(alloc, reloaded);
    try std.testing.expectEqualStrings("legacy plus newer context", reloaded.compacted_summary.summary);
    try std.testing.expectEqual(@as(usize, 0), reloaded.compacted_summary.permission_feedback.len);

    var first_generation_parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"kind\":\"compacted_summary\",\"summary\":\"first generation\",\"removed_turn_count\":2,\"compaction_count\":1,\"root_user_messages\":[\"original request\"]}",
        .{},
    );
    defer first_generation_parsed.deinit();
    const first_generation = try parseHistoryTurn(alloc, first_generation_parsed.value);
    defer session.freeHistoryTurn(alloc, first_generation);
    try std.testing.expectEqualStrings("first generation", first_generation.compacted_summary.summary);
    try std.testing.expectEqual(@as(usize, 0), first_generation.compacted_summary.permission_feedback.len);
}

fn persistedResultForTest(call_id: []const u8, tool_name: []const u8) session.PersistedToolResult {
    return .{
        .tool_call_id = @constCast(call_id),
        .tool_name = @constCast(tool_name),
        .status = .success,
        .output = @constCast("stale"),
        .output_bytes = 5,
        .stored_output_bytes = 5,
        .truncated = false,
        .provider_native = false,
        .created_at_ms = 1,
    };
}

fn expectMalformedPairRejected(
    calls: []session.ToolCall,
    results: []session.PersistedToolResult,
) !void {
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls,
        .tool_results = results,
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("inspect") },
        .assistant = @constCast("failed"),
        .execution = .{ .tool_steps = steps[0..] },
    } };

    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, encoded.written(), .{});
    defer parsed.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        parseHistoryTurn(std.testing.allocator, parsed.value),
    );
}

fn checkCurrentToolArgumentRepairAllocationFailures(alloc: Allocator) !void {
    var feedback = [_][]u8{@constCast("read the repaired file")};
    var calls = [_]session.ToolCall{.{
        .id = @constCast("call_bad"),
        .name = @constCast("read_file"),
        .arguments_json = @constCast("{\"depth\":1,\"depth\":2}"),
    }};
    var results = [_]session.PersistedToolResult{persistedResultForTest("call_bad", "read_file")};
    results[0].permission_feedback = feedback[0..];
    var steps = [_]session.ToolExecutionStep{.{
        .tool_calls = calls[0..],
        .tool_results = results[0..],
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("inspect") },
        .assistant = @constCast("failed"),
        .execution = .{ .tool_steps = steps[0..] },
    } };

    var encoded: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        encoded.written(),
        .{},
    );
    defer parsed.deinit();

    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const step = decoded.assistant.execution.tool_steps[0];
    try std.testing.expectEqualStrings("{}", step.tool_calls[0].arguments_json);
    try std.testing.expectEqual(session.PersistedToolStatus.failure, step.tool_results[0].status);
    try std.testing.expectEqual(@as(usize, 1), step.tool_results[0].permission_feedback.len);
}

test "durable specialized history accepts only legacy or complete extended shapes" {
    const alloc = std.testing.allocator;
    const empty_execution = "{\"schema_version\":1,\"tool_steps\":[],\"files\":[]}";
    const cases = [_]struct {
        json: []const u8,
        expected: enum { background_legacy, background_extended, interrupted_legacy, interrupted_extended },
    }{
        .{
            .json = "{\"kind\":\"background_command\",\"user\":{\"text\":\"run\",\"images\":[]},\"log_path\":\"/tmp/log\",\"expect_url\":false,\"url\":null,\"background_record_id\":null}",
            .expected = .background_legacy,
        },
        .{
            .json = "{\"kind\":\"background_command\",\"user\":{\"text\":\"run\",\"images\":[]},\"log_path\":\"/tmp/log\",\"expect_url\":false,\"url\":null,\"background_record_id\":null,\"assistant\":\"candidate\",\"execution\":" ++ empty_execution ++ "}",
            .expected = .background_extended,
        },
        .{
            .json = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[]}",
            .expected = .interrupted_legacy,
        },
        .{
            .json = "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":\"candidate\",\"tool_call\":null,\"completed_tool_names\":[],\"execution\":" ++ empty_execution ++ "}",
            .expected = .interrupted_extended,
        },
    };

    for (cases) |case| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, case.json, .{});
        defer parsed.deinit();
        const turn = try parseHistoryTurn(alloc, parsed.value);
        defer session.freeHistoryTurn(alloc, turn);
        switch (case.expected) {
            .background_legacy => {
                try std.testing.expect(turn == .assistant);
                try std.testing.expect(std.mem.find(u8, turn.assistant.assistant, "no longer owns") != null);
                try std.testing.expect(turn.assistant.execution.isEmpty());
            },
            .background_extended => {
                try std.testing.expect(turn == .assistant);
                try std.testing.expect(std.mem.find(u8, turn.assistant.assistant, "candidate") != null);
                try std.testing.expect(std.mem.find(u8, turn.assistant.assistant, "no longer owns") != null);
                try std.testing.expect(turn.assistant.execution.isEmpty());
            },
            .interrupted_legacy => try std.testing.expect(turn.interrupted.execution.isEmpty()),
            .interrupted_extended => {
                try std.testing.expectEqualStrings("candidate", turn.interrupted.assistant.?);
                try std.testing.expect(turn.interrupted.execution.isEmpty());
            },
        }
    }

    const invalid = [_][]const u8{
        "{\"kind\":\"background_command\",\"user\":{\"text\":\"run\",\"images\":[]},\"log_path\":\"/tmp/log\",\"expect_url\":false,\"url\":null,\"background_record_id\":null,\"assistant\":\"partial\"}",
        "{\"kind\":\"background_command\",\"user\":{\"text\":\"run\",\"images\":[]},\"log_path\":\"/tmp/log\",\"expect_url\":false,\"url\":null,\"background_record_id\":null,\"assistant\":\"candidate\",\"execution\":" ++ empty_execution ++ ",\"future\":true}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"future\":true}",
    };
    for (invalid) |json| {
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed.value));
    }

    const migrated = session.HistoryTurn{ .assistant = .{
        .user = .{ .text = @constCast("run") },
        .assistant = @constCast("historical command"),
    } };
    var legacy_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer legacy_encoded.deinit();
    try writeHistoryTurn(&legacy_encoded.writer, migrated);
    try std.testing.expect(std.mem.find(u8, legacy_encoded.written(), "\"kind\":\"assistant\"") != null);
    try std.testing.expect(std.mem.find(u8, legacy_encoded.written(), "background_command") == null);
}

test "interrupted command presentation is strict and round trips" {
    const alloc = std.testing.allocator;
    const turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("stop") },
        .tool_call = .{
            .id = "call-command",
            .name = "run_command",
            .arguments_json = "{\"command\":\"slow\"}",
        },
        .cancelled_command = .{
            .output_replay = .{ .available = .{
                .handle = "fx-command-replay.bin",
                .framed_bytes = 42,
            } },
            .command_artifact_handle = "fx-command.log",
        },
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writeHistoryTurn(&encoded.writer, turn);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
    defer parsed.deinit();
    const decoded = try parseHistoryTurn(alloc, parsed.value);
    defer session.freeHistoryTurn(alloc, decoded);
    const presentation = decoded.interrupted.cancelled_command.?;
    const descriptor = switch (presentation.output_replay.?) {
        .available => |value| value,
        .unavailable => return error.TestExpectedReplay,
    };
    try std.testing.expectEqualStrings("fx-command-replay.bin", descriptor.handle);
    try std.testing.expectEqual(@as(usize, 42), descriptor.framed_bytes);
    try std.testing.expectEqualStrings("fx-command.log", presentation.command_artifact_handle.?);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, decoded.interrupted.terminal_reason);

    const failed_turn: session.HistoryTurn = .{ .interrupted = .{
        .user = .{ .text = @constCast("stream") },
        .assistant = @constCast("partial"),
        .terminal_reason = .failed,
    } };
    var failed_encoded: std.Io.Writer.Allocating = .init(alloc);
    defer failed_encoded.deinit();
    try writeHistoryTurn(&failed_encoded.writer, failed_turn);
    try std.testing.expect(std.mem.find(u8, failed_encoded.written(), "\"terminal_reason\":\"failed\"") != null);
    var failed_parsed = try std.json.parseFromSlice(std.json.Value, alloc, failed_encoded.written(), .{});
    defer failed_parsed.deinit();
    const failed_decoded = try parseHistoryTurn(alloc, failed_parsed.value);
    defer session.freeHistoryTurn(alloc, failed_decoded);
    try std.testing.expectEqual(types.InterruptedTerminalReason.failed, failed_decoded.interrupted.terminal_reason);

    const zero_output =
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]}," ++
        "\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"run_command\"," ++
        "\"arguments_json\":\"{}\",\"provider_result\":null},\"completed_tool_names\":[]," ++
        "\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}";
    var zero_parsed = try std.json.parseFromSlice(std.json.Value, alloc, zero_output, .{});
    defer zero_parsed.deinit();
    const zero_turn = try parseHistoryTurn(alloc, zero_parsed.value);
    defer session.freeHistoryTurn(alloc, zero_turn);
    try std.testing.expect(zero_turn.interrupted.cancelled_command != null);
    try std.testing.expectEqual(types.InterruptedTerminalReason.cancelled, zero_turn.interrupted.terminal_reason);

    const invalid = [_][]const u8{
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"read_file\",\"arguments_json\":\"{}\",\"provider_result\":null},\"completed_tool_names\":[],\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"run_command\",\"arguments_json\":\"{}\",\"provider_result\":null},\"completed_tool_names\":[],\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null,\"future\":true}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":{\"id\":\"call\",\"name\":\"run_command\",\"arguments_json\":\"{}\",\"provider_result\":null},\"completed_tool_names\":[],\"terminal_reason\":\"failed\",\"cancelled_command\":{\"output_replay\":null,\"command_artifact_handle\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"stop\",\"images\":[]},\"assistant\":null,\"tool_call\":null,\"completed_tool_names\":[],\"terminal_reason\":\"future\"}",
    };
    for (invalid) |json| {
        var invalid_parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer invalid_parsed.deinit();
        try std.testing.expectError(
            error.InvalidSessionFormat,
            parseHistoryTurn(alloc, invalid_parsed.value),
        );
    }
}

fn expectStateEqual(expected: DurableSessionState, actual: DurableSessionState) !void {
    try std.testing.expectEqualStrings(expected.id, actual.id);
    try std.testing.expectEqualStrings(expected.origin_workspace_root, actual.origin_workspace_root);
    try std.testing.expectEqualStrings(expected.workspace_root, actual.workspace_root);
    try std.testing.expectEqual(expected.created_at_ms, actual.created_at_ms);
    try std.testing.expectEqual(expected.updated_at_ms, actual.updated_at_ms);
    try std.testing.expectEqualStrings(expected.conversation_language.view(), actual.conversation_language.view());
    try std.testing.expectEqualStrings(expected.preferences.model, actual.preferences.model);
    try std.testing.expectEqual(expected.preferences.provider, actual.preferences.provider);
    try std.testing.expectEqual(expected.preferences.effort, actual.preferences.effort);
    try std.testing.expectEqual(expected.preferences.fast_mode, actual.preferences.fast_mode);
    try std.testing.expectEqual(expected.context_history_start, actual.context_history_start);
    try std.testing.expectEqual(expected.total_input_tokens, actual.total_input_tokens);
    try std.testing.expectEqual(expected.total_output_tokens, actual.total_output_tokens);
    try std.testing.expectEqual(expected.subagent_child, actual.subagent_child);
    try expectPermissionStateEqual(expected.permission_state, actual.permission_state);
    try std.testing.expectEqual(expected.last_subagent_work_id != null, actual.last_subagent_work_id != null);
    if (expected.last_subagent_work_id) |work_id| {
        try std.testing.expectEqualStrings(work_id, actual.last_subagent_work_id.?);
    }
    try std.testing.expectEqual(expected.history.len, actual.history.len);
    for (expected.history, actual.history) |expected_turn, actual_turn| {
        try expectHistoryTurnEqual(expected_turn, actual_turn);
    }
}

fn expectPermissionStateEqual(
    expected: session_permission_state.State,
    actual: session_permission_state.State,
) !void {
    try std.testing.expectEqual(expected.version, actual.version);
    try std.testing.expectEqual(expected.next_generation, actual.next_generation);
    try std.testing.expectEqual(expected.rules.items.len, actual.rules.items.len);
    for (expected.rules.items, actual.rules.items) |expected_rule, actual_rule| {
        try std.testing.expectEqual(expected_rule.id, actual_rule.id);
        try std.testing.expectEqual(expected_rule.key.kind, actual_rule.key.kind);
        try std.testing.expectEqualSlices(u8, &expected_rule.key.digest, &actual_rule.key.digest);
        try std.testing.expectEqualSlices(u8, expected_rule.key.canonical, actual_rule.key.canonical);
        try std.testing.expectEqualStrings(expected_rule.display_identity, actual_rule.display_identity);
        try std.testing.expectEqual(expected_rule.decision, actual_rule.decision);
        try std.testing.expectEqual(expected_rule.generation, actual_rule.generation);
    }
}

fn expectHistoryTurnEqual(expected: session.HistoryTurn, actual: session.HistoryTurn) !void {
    try std.testing.expectEqual(std.meta.activeTag(expected), std.meta.activeTag(actual));
    switch (expected) {
        .compacted_summary => |entry| {
            try std.testing.expectEqualSlices(u8, entry.summary, actual.compacted_summary.summary);
            try std.testing.expectEqual(entry.removed_turn_count, actual.compacted_summary.removed_turn_count);
            try std.testing.expectEqual(entry.compaction_count, actual.compacted_summary.compaction_count);
            try std.testing.expectEqual(
                @as(usize, 0),
                actual.compacted_summary.permission_feedback.len,
            );
        },
        .assistant => |entry| {
            const got = actual.assistant;
            try expectUserTurnEqual(entry.user, got.user);
            try std.testing.expectEqualSlices(u8, entry.assistant, got.assistant);
            try expectExecutionMemoryEqual(entry.execution, got.execution);
        },
        .interrupted => |entry| {
            const got = actual.interrupted;
            try expectUserTurnEqual(entry.user, got.user);
            try expectOptionalBytesEqual(entry.assistant, got.assistant);
            try std.testing.expectEqual(entry.tool_call != null, got.tool_call != null);
            if (entry.tool_call) |call| try expectToolCallEqual(call, got.tool_call.?);
            try std.testing.expectEqual(entry.completed_tool_names.len, got.completed_tool_names.len);
            for (entry.completed_tool_names, got.completed_tool_names) |name, got_name| {
                try std.testing.expectEqualSlices(u8, name, got_name);
            }
            try expectExecutionMemoryEqual(entry.execution, got.execution);
            try std.testing.expectEqualDeep(entry.cancelled_command, got.cancelled_command);
            try std.testing.expectEqual(entry.terminal_reason, got.terminal_reason);
        },
    }
}

fn expectExecutionMemoryEqual(expected: session.ExecutionMemory, actual: session.ExecutionMemory) !void {
    try std.testing.expectEqual(expected.turn_summary, actual.turn_summary);
    try std.testing.expectEqual(expected.steering.len, actual.steering.len);
    for (expected.steering, actual.steering) |steering, got_steering| {
        try std.testing.expectEqualSlices(u8, steering.text, got_steering.text);
        try expectOptionalBytesEqual(steering.assistant_prefix, got_steering.assistant_prefix);
        try std.testing.expectEqual(steering.after_tool_step_count, got_steering.after_tool_step_count);
    }
    try std.testing.expectEqual(expected.tool_steps.len, actual.tool_steps.len);
    for (expected.tool_steps, actual.tool_steps) |step, got_step| {
        try expectOptionalBytesEqual(step.assistant, got_step.assistant);
        try std.testing.expectEqual(step.tool_calls.len, got_step.tool_calls.len);
        for (step.tool_calls, got_step.tool_calls) |call, got_call| try expectToolCallEqual(call, got_call);
        try std.testing.expectEqual(step.tool_results.len, got_step.tool_results.len);
        for (step.tool_results, got_step.tool_results) |result, got_result| {
            try std.testing.expectEqualSlices(u8, result.tool_call_id, got_result.tool_call_id);
            try std.testing.expectEqualSlices(u8, result.tool_name, got_result.tool_name);
            try std.testing.expectEqual(result.status, got_result.status);
            try std.testing.expectEqualSlices(u8, result.output, got_result.output);
            try expectOptionalBytesEqual(result.output_handle, got_result.output_handle);
            try expectOptionalBytesEqual(result.preview, got_result.preview);
            try std.testing.expectEqual(result.output_bytes, got_result.output_bytes);
            try std.testing.expectEqual(result.stored_output_bytes, got_result.stored_output_bytes);
            try std.testing.expectEqual(result.truncated, got_result.truncated);
            try std.testing.expectEqual(result.provider_native, got_result.provider_native);
            try std.testing.expectEqual(result.review_feedback, got_result.review_feedback);
            try std.testing.expectEqual(result.created_at_ms, got_result.created_at_ms);
        }
    }
    try std.testing.expectEqual(expected.files.len, actual.files.len);
    for (expected.files, actual.files) |file, got_file| {
        try std.testing.expectEqualSlices(u8, file.path, got_file.path);
        try expectOptionalBytesEqual(file.new_path, got_file.new_path);
        try std.testing.expectEqualSlices(u8, file.tool_call_id, got_file.tool_call_id);
        try std.testing.expectEqualSlices(u8, file.tool_name, got_file.tool_name);
        try std.testing.expectEqual(file.action, got_file.action);
        try std.testing.expectEqual(file.status, got_file.status);
        try std.testing.expectEqual(file.model_view_covers_full_file, got_file.model_view_covers_full_file);
        try std.testing.expectEqual(file.stale, got_file.stale);
    }
}

fn expectUserTurnEqual(expected: session.UserTurn, actual: session.UserTurn) !void {
    try std.testing.expectEqualSlices(u8, expected.text, actual.text);
    try expectOptionalBytesEqual(expected.work_id, actual.work_id);
    try std.testing.expectEqual(expected.images.len, actual.images.len);
    for (expected.images, actual.images) |image, got| {
        try std.testing.expectEqual(image.id, got.id);
        try std.testing.expectEqualSlices(u8, image.path, got.path);
        try std.testing.expectEqualSlices(u8, image.media_type, got.media_type);
        try expectOptionalBytesEqual(image.snapshot_path, got.snapshot_path);
        try expectOptionalBytesEqual(image.snapshot_sha256, got.snapshot_sha256);
        try expectOptionalBytesEqual(image.inline_data, got.inline_data);
        try expectOptionalBytesEqual(image.source_ref, got.source_ref);
    }
}

fn expectToolCallEqual(expected: session.ToolCall, actual: session.ToolCall) !void {
    try std.testing.expectEqualSlices(u8, expected.id, actual.id);
    try std.testing.expectEqualSlices(u8, expected.name, actual.name);
    try std.testing.expectEqualSlices(u8, expected.arguments_json, actual.arguments_json);
    try expectOptionalBytesEqual(expected.provider_result, actual.provider_result);
    try std.testing.expectEqual(expected.persistedProvenance(), actual.persistedProvenance());
}

fn expectOptionalBytesEqual(expected: anytype, actual: @TypeOf(expected)) !void {
    try std.testing.expectEqual(expected != null, actual != null);
    if (expected) |bytes| try std.testing.expectEqualSlices(u8, bytes, actual.?);
}

test "durable image snapshots serialize as session-relative locators" {
    const alloc = std.testing.allocator;
    var images = [_]session.ImageAttachment{.{
        .id = 1,
        .path = @constCast("/Users/private/source.png"),
        .media_type = @constCast("image/png"),
        .snapshot_path = @constCast("/tmp/fx/sessions/session-id/images/image-1-deadbeef.bin"),
        .snapshot_sha256 = @constCast("0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"),
    }};
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("[Image #1]"), .images = &images },
        .assistant = @constCast("done"),
    } };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();

    try writeHistoryTurn(&encoded.writer, turn);

    try std.testing.expect(std.mem.find(
        u8,
        encoded.written(),
        "/tmp/fx/sessions/session-id/images",
    ) == null);
    try std.testing.expect(std.mem.find(
        u8,
        encoded.written(),
        "\"snapshot_path\":\"images/image-1-deadbeef.bin\"",
    ) != null);
}

test "inline image bytes round trip through the history turn codec" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-bytes";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(png, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    var images = [_]session.ImageAttachment{
        .{
            .id = 2,
            .path = @constCast("inline://image-2"),
            .media_type = @constCast("image/png"),
            .snapshot_sha256 = @constCast(&digest_hex),
            .inline_data = @constCast(png),
            .source_ref = @constCast("host:original"),
        },
        .{
            .id = 3,
            .path = @constCast("inline://image-3"),
            .media_type = @constCast("image/png"),
            .source_ref = @constCast("host:deferred"),
        },
    };
    const turn: session.HistoryTurn = .{ .assistant = .{
        .user = .{ .text = @constCast("look [Image #2]\n[Image #3]"), .images = &images },
        .assistant = @constCast("done"),
    } };
    for ([_]bool{ false, true }) |raw| {
        var encoded: std.Io.Writer.Allocating = .init(alloc);
        defer encoded.deinit();
        var blobs: std.ArrayList([]const u8) = .empty;
        defer blobs.deinit(alloc);
        if (raw) {
            try writeHistoryTurnWithImageBlobs(&encoded.writer, turn, .{ .alloc = alloc, .items = &blobs });
            try std.testing.expect(std.mem.find(u8, encoded.written(), "\"inline_blob\":0") != null);
            try std.testing.expect(std.mem.find(u8, encoded.written(), "\"inline_data\"") == null);
            try std.testing.expectEqual(@as(usize, 1), blobs.items.len);
            try std.testing.expectEqualStrings(png, blobs.items[0]);
        } else {
            try writeHistoryTurn(&encoded.writer, turn);
            try std.testing.expect(std.mem.find(u8, encoded.written(), "\"inline_data\":{") != null);
        }
        try std.testing.expect(std.mem.find(u8, encoded.written(), "\"snapshot_path\":null") != null);
        try std.testing.expect(std.mem.find(u8, encoded.written(), "\"source_ref\":\"host:original\"") != null);

        var parsed_value = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
        defer parsed_value.deinit();
        var reader = ImageBlobReader{ .blobs = blobs.items };
        const decoded = try parseHistoryTurnWithImageBlobs(alloc, parsed_value.value, if (raw) &reader else null);
        defer types.freeHistoryTurn(alloc, decoded);
        try expectUserTurnEqual(turn.assistant.user, decoded.assistant.user);
        try std.testing.expect(decoded.assistant.user.images[0].inline_data.?.ptr != images[0].inline_data.?.ptr);
        try std.testing.expect(decoded.assistant.user.images[0].source_ref.?.ptr != images[0].source_ref.?.ptr);
        try std.testing.expect(reader.consumedAll());
    }
}

test "the image window keeps the newest images that fit, and drops every older one" {
    const window: ImageWindow = .{ .max_images = 3, .max_bytes = 100 };
    try std.testing.expectEqual(@as(usize, 0), window.oldestOutside(&.{}));
    try std.testing.expectEqual(@as(usize, 0), window.oldestOutside(&.{ 10, 20, 30 }));
    // Three images at most: the oldest of four leaves.
    try std.testing.expectEqual(@as(usize, 1), window.oldestOutside(&.{ 10, 20, 30, 40 }));
    // 100 bytes at most: 60 does not fit beside 40 and 30, so it and the
    // 5 before it leave, though 5 alone would fit.
    try std.testing.expectEqual(@as(usize, 2), window.oldestOutside(&.{ 5, 60, 30, 40 }));
    // An image already dropped keeps every older one out.
    try std.testing.expectEqual(@as(usize, 2), window.oldestOutside(&.{ 10, null, 30, 40 }));
    // An image larger than the whole window leaves too.
    try std.testing.expectEqual(@as(usize, 1), window.oldestOutside(&.{101}));
}

test "a dropped image parses only as a name without bytes" {
    const alloc = std.testing.allocator;
    const digest = "\"" ++ text_utils.repeat("a", image_name_len) ++ "\"";
    const prefix = "{\"text\":\"[Image #1]\",\"images\":[{\"id\":1,\"path\":\"inline://image-1\",\"media_type\":\"image/png\",\"snapshot_path\":null,\"snapshot_sha256\":";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, prefix ++ digest ++ ",\"dropped\":true}]}", .{});
    defer parsed.deinit();
    const user = try parseUserTurn(alloc, parsed.value, .{});
    defer types.freeUserTurn(alloc, user);
    try std.testing.expect(user.images[0].droppedFromSession());
    for ([_][]const u8{
        prefix ++ digest ++ ",\"dropped\":false}]}",
        prefix ++ "\"not-a-digest\",\"dropped\":true}]}",
        prefix ++ "null,\"dropped\":true}]}",
        prefix ++ digest ++ ",\"dropped\":true,\"inline_data\":\"iVBORw0KGgo=\"}]}",
    }) |json| {
        var invalid = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer invalid.deinit();
        try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, invalid.value, .{}));
    }
}

test "parseUserTurn snapshot_path follows libfx_kernel build option" {
    const alloc = std.testing.allocator;
    const digest = text_utils.repeat("b", image_name_len);
    const json = "{\"text\":\"[Image #1]\",\"images\":[{\"id\":1,\"path\":\"inline://image-1\",\"media_type\":\"image/png\",\"snapshot_path\":\"/Users/example/snap.bin\",\"snapshot_sha256\":\"" ++ digest ++ "\"}]}";
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
    defer parsed.deinit();
    if (comptime build_options.libfx_kernel) {
        try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, parsed.value, .{}));
    } else {
        const user = try parseUserTurn(alloc, parsed.value, .{});
        defer types.freeUserTurn(alloc, user);
        try std.testing.expectEqualStrings("/Users/example/snap.bin", user.images[0].snapshot_path.?);
    }
}

test "inline image parsing rejects missing digest and mismatched bytes" {
    const alloc = std.testing.allocator;
    const png = "\x89PNG\r\n\x1a\ninline-bytes";
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(png, &digest, .{});
    const digest_hex = std.fmt.bytesToHex(digest, .lower);
    const wrong_digest = text_utils.repeat("0", Sha256.digest_length * 2);

    const Template = struct {
        snapshot_sha256: ?[]const u8,
        media_type: []const u8,
        bytes: []const u8,
    };
    const cases = [_]Template{
        // Inline bytes without their digest cannot be verified at request time.
        .{ .snapshot_sha256 = null, .media_type = "image/png", .bytes = png },
        // Bytes must sniff to the declared media type.
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/jpeg", .bytes = png },
        // Empty and un sniffable payloads are not images.
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/png", .bytes = "" },
        .{ .snapshot_sha256 = &digest_hex, .media_type = "image/png", .bytes = "plain text" },
        // A digest mismatch alone does not fail the codec parse (the payload
        // envelope covers integrity), but the bytes must stay image-shaped.
        .{ .snapshot_sha256 = wrong_digest, .media_type = "image/png", .bytes = png },
    };
    const expect_failure = [_]bool{ true, true, true, true, false };
    for (cases, expect_failure) |case, should_fail| {
        var images = [_]session.ImageAttachment{.{
            .id = 1,
            .path = @constCast("inline://image-1"),
            .media_type = @constCast(case.media_type),
            .snapshot_sha256 = if (case.snapshot_sha256) |value| @constCast(value) else null,
            .inline_data = @constCast(case.bytes),
            .source_ref = @constCast("host:original"),
        }};
        const turn: session.HistoryTurn = .{ .assistant = .{
            .user = .{ .text = @constCast("[Image #1]"), .images = &images },
            .assistant = @constCast("done"),
        } };
        for ([_]bool{ false, true }) |raw| {
            var encoded: std.Io.Writer.Allocating = .init(alloc);
            defer encoded.deinit();
            var blobs: std.ArrayList([]const u8) = .empty;
            defer blobs.deinit(alloc);
            if (raw) {
                try writeHistoryTurnWithImageBlobs(&encoded.writer, turn, .{ .alloc = alloc, .items = &blobs });
            } else {
                try writeHistoryTurn(&encoded.writer, turn);
            }
            var parsed_value = try std.json.parseFromSlice(std.json.Value, alloc, encoded.written(), .{});
            defer parsed_value.deinit();
            var reader = ImageBlobReader{ .blobs = blobs.items };
            if (should_fail) {
                try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurnWithImageBlobs(alloc, parsed_value.value, if (raw) &reader else null));
            } else {
                const decoded = try parseHistoryTurnWithImageBlobs(alloc, parsed_value.value, if (raw) &reader else null);
                types.freeHistoryTurn(alloc, decoded);
            }
        }
    }
}

test "codec structural helpers enforce exact objects and required strings" {
    const alloc = std.testing.allocator;

    var unknown_key = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"known\":\"value\",\"unexpected\":true}",
        .{},
    );
    defer unknown_key.deinit();
    try std.testing.expectError(
        error.InvalidSessionFormat,
        exactObject(unknown_key.value, &.{"known"}),
    );

    var non_string = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"known\":1}",
        .{},
    );
    defer non_string.deinit();
    const non_string_object = try exactObject(non_string.value, &.{"known"});
    try std.testing.expectError(
        error.InvalidSessionFormat,
        requireString(non_string_object, "known"),
    );

    var valid = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"known\":\"value\"}",
        .{},
    );
    defer valid.deinit();
    const valid_object = try exactObject(valid.value, &.{"known"});
    try std.testing.expectEqualStrings("value", try requireString(valid_object, "known"));
}

test "default ultrafast state writes the legacy-compatible preference shape" {
    const alloc = std.testing.allocator;
    const state = DurableSessionState{
        .id = @constCast("legacy-compatible"),
        .origin_workspace_root = @constCast("/workspace"),
        .workspace_root = @constCast("/workspace"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("test/model"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
    };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"ultrafast_mode\"") == null);

    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try std.testing.expect(!decoded.preferences.ultrafast_mode);
}

test "recovery checkpoint round trips while legacy state stays absent" {
    const alloc = std.testing.allocator;
    const checkpoint = RecoveryCheckpoint{
        .turn_id = 42,
        .user = .{ .text = @constCast("keep working") },
        .assistant_source = @constCast("partial answer"),
        .cause = .response_interrupted,
        .action = .continuing_response,
        .tool_state = .confirmed,
        .authority = .{
            .provider = .codex,
            .model = @constCast("gpt-5.4-mini"),
            .credential_source = .chatgpt_subscription,
            .credential_identity = credential_authority.derive(
                .chatgpt_subscription,
                "acct_1",
            ),
        },
        .requested_fast_mode = true,
        .fast_mode = true,
        .requested_ultrafast_mode = true,
        .ultrafast_mode = true,
        .max_provider_attempts = 10,
        .consumed_provider_attempts = 4,
        .outstanding_reservation = true,
    };
    const state = DurableSessionState{
        .id = @constCast("session-recovery"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .provider = .codex,
            .model = @constCast("gpt-5.4-mini"),
            .effort = .auto,
            .fast_mode = false,
            .ultrafast_mode = true,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .recovery_checkpoint = checkpoint,
    };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"requested_ultrafast_mode\":true") != null);
    try std.testing.expect(std.mem.find(u8, encoded.written(), "\"ultrafast_mode\":true") != null);
    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);

    const restored = decoded.recovery_checkpoint.?;
    try std.testing.expectEqual(@as(u64, 42), restored.turn_id);
    try std.testing.expectEqualStrings("keep working", restored.user.text);
    try std.testing.expectEqualStrings("partial answer", restored.assistant_source);
    try std.testing.expectEqual(types.ModelRecoveryCause.response_interrupted, restored.cause);
    try std.testing.expectEqual(types.ModelRecoveryAction.continuing_response, restored.action);
    try std.testing.expectEqual(RecoveryToolState.confirmed, restored.tool_state);
    try std.testing.expectEqual(model_provider.ProviderId.codex, restored.authority.provider);
    try std.testing.expectEqualStrings("gpt-5.4-mini", restored.authority.model);
    try std.testing.expectEqual(types.CredentialSource.chatgpt_subscription, restored.authority.credential_source.?);
    try std.testing.expect(restored.authority.credential_identity != null);
    try std.testing.expectEqual(model_provider.ProviderId.codex, decoded.preferences.provider);
    try std.testing.expect(restored.requested_fast_mode);
    try std.testing.expect(restored.fast_mode);
    try std.testing.expect(restored.requested_ultrafast_mode);
    try std.testing.expect(restored.ultrafast_mode);
    try std.testing.expect(decoded.preferences.ultrafast_mode);
    try std.testing.expectEqual(@as(usize, 4), restored.consumed_provider_attempts);
    try std.testing.expect(restored.outstanding_reservation);

    const legacy =
        "{\"id\":\"legacy\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"openai/gpt-test\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    var legacy_source = std.Io.Reader.fixed(legacy);
    var legacy_state = try decodeState(alloc, &legacy_source, .{});
    defer legacy_state.deinit(alloc);
    try std.testing.expectEqual(model_provider.ProviderId.gateway, legacy_state.preferences.provider);
    try std.testing.expect(!legacy_state.preferences.ultrafast_mode);
    try std.testing.expectEqual(@as(?RecoveryCheckpoint, null), legacy_state.recovery_checkpoint);
}

test "recovery checkpoint accepts the exact composer byte limit" {
    const alloc = std.testing.allocator;
    const prompt = try alloc.alloc(u8, 8 * 1024 * 1024);
    defer alloc.free(prompt);
    @memset(prompt, 'x');
    const checkpoint = RecoveryCheckpoint{
        .turn_id = 1,
        .user = .{ .text = prompt },
        .assistant_source = @constCast(""),
        .cause = .network_interrupted,
        .action = .retrying_request,
        .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 0,
    };
    var encoded_out: std.Io.Writer.Allocating = .init(alloc);
    defer encoded_out.deinit();
    try writeRecoveryCheckpoint(&encoded_out.writer, checkpoint);
    const encoded = encoded_out.written();
    try std.testing.expect(encoded.len > prompt.len);
    try std.testing.expect(encoded.len <= max_recovery_checkpoint_bytes);
    try std.testing.expect(std.mem.find(u8, encoded, "\"requested_ultrafast_mode\"") == null);
    try std.testing.expect(std.mem.find(u8, encoded, "\"ultrafast_mode\"") == null);
    var parsed = try std.json.parseFromSlice(std.json.Value, alloc, encoded, .{});
    defer parsed.deinit();
    var decoded = try parseRecoveryCheckpoint(alloc, parsed.value);
    defer decoded.deinit(alloc);
    try std.testing.expect(!decoded.requested_ultrafast_mode);
    try std.testing.expect(!decoded.ultrafast_mode);
}

test "session permission state round trips while legacy state stays empty" {
    const alloc = std.testing.allocator;
    const key = try session_permission_state.RuleKey.init(
        .command,
        "command\x00/workspace\x00git status",
    );
    var empty_permission_state: session_permission_state.State = .{};
    defer empty_permission_state.deinit(alloc);
    var applied = try session_permission_state.apply(
        alloc,
        empty_permission_state,
        .{ .set = .{
            .key = key,
            .display_identity = "git status in /workspace",
            .decision = .deny,
            .expected_generation = null,
        } },
    );
    var permission_state = applied.takeApplied() orelse
        return error.TestExpectedAppliedState;
    defer permission_state.deinit(alloc);

    const state = DurableSessionState{
        .id = @constCast("session-permission-state"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .permission_state = permission_state,
    };
    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    var source = std.Io.Reader.fixed(encoded.written());
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    try std.testing.expectEqual(
        session_permission_state.StateDecision.deny,
        session_permission_state.decide(decoded.permission_state, key),
    );

    const legacy =
        "{\"id\":\"legacy-permission-state\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":2,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"openai/gpt-test\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}";
    var legacy_source = std.Io.Reader.fixed(legacy);
    var legacy_state = try decodeState(alloc, &legacy_source, .{});
    defer legacy_state.deinit(alloc);
    try std.testing.expectEqual(@as(usize, 0), legacy_state.permission_state.rules.items.len);
}

test "recovery checkpoint rejects an outstanding attempt beyond its budget" {
    const invalid = DurableSessionState{
        .id = @constCast("session-recovery"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .model = @constCast("openai/gpt-test"),
            .effort = .auto,
            .fast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .recovery_checkpoint = .{
            .turn_id = 1,
            .user = .{ .text = @constCast("prompt") },
            .assistant_source = @constCast(""),
            .cause = .network_interrupted,
            .action = .retrying_request,
            .authority = .{ .provider = .gateway, .model = @constCast("openai/gpt-test") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 1,
            .consumed_provider_attempts = 1,
            .outstanding_reservation = true,
        },
    };
    try std.testing.expectError(error.InvalidDurableField, validateState(invalid));
}

test "permission state schema two round trips before activation" {
    const alloc = std.testing.allocator;
    var state: session_permission_state.State = .{
        .version = session_permission_state.schema_version,
        .next_generation = 2,
    };
    defer state.deinit(alloc);
    const key = try session_permission_state.commandKeyV2(
        alloc,
        "git status",
        "/workspace",
        "foreground",
        "macos",
    );
    try state.rules.append(alloc, .{
        .id = .{ .value = 1 },
        .key = key,
        .display_identity = try alloc.dupe(u8, "git status"),
        .decision = .deny,
        .generation = 1,
    });

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try writePermissionState(&encoded.writer, state);
    var json = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        encoded.written(),
        .{},
    );
    defer json.deinit();
    var decoded = try parsePermissionState(alloc, json.value);
    defer decoded.deinit(alloc);

    try std.testing.expectEqual(session_permission_state.schema_version, decoded.version);
    try std.testing.expectEqual(@as(usize, 1), decoded.rules.items.len);
    try std.testing.expectEqual(session_permission_state.StateDecision.deny, session_permission_state.decide(decoded, key));
}

test "an old session's usage field is skipped in its place, and the rest loads" {
    const alloc = std.testing.allocator;
    const state_json =
        \\{"id":"usage-state","origin_workspace_root":"/workspace","workspace_root":"/workspace","created_at_ms":1,"updated_at_ms":2,
        \\"conversation_language":"en","preferences":{"model":"test/model","effort":"auto","fast_mode":false},"history":[],"total_input_tokens":0,"total_output_tokens":0,
        \\"usage":{"billing":"complete","api_duration_complete":true,"wall_duration_complete":true,"code_complete":true,"next_sequence":2,"settled_through_sequence":1,
        \\"api_duration_ms":10,"wall_duration_ms":20,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0,"lines_added":0,"lines_removed":0,
        \\"models":[{"model":"test/model","first_sequence":1,"total_cost":1,"input_tokens":10,"output_tokens":3,"cache_read_tokens":2,"cache_write_tokens":0,"billable_web_search_calls":0}],"pending":[]},
        \\"last_subagent_work_id":"legacy-work"}
    ;
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(a: Allocator, bytes: []const u8) !void {
            var source = std.Io.Reader.fixed(bytes);
            var decoded = try decodeState(a, &source, .{});
            defer decoded.deinit(a);
            try std.testing.expectEqualStrings("legacy-work", decoded.last_subagent_work_id.?);
        }
    }.check, .{state_json});

    // A new save leaves the field out.
    var source = std.Io.Reader.fixed(state_json);
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    var saved: std.Io.Writer.Allocating = .init(alloc);
    defer saved.deinit();
    try encodeState(decoded, &saved.writer);
    try std.testing.expect(std.mem.find(u8, saved.written(), "\"usage\"") == null);

    // The field still has to be where it always was.
    const misplaced = try std.mem.replaceOwned(u8, alloc, state_json, "\"last_subagent_work_id\":\"legacy-work\"}", "\"last_subagent_work_id\":\"legacy-work\",\"usage\":null}");
    defer alloc.free(misplaced);
    var misplaced_source = std.Io.Reader.fixed(misplaced);
    try std.testing.expectError(error.InvalidSessionFormat, decodeState(alloc, &misplaced_source, .{}));
}

test "durable session optional fields handle fuzzed ownership paths" {
    try std.testing.fuzz({}, fuzzDurableSessionOptionalFields, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"id\":\"session\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0}",
        "{\"id\":\"session\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"context_history_start\":0,\"last_subagent_work_id\":\"work\"}",
        "{\"id\":\"session\",\"origin_workspace_root\":\"/tmp/origin\",\"workspace_root\":\"/tmp/current\",\"created_at_ms\":1,\"updated_at_ms\":1,\"conversation_language\":\"en\",\"preferences\":{\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false},\"history\":[],\"total_input_tokens\":0,\"total_output_tokens\":0,\"last_subagent_work_id\":\"work\",\"context_history_start\":0}",
        "",
        "{}",
        "{\"last_subagent_work_id\":null}",
        "{\"usage\":null,\"last_subagent_work_id\":\"work\"}",
        "{\"last_subagent_work_id\":\"work\",\"usage\":null}",
    }) ++ @import("fuzz_corpus").session_optional_fields.*) });
}

test "every saved input of the session_optional_fields fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_optional_fields, session_optional_fields_buffer_bytes);
}

test "per-turn work provenance parser handles fuzzed ownership paths" {
    // The fourth to sixth seeds hold context notes (schema 11, D93) and a
    // saved runtime context (schema 12, D94).
    try std.testing.fuzz({}, fuzzWorkProvenanceHistoryTurn, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[],\"work_id\":\"work-1\"},\"assistant\":\"reply\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"reply\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[],\"work_id\":\"\"}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"reply\",\"execution\":{\"schema_version\":11,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"<scoped-rules from=\\\"sub/AGENTS.md\\\" scope=\\\"sub\\\">\\nR\\n</scoped-rules>\",\"after_tool_step_count\":0,\"sources\":[{\"path\":\"/w/sub/AGENTS.md\",\"stamp\":7}]}],\"turn_summary\":null}}",
        "{\"kind\":\"assistant\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"assistant\":\"reply\",\"execution\":{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"<fx-skill-used>\\nnote\\n</fx-skill-used>\",\"after_tool_step_count\":0}],\"runtime_context\":[\"<fx-turn-context>\\ngit_branch: main\\n</fx-turn-context>\",\"Runtime context: permission mode is auto.\"],\"turn_summary\":null}}",
        "{\"kind\":\"interrupted\",\"user\":{\"text\":\"prompt\",\"images\":[]},\"execution\":{\"schema_version\":12,\"tool_steps\":[],\"files\":[],\"steering\":[],\"context_notes\":[{\"text\":\"n\",\"after_tool_step_count\":1,\"sources\":[{\"path\":\"\",\"stamp\":0}]}],\"runtime_context\":[],\"turn_summary\":null}}",
        "",
        "{}",
    }) ++ @import("fuzz_corpus").session_work_provenance.*) });
}

test "every saved input of the session_work_provenance fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_work_provenance, session_work_provenance_buffer_bytes);
}

const session_codec_append_answered_running_buffer_bytes = 512;

test "appendAnsweredRunning preserves counts, matching results, and consumed prefix on fuzzed inputs" {
    try std.testing.fuzz({}, fuzzAppendAnsweredRunning, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "",
        "\x01\x03\x02\x01\x00\x00\x00\x01\x00\x01\x01\x01\x01\x02\x00\x00\x00",
        "\x00\x04\x03\x02\x01\x00\x01\x01\x01\x01\x02\x01\x00\x03\x00\x01\x02",
    }) ++ @import("fuzz_corpus").session_codec_append_answered_running.*) });
}

test "every saved input of the session_codec_append_answered_running fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_codec_append_answered_running, session_codec_append_answered_running_buffer_bytes);
}

fn fuzzAppendAnsweredRunning(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input_arena = std.heap.ArenaAllocator.init(alloc);
    defer input_arena.deinit();
    const ia = input_arena.allocator();

    var raw: [session_codec_append_answered_running_buffer_bytes]u8 = undefined;
    const bytes = raw[0..smith.slice(&raw)];
    const Plan = struct {
        data: []const u8,
        at: usize = 0,
        fn byte(self: *@This()) u8 {
            if (self.at >= self.data.len) return 0;
            defer self.at += 1;
            return self.data[self.at];
        }
        fn below(self: *@This(), n: usize) usize {
            return self.byte() % n;
        }
    };
    var plan: Plan = .{ .data = bytes };

    const id_pool = [_][]const u8{ "c0", "c1", "c2", "c3", "c4", "c5", "c6", "c7" };
    const recorded_only = (plan.byte() & 1) != 0;
    const entry_count = plan.below(17);
    const prefix_count = plan.below(9);
    const rep_count = plan.below(9);
    const prior_count = plan.below(3);

    const prior_template = try ia.alloc(types.ToolExecutionStep, prior_count);
    for (prior_template, 0..) |*step, i| {
        const pid = try ia.print("prior_{d}", .{i});
        const pcalls = try ia.alloc(types.ToolCall, 1);
        pcalls[0] = .{ .id = pid, .name = "exa_search", .arguments_json = "{}" };
        const presults = try ia.alloc(types.PersistedToolResult, 1);
        presults[0] = answeredResult(pid, "exa_search", .{ .failed = false, .output = "ok" });
        step.* = .{ .assistant = null, .tool_calls = pcalls, .tool_results = presults };
    }
    var exec: types.ExecutionMemory = .{
        .tool_steps = try types.dupeToolExecutionSteps(alloc, prior_template),
    };
    defer types.freeExecutionMemory(alloc, exec);

    const entries = try ia.alloc(AnsweredRunning, entry_count);
    for (entries) |*entry| {
        const id = id_pool[plan.below(id_pool.len)];
        const name = if ((plan.byte() & 1) == 0) "exa_search" else "shell";
        const has_rec = (plan.byte() & 1) != 0;
        const failed = (plan.byte() & 1) != 0;
        const out_start = plan.below(bytes.len + 1);
        const out_end = out_start + plan.below(@min(bytes.len - out_start + 1, 16));
        entry.* = .{
            .call = .{ .id = id, .name = name, .arguments_json = "{}" },
            .recorded = if (has_rec) .{ .failed = failed, .output = bytes[out_start..out_end] } else null,
        };
    }

    const represented = try ia.alloc([]const u8, rep_count);
    for (represented) |*id| id.* = id_pool[plan.below(id_pool.len)];

    const prefixes = try ia.alloc(RunningPrefix, prefix_count);
    var cursor: usize = 0;
    var prev_text: []const u8 = "";
    for (prefixes) |*prefix| {
        const span = @min(entry_count - cursor + 1, 5);
        cursor += plan.below(span);
        const start = plan.below(bytes.len + 1);
        const end = start + plan.below(@min(bytes.len - start + 1, 12));
        const piece = bytes[start..end];
        const text = if ((plan.byte() & 1) == 0)
            try std.mem.concat(ia, u8, &.{ prev_text, piece })
        else
            piece;
        prev_text = text;
        prefix.* = .{ .first = cursor, .text = text };
    }

    var expected_ids: std.ArrayList([]const u8) = .empty;
    for (entries) |entry| {
        if (containsCallId(represented, entry.call.id)) continue;
        if (recorded_only and entry.recorded == null) continue;
        try expected_ids.append(ia, entry.call.id);
    }
    var last_consumed: []const u8 = "";
    for (prefixes) |prefix| {
        if (prefix.first < entry_count) last_consumed = prefix.text;
    }

    const res = try appendAnsweredRunning(alloc, &exec, entries, represented, prefixes, recorded_only);
    try std.testing.expectEqual(expected_ids.items.len, res.count);
    if (res.count == 0) {
        try std.testing.expectEqual(@as(usize, 0), res.consumed_prefix.len);
        try std.testing.expectEqual(prior_count, exec.tool_steps.len);
    } else {
        try @import("fuzz_seed").expectEqualEscaped(last_consumed, res.consumed_prefix);
        try std.testing.expect(exec.tool_steps.len > prior_count);
    }
    for (0..prior_count) |i| {
        try std.testing.expectEqualStrings(prior_template[i].tool_calls[0].id, exec.tool_steps[i].tool_calls[0].id);
    }
    var seen: usize = 0;
    for (exec.tool_steps[prior_count..]) |step| {
        try std.testing.expect(step.tool_calls.len > 0);
        try std.testing.expectEqual(step.tool_calls.len, step.tool_results.len);
        for (step.tool_calls, step.tool_results) |call, result| {
            try std.testing.expect(!containsCallId(represented, call.id));
            try std.testing.expectEqualStrings(call.id, result.tool_call_id);
            try std.testing.expectEqualStrings(expected_ids.items[seen], call.id);
            seen += 1;
        }
    }
    try std.testing.expectEqual(expected_ids.items.len, seen);
}

/// The most bytes of an input that `fuzzExecutionSchemaVersions` reads. A saved
/// input past it reads as empty.
const session_codec_execution_schema_versions_buffer_bytes = 512;

test "session_codec_execution_schema_versions round-trips durable tool results across schema versions 10 through current on fuzzed inputs" {
    try std.testing.fuzz({}, fuzzExecutionSchemaVersions, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "",
        "\x05\x00\x00\x00\x00\x00\x01\x01\x00\x02\x00\x00",
        "\x05\x01\x01\x01\x01\x02\x01\x00\x03\x02\x01\x00",
    }) ++ @import("fuzz_corpus").session_codec_execution_schema_versions.*) });
}

test "every saved input of the session_codec_execution_schema_versions fuzz target starts with the length of the bytes it holds, within its buffer" {
    try @import("fuzz_seed").expectSavedSlicesWithin(@import("fuzz_corpus").session_codec_execution_schema_versions, session_codec_execution_schema_versions_buffer_bytes);
}

fn fuzzExecutionSchemaVersions(_: void, smith: *std.testing.Smith) !void {
    const alloc = std.testing.allocator;
    var input_arena = std.heap.ArenaAllocator.init(alloc);
    defer input_arena.deinit();
    const ia = input_arena.allocator();

    var raw: [session_codec_execution_schema_versions_buffer_bytes]u8 = undefined;
    const bytes = raw[0..smith.slice(&raw)];
    const Plan = struct {
        data: []const u8,
        at: usize = 0,
        fn byte(self: *@This()) u8 {
            if (self.at >= self.data.len) return 0;
            defer self.at += 1;
            return self.data[self.at];
        }
        fn below(self: *@This(), n: usize) usize {
            return self.byte() % n;
        }
        fn flag(self: *@This()) bool {
            return (self.byte() & 1) != 0;
        }
        fn nextU16(self: *@This()) u16 {
            return @as(u16, self.byte()) | (@as(u16, self.byte()) << 8);
        }
        fn ascii(self: *@This(), arena: Allocator, min_len: usize, max_len: usize) ![]u8 {
            const len = min_len + self.below(max_len - min_len + 1);
            const out = try arena.alloc(u8, len);
            for (out) |*ch| ch.* = 33 + @as(u8, @intCast(self.below(94)));
            return out;
        }
        fn durable(self: *@This(), arena: Allocator, max_len: usize) ![]u8 {
            if (self.data.len == 0) return arena.dupe(u8, "");
            const start = self.below(self.data.len + 1);
            const len = self.below(@min(self.data.len - start + 1, max_len + 1));
            return arena.dupe(u8, self.data[start .. start + len]);
        }
    };
    var plan: Plan = .{ .data = bytes };

    const version_count: usize = @intCast(current_execution_schema_version - 10 + 1);
    const target_version: u64 = 10 + @as(u64, @intCast(plan.below(version_count)));
    const as_checkpoint = plan.flag();
    const as_interrupted = plan.flag();

    const tool_names = [_][]const u8{ "read_file", "shell", "write_file", "glob_files" };
    const valid_args = [_][]const u8{
        "{}",
        "{\"path\":\"a.txt\"}",
        "{\"action\":\"run\",\"command\":\"echo ok\"}",
        "{\"limit\":2,\"ok\":true}",
    };

    const step_count = 1 + plan.below(3);
    const steps = try ia.alloc(session.ToolExecutionStep, step_count);
    for (steps, 0..) |*step, si| {
        const assistant = if (plan.flag()) try plan.durable(ia, 24) else null;
        const call_count = 1 + plan.below(3);
        const calls = try ia.alloc(session.ToolCall, call_count);
        const results = try ia.alloc(session.PersistedToolResult, call_count);
        for (0..call_count) |ci| {
            const id = try ia.print("c_{d}_{d}", .{ si, ci });
            const name = try ia.dupe(u8, tool_names[plan.below(tool_names.len)]);
            const args = valid_args[plan.below(valid_args.len)];
            calls[ci] = .{
                .id = id,
                .name = name,
                .arguments_json = args,
                .provenance = if (plan.flag()) .provider_executed else .fx_local,
                .provider_result = if (plan.flag()) try plan.durable(ia, 16) else null,
                .provenance_known = plan.flag(),
            };

            const status: session.PersistedToolStatus = if (plan.flag()) .failure else .success;
            const provider_native = plan.flag();
            const review_feedback = status == .failure and !provider_native and plan.flag();
            const output = try plan.durable(ia, 32);
            const output_handle = if (plan.flag()) try plan.durable(ia, 16) else null;
            const preview = if (plan.flag()) try plan.durable(ia, 16) else null;
            const fb_count = plan.below(3);
            const perm_fb = try ia.alloc([]u8, fb_count);
            for (perm_fb) |*item| item.* = try plan.durable(ia, 16);

            var tool_images: []types.ToolImage = &.{};
            var tool_image_handle: ?[]u8 = null;
            switch (plan.below(3)) {
                1 => tool_image_handle = try plan.durable(ia, 16),
                2 => {
                    const img_count = 1 + plan.below(2);
                    const imgs = try ia.alloc(types.ToolImage, img_count);
                    for (imgs) |*img| {
                        const source_ref = if (plan.flag()) try plan.ascii(ia, 1, 24) else null;
                        img.* = .{
                            .data = @constCast(test_tiny_png_base64),
                            .mime_type = @constCast("image/png"),
                            .source_ref = source_ref,
                        };
                    }
                    tool_images = imgs;
                },
                else => {},
            }

            results[ci] = .{
                .tool_images = tool_images,
                .tool_image_handle = tool_image_handle,
                .tool_call_id = id,
                .tool_name = name,
                .status = status,
                .output = output,
                .output_handle = output_handle,
                .preview = preview,
                .output_bytes = plan.nextU16(),
                .stored_output_bytes = plan.nextU16(),
                .truncated = plan.flag(),
                .provider_native = provider_native,
                .review_feedback = review_feedback,
                .created_at_ms = @as(i64, plan.nextU16()) - 1000,
                .permission_feedback = perm_fb,
            };
        }
        step.* = .{
            .assistant = assistant,
            .tool_calls = calls,
            .tool_results = results,
        };
    }

    var context_notes: []types.PersistedContextNote = &.{};
    if (target_version == 11 or (target_version > 11 and plan.flag())) {
        const note_count = 1 + plan.below(3);
        const notes = try ia.alloc(types.PersistedContextNote, note_count);
        var cursor: usize = 0;
        for (notes) |*note| {
            cursor += plan.below(step_count - cursor + 1);
            const note_text = try plan.durable(ia, 24);
            const src_count = plan.below(3);
            const sources = try ia.alloc(types.ContextNoteSource, src_count);
            for (sources) |*src| {
                const path = try plan.ascii(ia, 1, 24);
                src.* = .{ .path = path, .stamp = plan.nextU16() };
            }
            note.* = .{
                .text = note_text,
                .after_tool_step_count = cursor,
                .sources = sources,
            };
        }
        context_notes = notes;
    }

    var runtime_context: ?[][]u8 = null;
    if (target_version == 12 or (target_version > 12 and plan.flag())) {
        const ctx_count = 1 + plan.below(3);
        const texts = try ia.alloc([]u8, ctx_count);
        for (texts) |*text| text.* = try plan.ascii(ia, 1, 32);
        runtime_context = texts;
    }

    var toolbox_menu: ?types.SavedToolboxMenu = null;
    var toolbox_noted: ?types.ToolboxNoted = null;
    if (target_version == 13 or (target_version > 13 and plan.flag())) {
        const kind = plan.below(3);
        if (kind == 0 or kind == 2) {
            const menu_text = try plan.durable(ia, 24);
            toolbox_menu = .{ .text = menu_text, .entries_hash = plan.nextU16() };
        }
        if (kind == 1 or kind == 2) {
            toolbox_noted = .{ .entries_hash = plan.nextU16(), .compaction_count = plan.below(8) };
        }
    }

    var turn_effort: ?types.ReasoningEffort = null;
    var effort_update: ?types.ReasoningEffort = null;
    if (target_version == 14 or (target_version > 14 and plan.flag())) {
        const efforts = [_]types.ReasoningEffort{
            .auto,
            types.ReasoningEffort.literal("low"),
            types.ReasoningEffort.literal("medium"),
            types.ReasoningEffort.literal("high"),
        };
        const kind = plan.below(3);
        if (kind == 0 or kind == 2) turn_effort = efforts[plan.below(efforts.len)];
        if (kind == 1 or kind == 2) effort_update = efforts[plan.below(efforts.len)];
    }

    var sent_rules: ?types.SavedSentRules = null;
    if (target_version == current_execution_schema_version) {
        const workspace_root = try plan.durable(ia, 24);
        const instructions = try plan.durable(ia, 32);
        const copy_count = plan.below(3);
        const copies = try ia.alloc(types.SavedRuleCopy, copy_count);
        for (copies) |*copy| {
            const path = try plan.durable(ia, 24);
            const text = if (plan.flag()) try plan.durable(ia, 24) else null;
            copy.* = .{
                .path = path,
                .stamp = plan.nextU16(),
                .text = text,
                .seeded = plan.flag(),
            };
        }
        sent_rules = .{
            .workspace_root = workspace_root,
            .instructions = instructions,
            .copies = copies,
            .compaction_count = plan.below(16),
        };
    }

    const execution: session.ExecutionMemory = .{
        .tool_steps = steps,
        .context_notes = context_notes,
        .runtime_context = runtime_context,
        .toolbox_menu = toolbox_menu,
        .toolbox_noted = toolbox_noted,
        .turn_effort = turn_effort,
        .effort_update = effort_update,
        .sent_rules = sent_rules,
    };

    var tag_buf: [64]u8 = undefined;
    const tag = try std.mem.print(&tag_buf, "\"schema_version\":{d},\"tool_steps\":[", .{target_version});

    var encoded: std.Io.Writer.Allocating = .init(ia);
    var reencoded: std.Io.Writer.Allocating = .init(ia);

    if (as_checkpoint) {
        const checkpoint: RecoveryCheckpoint = .{
            .turn_id = 1 + plan.nextU16(),
            .user = .{ .text = @constCast("prompt") },
            .assistant_source = @constCast("partial"),
            .execution = execution,
            .cause = .response_interrupted,
            .action = .continuing_response,
            .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
            .requested_fast_mode = false,
            .fast_mode = false,
            .max_provider_attempts = 3,
            .consumed_provider_attempts = 1,
        };
        try writeRecoveryCheckpoint(&encoded.writer, checkpoint);
        try std.testing.expect(std.mem.find(u8, encoded.written(), tag) != null);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ia, encoded.written(), .{ .allocate = .alloc_always });
        var decoded = try parseRecoveryCheckpoint(alloc, parsed);
        defer decoded.deinit(alloc);
        try expectFullExecutionMemoryEqual(execution, decoded.execution);
        try writeRecoveryCheckpoint(&reencoded.writer, decoded);
        try std.testing.expectEqualSlices(u8, encoded.written(), reencoded.written());
        if (target_version == current_execution_schema_version) {
            parsed.object.getPtr("execution").?.object.getPtr("schema_version").?.* = .{ .integer = @intCast(current_execution_schema_version + 1) };
            try std.testing.expectError(error.InvalidSessionFormat, parseRecoveryCheckpoint(alloc, parsed));
        }
    } else {
        const turn: session.HistoryTurn = if (as_interrupted) .{ .interrupted = .{
            .user = .{ .text = @constCast("prompt") },
            .execution = execution,
        } } else .{ .assistant = .{
            .user = .{ .text = @constCast("prompt") },
            .assistant = @constCast("done"),
            .execution = execution,
        } };
        try writeHistoryTurn(&encoded.writer, turn);
        try std.testing.expect(std.mem.find(u8, encoded.written(), tag) != null);
        const parsed = try std.json.parseFromSliceLeaky(std.json.Value, ia, encoded.written(), .{ .allocate = .alloc_always });
        const decoded = try parseHistoryTurn(alloc, parsed);
        defer session.freeHistoryTurn(alloc, decoded);
        const decoded_exec = switch (decoded) {
            .assistant => |entry| entry.execution,
            .interrupted => |entry| entry.execution,
            else => return error.TestUnexpectedResult,
        };
        try expectFullExecutionMemoryEqual(execution, decoded_exec);
        try writeHistoryTurn(&reencoded.writer, decoded);
        try std.testing.expectEqualSlices(u8, encoded.written(), reencoded.written());
        if (target_version == current_execution_schema_version) {
            parsed.object.getPtr("execution").?.object.getPtr("schema_version").?.* = .{ .integer = @intCast(current_execution_schema_version + 1) };
            try std.testing.expectError(error.InvalidSessionFormat, parseHistoryTurn(alloc, parsed));
        }
    }
}

/// The most bytes of an input that `fuzzWorkProvenanceHistoryTurn` reads. A saved input past it
/// reads as empty.
const session_work_provenance_buffer_bytes = 4096;

fn fuzzWorkProvenanceHistoryTurn(_: void, smith: *std.testing.Smith) !void {
    var buffer: [session_work_provenance_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var parsed = std.json.parseFromSlice(
        std.json.Value,
        std.testing.allocator,
        buffer[0..len],
        .{ .allocate = .alloc_always },
    ) catch return;
    defer parsed.deinit();
    const turn = parseHistoryTurn(std.testing.allocator, parsed.value) catch return;
    session.freeHistoryTurn(std.testing.allocator, turn);
}

/// The most bytes of an input that `fuzzDurableSessionOptionalFields` reads. A saved input past it
/// reads as empty.
const session_optional_fields_buffer_bytes = 8192;

fn fuzzDurableSessionOptionalFields(_: void, smith: *std.testing.Smith) !void {
    var buffer: [session_optional_fields_buffer_bytes]u8 = undefined;
    const len: usize = @intCast(smith.slice(&buffer));
    var source = std.Io.Reader.fixed(buffer[0..len]);
    var state = decodeState(std.testing.allocator, &source, .{
        .max_history_turns = 8,
        .max_value_bytes = buffer.len,
    }) catch return;
    state.deinit(std.testing.allocator);
}

test "a recovery checkpoint saved with the old system_resumed cause loads as a lost connection" {
    const alloc = std.testing.allocator;
    const state = DurableSessionState{
        .id = @constCast("session-old-wake"),
        .origin_workspace_root = @constCast("/tmp/origin"),
        .workspace_root = @constCast("/tmp/current"),
        .created_at_ms = 1,
        .updated_at_ms = 2,
        .conversation_language = session.ConversationLanguage.literal("en"),
        .preferences = .{
            .provider = .gateway,
            .model = @constCast("zai/glm-5.2"),
            .effort = .auto,
            .fast_mode = false,
            .ultrafast_mode = false,
        },
        .history = &.{},
        .total_input_tokens = 0,
        .total_output_tokens = 0,
        .recovery_checkpoint = .{
            .turn_id = 7,
            .user = .{ .text = @constCast("keep working") },
            .assistant_source = @constCast(""),
            .cause = .connectivity_lost,
            .action = .waiting_for_connectivity,
            .tool_state = .confirmed,
            .authority = .{
                .provider = .gateway,
                .model = @constCast("zai/glm-5.2"),
                .credential_source = .ai_gateway_api_key,
            },
            .requested_fast_mode = false,
            .fast_mode = false,
            .requested_ultrafast_mode = false,
            .ultrafast_mode = false,
            .max_provider_attempts = 10,
            .consumed_provider_attempts = 1,
            .outstanding_reservation = false,
        },
    };

    var encoded: std.Io.Writer.Allocating = .init(alloc);
    defer encoded.deinit();
    try encodeState(state, &encoded.writer);
    const current = "\"cause\":\"connectivity_lost\"";
    const old = try std.mem.replaceOwned(u8, alloc, encoded.written(), current, "\"cause\":\"system_resumed\"");
    defer alloc.free(old);
    try std.testing.expect(std.mem.find(u8, old, "\"cause\":\"system_resumed\"") != null);

    var source = std.Io.Reader.fixed(old);
    var decoded = try decodeState(alloc, &source, .{});
    defer decoded.deinit(alloc);
    const restored = decoded.recovery_checkpoint.?;
    try std.testing.expectEqual(types.ModelRecoveryCause.connectivity_lost, restored.cause);
    try std.testing.expectEqual(types.ModelRecoveryAction.waiting_for_connectivity, restored.action);
    try std.testing.expectEqual(@as(u64, 7), restored.turn_id);
}

test "recovery checkpoint image and tool source refs round trip with independent ownership" {
    const alloc = std.testing.allocator;
    const png = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+jP0cAAAAASUVORK5CYII=";
    const pixels = image_data.testPngHeader(1, 1);
    var attachments = [_]types.ImageAttachment{
        .{
            .id = 1,
            .path = @constCast("inline://image-1"),
            .media_type = @constCast("image/png"),
            .inline_data = @constCast(&pixels),
            .snapshot_sha256 = @constCast("digest"),
            .source_ref = @constCast("host:original"),
        },
        .{
            .id = 2,
            .path = @constCast("inline://image-2"),
            .media_type = @constCast("image/jpeg"),
            .source_ref = @constCast("host:large"),
        },
    };
    var tool_images = [_]types.ToolImage{
        .{ .data = @constCast(png), .mime_type = @constCast("image/png"), .source_ref = @constCast("host:copy") },
        .{ .data = @constCast(""), .mime_type = @constCast("image/jpeg"), .source_ref = @constCast("host:large") },
    };
    var results = [_]types.PersistedToolResult{.{
        .tool_call_id = @constCast("recover"),
        .tool_name = @constCast("host_image"),
        .status = .success,
        .output = @constCast("image result"),
        .output_bytes = 12,
        .stored_output_bytes = 12,
        .tool_images = &tool_images,
    }};
    var calls = [_]types.ToolCall{.{ .id = "recover", .name = "host_image", .arguments_json = @constCast("{}") }};
    var steps = [_]types.ToolExecutionStep{.{ .tool_calls = &calls, .tool_results = &results }};
    const checkpoint: RecoveryCheckpoint = .{
        .turn_id = 1,
        .user = .{ .text = @constCast("inspect"), .images = &attachments },
        .assistant_source = @constCast("partial"),
        .execution = .{ .tool_steps = &steps },
        .cause = .response_interrupted,
        .action = .continuing_response,
        .authority = .{ .provider = .gateway, .model = @constCast("test/model") },
        .requested_fast_mode = false,
        .fast_mode = false,
        .max_provider_attempts = 3,
        .consumed_provider_attempts = 1,
    };
    var bytes_out: std.Io.Writer.Allocating = .init(alloc);
    defer bytes_out.deinit();
    try writeRecoveryCheckpoint(&bytes_out.writer, checkpoint);
    const bytes = bytes_out.written();
    try std.testing.expect(std.mem.find(u8, bytes, "\"sourceRef\"") == null);
    try std.testing.checkAllAllocationFailures(testing_allocator.no_resize, struct {
        fn check(a: Allocator, encoded: []const u8) !void {
            var parsed = try std.json.parseFromSlice(std.json.Value, a, encoded, .{});
            defer parsed.deinit();
            var decoded = try parseRecoveryCheckpoint(a, parsed.value);
            defer decoded.deinit(a);
            var copy = try decoded.dupe(a);
            defer copy.deinit(a);
            decoded.user.images[0].source_ref.?[0] = 'X';
            decoded.execution.tool_steps[0].tool_results[0].tool_images[0].source_ref.?[0] = 'X';
            try std.testing.expectEqualStrings("host:original", copy.user.images[0].source_ref.?);
            try std.testing.expectEqualStrings("host:large", copy.user.images[1].source_ref.?);
            try std.testing.expectEqualStrings("inline://image-2", copy.user.images[1].path);
            try std.testing.expect(copy.user.images[1].inline_data == null);
            try std.testing.expect(copy.user.images[1].snapshot_path == null);
            try std.testing.expect(copy.user.images[1].snapshot_sha256 == null);
            const images = copy.execution.tool_steps[0].tool_results[0].tool_images;
            try std.testing.expectEqualStrings("host:copy", images[0].source_ref.?);
            try std.testing.expectEqualStrings("host:large", images[1].source_ref.?);
            try std.testing.expectEqualStrings("", images[1].data);
            try std.testing.expectEqual(@as(u8, 2), copy.version);
        }
    }.check, .{bytes});
}

test "persisted image source refs reject malformed metadata and preserve the byte bound" {
    const alloc = std.testing.allocator;
    var user = try std.json.parseFromSlice(std.json.Value, alloc, "{\"text\":\"inspect\",\"images\":[{\"id\":1,\"path\":\"inline://image-1\",\"media_type\":\"image/png\",\"source_ref\":\"host:original\"}]}", .{});
    defer user.deinit();
    var tools = try std.json.parseFromSlice(std.json.Value, alloc, "[{\"type\":\"image\",\"mimeType\":\"image/png\",\"source_ref\":\"host:original\"}]", .{});
    defer tools.deinit();
    const invalid = [_]std.json.Value{
        .null,
        .{ .integer = 7 },
        .{ .string = "" },
        .{ .string = "host\x00bad" },
        .{ .string = "host\nbad" },
        .{ .string = "host\x1fbad" },
        .{ .string = "host\x7fbad" },
        .{ .string = "\xff" },
        .{ .string = text_utils.repeat("r", 513) },
    };
    const user_ref = user.value.object.getPtr("images").?.array.items[0].object.getPtr("source_ref").?;
    const tool_ref = tools.value.array.items[0].object.getPtr("source_ref").?;
    for (invalid) |value| {
        user_ref.* = value;
        tool_ref.* = value;
        try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, user.value, .{}));
        try std.testing.expectError(error.InvalidSourceRef, parsePersistedToolImages(alloc, tools.value.array.items));
    }
    const boundary = text_utils.repeat("é", 256);
    user_ref.* = .{ .string = boundary };
    tool_ref.* = .{ .string = boundary };
    const decoded_user = try parseUserTurn(alloc, user.value, .{});
    defer session.freeUserTurn(alloc, decoded_user);
    const decoded_tools = try parsePersistedToolImages(alloc, tools.value.array.items);
    defer types.freeToolImages(alloc, decoded_tools);
    try std.testing.expectEqualStrings(boundary, decoded_user.images[0].source_ref.?);
    try std.testing.expectEqualStrings(boundary, decoded_tools[0].source_ref.?);
    try std.testing.expectEqualStrings("", decoded_tools[0].data);
}

test "ultrafast durable preference requires a bool when present" {
    const alloc = std.testing.allocator;
    var parsed = try std.json.parseFromSlice(
        std.json.Value,
        alloc,
        "{\"provider\":\"gateway\",\"model\":\"test/model\",\"effort\":\"auto\",\"fast_mode\":false,\"ultrafast_mode\":\"true\"}",
        .{},
    );
    defer parsed.deinit();
    if (parse_preferences(alloc, parsed.value)) |preferences| {
        var owned = preferences;
        owned.deinit(alloc);
        return error.TestUnexpectedResult;
    } else |err| {
        try std.testing.expect(err == error.InvalidSessionFormat or err == error.InvalidDurableField);
    }
}

test "parseRecoveryCheckpointWithImages frees route_model when v1 route_provider is invalid" {
    const alloc = std.testing.allocator;
    const base = "{\"version\":1,\"turn_id\":1,\"user\":{\"text\":\"hi\",\"images\":[]},\"assistant_source\":\"\",\"execution\":{\"schema_version\":3,\"tool_steps\":[],\"files\":[]},\"cause\":\"response_interrupted\",\"action\":\"continuing_response\",\"tool_state\":\"uncertain\",\"route_model\":\"test/model\",\"route_provider\":";
    const tail = ",\"requested_fast_mode\":false,\"fast_mode\":false,\"max_provider_attempts\":3,\"consumed_provider_attempts\":0,\"outstanding_reservation\":false}";
    for ([_][]const u8{ "\"\"", "\"bad provider\"", "123" }) |provider_json| {
        const json = try alloc.print("{s}{s}{s}", .{ base, provider_json, tail });
        defer alloc.free(json);
        var parsed = try std.json.parseFromSlice(std.json.Value, alloc, json, .{});
        defer parsed.deinit();
        try std.testing.expectError(error.InvalidDurableField, parseRecoveryCheckpointWithImages(alloc, parsed.value, .{}));
    }
}

test "ImageResolver enforces total resolved byte cap including repeats" {
    const alloc = std.testing.allocator;
    const png_header = "\x89\x50\x4e\x47\x0d\x0a\x1a\x0a\x00\x00\x00\x0d\x49\x48\x44\x52\x00\x00\x00\x01\x00\x00\x00\x01\x08\x04\x00\x00\x00\xb5\x1c\x0c\x02\x00\x00\x00\x0b\x49\x44\x41\x54\x78\xda\x63\xfc\xff\x1f\x00\x03\x03\x02\x00\xef\xa3\x3f\x47\x00\x00\x00\x00\x49\x45\x4e\x44\xae\x42\x60\x82";
    var staged: StagedImages = .{};
    defer staged.deinit(alloc);

    const defaults: ImageResolver = .{ .alloc = alloc, .staged = &staged };
    try std.testing.expectEqual(max_staged_image_bytes, defaults.max_resolved_bytes);

    const a_buf = try alloc.alloc(u8, 100);
    @memset(a_buf, 1);
    @memcpy(a_buf[0..png_header.len], png_header);
    const a_name = imageNameOf(a_buf);
    try staged.add(alloc, a_name, a_buf);

    const b_buf = try alloc.alloc(u8, 100);
    @memset(b_buf, 2);
    @memcpy(b_buf[0..png_header.len], png_header);
    const b_name = imageNameOf(b_buf);
    try staged.add(alloc, b_name, b_buf);

    const c_buf = try alloc.alloc(u8, 70);
    @memset(c_buf, 3);
    @memcpy(c_buf[0..png_header.len], png_header);
    const c_name = imageNameOf(c_buf);
    try staged.add(alloc, c_name, c_buf);

    const missing_name = imageNameOf("missing");
    var resolver: ImageResolver = .{
        .alloc = alloc,
        .staged = &staged,
        .max_resolved_bytes = 400,
    };
    defer resolver.deinit();

    const r1 = (try resolver.resolve(alloc, a_name, 100)).?;
    defer alloc.free(r1);
    const r2 = (try resolver.resolve(alloc, b_name, 100)).?;
    defer alloc.free(r2);
    try std.testing.expectEqual(@as(?[]u8, null), try resolver.resolve(alloc, missing_name, 50));
    try std.testing.expectEqual(@as(?usize, 50), resolver.missing.get(missing_name));
    try std.testing.expectEqual(@as(usize, 200), resolver.resolved_bytes);

    // Repeated resolves succeed up to the total cap; exceeding it fails without updating totals.
    const r3 = (try resolver.resolve(alloc, a_name, 100)).?;
    defer alloc.free(r3);
    const r4 = (try resolver.resolve(alloc, a_name, 100)).?;
    defer alloc.free(r4);
    try std.testing.expectEqual(@as(usize, 400), resolver.resolved_bytes);
    try std.testing.expectError(error.InvalidSessionFormat, resolver.resolve(alloc, a_name, 100));
    try std.testing.expectError(error.InvalidSessionFormat, resolver.resolve(alloc, c_name, 70));
    try std.testing.expectEqual(@as(usize, 400), resolver.resolved_bytes);

    // Both user and tool image parsers propagate the cap failure without leaking earlier items.
    const user_json = try alloc.print(
        "{{\"text\":\"hi\",\"images\":[{{\"id\":1,\"path\":\"inline://1\",\"media_type\":\"image/png\",\"snapshot_path\":null,\"snapshot_sha256\":\"{s}\",\"inline_ref\":\"{s}\",\"inline_size\":100}},{{\"id\":2,\"path\":\"inline://2\",\"media_type\":\"image/png\",\"snapshot_path\":null,\"snapshot_sha256\":\"{s}\",\"inline_ref\":\"{s}\",\"inline_size\":100}}]}}",
        .{ &a_name, &a_name, &a_name, &a_name },
    );
    defer alloc.free(user_json);
    var parsed_user = try std.json.parseFromSlice(std.json.Value, alloc, user_json, .{});
    defer parsed_user.deinit();
    var user_resolver: ImageResolver = .{ .alloc = alloc, .staged = &staged, .max_resolved_bytes = 150 };
    defer user_resolver.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseUserTurn(alloc, parsed_user.value, .{ .names = &user_resolver }));

    const tool_json = try alloc.print(
        "[{{\"type\":\"image\",\"mimeType\":\"image/png\",\"inline_ref\":\"{s}\",\"inline_size\":100}},{{\"type\":\"image\",\"mimeType\":\"image/png\",\"inline_ref\":\"{s}\",\"inline_size\":100}}]",
        .{ &a_name, &a_name },
    );
    defer alloc.free(tool_json);
    var parsed_tools = try std.json.parseFromSlice(std.json.Value, alloc, tool_json, .{});
    defer parsed_tools.deinit();
    var tool_resolver: ImageResolver = .{ .alloc = alloc, .staged = &staged, .max_resolved_bytes = 150 };
    defer tool_resolver.deinit();
    try std.testing.expectError(error.InvalidSessionFormat, parseToolImages(alloc, parsed_tools.value.array.items, .{ .names = &tool_resolver }));
}
