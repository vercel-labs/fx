//! Token Pass is Vercel's monthly credit for a small set of featured
//! open-weight models. AI Gateway serves them through the `token-pass`
//! provider and bills them to the team's Token Pass credit while it lasts,
//! whatever credential the request uses. See
//! https://vercel.com/docs/ai-gateway/token-pass.
//!
//! AI Gateway marks each model a team's Token Pass pays for with
//! `token_pass: true` in the coding-agent model catalog, and only for a team
//! with an active pass, so fx keeps no list of its own. fx learns that a team
//! has Token Pass from those marks, from the credits endpoint, which it asks
//! when a session starts, and from a response that names `token-pass` as the
//! provider that served it. Until then, and for a team without Token Pass, fx
//! shows nothing about Token Pass. This file imports only the standard
//! library and `durable_model.zig`; `token_pass_team.zig` holds what the
//! process knows of its team.
const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const durable_model = @import("../shared/durable_model.zig");

/// The model an AI Gateway session starts on when the team has Token Pass
/// and nothing else chose the model.
pub const default_model = "deepseek/deepseek-v4.1-flash";

/// What fx says when it starts a session on `default_model`.
pub const default_model_notice = "Token Pass is active, so fx uses " ++ default_model ++ ". Change it with /model.";

/// What fx says when it moves a session off `default_model` because the
/// team has no Token Pass; `{s}` is the model it moves to.
pub const not_active_notice_format = "Token Pass is not active, so fx uses {s}. Change it with /model.";

/// What fx says when it starts a session on `default_model` for a team whose
/// Token Pass credit is used up. The team keeps its pass, and AI Gateway
/// credit pays for the model until `reset_day`. Caller owns the result.
pub fn usedUpModelNotice(alloc: std.mem.Allocator, reset_day: ?ResetDay) std.mem.Allocator.Error![]u8 {
    const tail = ", so AI Gateway credit pays for " ++ default_model ++ ". Change it with /model.";
    if (reset_day) |day| return fmt_rt.allocPrint(alloc, "Token Pass credit is used up until {s}" ++ tail, .{&day});
    return alloc.dupe(u8, "Token Pass credit is used up" ++ tail);
}

/// A day as `YYYY-MM-DD`.
pub const ResetDay = [10]u8;

/// What fx keeps of a team's Token Pass credit, without borrowed bytes:
/// whether it is used up, and the day it resets.
pub const CreditStatus = struct {
    used_up: bool = false,
    reset_day: ?ResetDay = null,
};

/// What a credits reply says about a team's Token Pass credit.
pub const Credit = struct {
    /// The credit left, as AI Gateway writes it.
    remaining: ?[]const u8 = null,
    /// When the credit resets, as AI Gateway writes it: an ISO 8601 time.
    resets_at: ?[]const u8 = null,

    /// Whether the credit is used up: AI Gateway reports none left. Credit
    /// fx cannot read is not used up.
    pub fn usedUp(self: Credit) bool {
        const raw = self.remaining orelse return false;
        const digits = if (std.mem.startsWith(u8, raw, "-")) raw[1..] else raw;
        if (digits.len == 0 or digits.len > 32) return false;
        for (digits) |byte| if (!std.ascii.isDigit(byte) and byte != '.') return false;
        const amount = std.fmt.parseFloat(f64, raw) catch return false;
        return amount <= 0;
    }

    /// The day the credit resets, in UTC, or null when `resets_at` does not
    /// start with a `YYYY-MM-DD` date.
    pub fn resetDay(self: Credit) ?ResetDay {
        const raw = self.resets_at orelse return null;
        if (raw.len < 10) return null;
        for (raw[0..10], 0..) |byte, index| {
            const ok = if (index == 4 or index == 7) byte == '-' else std.ascii.isDigit(byte);
            if (!ok) return null;
        }
        return raw[0..10].*;
    }

    pub fn status(self: Credit) CreditStatus {
        const used_up = self.usedUp();
        return .{ .used_up = used_up, .reset_day = if (used_up) self.resetDay() else null };
    }
};

/// The most Token Pass models fx keeps for a team, and the bytes their IDs
/// share. A team's pass pays for a handful of models; one ID may be as long as
/// any saved model ID (`durable_model.max_bytes`), and a mark past either
/// limit is dropped, and the trace says so.
const max_team_models = 64;
const max_team_model_bytes = 8 * 1024;

/// The models AI Gateway marks as paid by a team's Token Pass, in a fixed
/// buffer so any thread can take a copy without allocating. The IDs share
/// one pool, so a copy stays small however long one ID is.
pub const TeamModels = struct {
    bytes: [max_team_model_bytes]u8 = undefined,
    ends: [max_team_models]u16 = @splat(0),
    count: u8 = 0,

    /// Adds `id`. Returns false when the set is full, the pool has no room,
    /// or `id` is empty or longer than a saved model ID.
    pub fn add(self: *TeamModels, id: []const u8) bool {
        if (self.contains(id)) return true;
        if (self.count == max_team_models or id.len == 0 or id.len > durable_model.max_bytes) return false;
        const start = self.used();
        if (id.len > self.bytes.len - start) return false;
        @memcpy(self.bytes[start..][0..id.len], id);
        self.ends[self.count] = @intCast(start + id.len);
        self.count += 1;
        return true;
    }

    pub fn contains(self: *const TeamModels, id: []const u8) bool {
        for (0..self.count) |index| {
            if (std.ascii.eqlIgnoreCase(self.idAt(index), id)) return true;
        }
        return false;
    }

    fn used(self: *const TeamModels) usize {
        return if (self.count == 0) 0 else self.ends[self.count - 1];
    }

    fn idAt(self: *const TeamModels, index: usize) []const u8 {
        const start: usize = if (index == 0) 0 else self.ends[index - 1];
        return self.bytes[start..self.ends[index]];
    }
};

/// What fx knows of a team's Token Pass: whether the team has one, and the
/// models AI Gateway marks as paid by it.
pub const Team = struct {
    has_pass: bool = false,
    models: TeamModels = .{},

    /// Whether Token Pass credit pays for `model` for this team.
    pub fn paysFor(self: *const Team, model: []const u8) bool {
        return self.has_pass and self.models.contains(model);
    }
};

/// What AI Gateway last said about a team's Token Pass.
pub const Answer = enum { has_pass, no_pass };

/// The model a session starts on when nothing chose it: the Token Pass
/// default for a team with Token Pass, and `builtin_default` otherwise.
pub fn startModel(builtin_default: []const u8, has_pass: bool) []const u8 {
    return if (has_pass) default_model else builtin_default;
}

/// The start model for a session still on one of the two start models, or
/// null when it runs another model, which keeps its place. The caller
/// decides that nothing else chose the session's model.
pub fn startModelFor(current: []const u8, builtin_default: []const u8, has_pass: bool) ?[]const u8 {
    if (!std.mem.eql(u8, current, builtin_default) and !std.mem.eql(u8, current, default_model)) return null;
    return startModel(builtin_default, has_pass);
}

/// What the AI Gateway catalog of the team a session changes to says about
/// the model the change would use. AI Gateway marks a model only for a team
/// with an active pass, so the marks alone tell whether the team has one.
pub const TeamChange = struct {
    /// The catalog marks at least one model as paid by Token Pass.
    has_pass: bool,
    /// The catalog marks the model the change would use.
    pays_for_model: bool,
    /// The catalog marks `default_model`.
    pays_for_default: bool,
    /// The catalog lists fx's built-in AI Gateway default.
    lists_builtin_default: bool,
    /// The change would use `default_model`.
    model_is_default: bool,
    /// fx, not the user, put the session on `default_model`.
    fx_chose_default: bool,
    /// FX_MODEL names the model, which every change keeps.
    env_chose_model: bool,
};

pub const TeamChangeModel = enum { keep, pass_default, builtin_default };

/// The model a change of provider or team into or out of a team's Token
/// Pass runs the session on. On a team with a pass, a model the pass does
/// not pay for gives way to `default_model`, so the session spends Token
/// Pass credit, not AI Gateway credit. On a team without one, the
/// `default_model` fx chose gives way to the built-in default. A model the
/// user chose, with /model or FX_MODEL, keeps its place.
pub fn teamChangeModel(change: TeamChange) TeamChangeModel {
    if (change.env_chose_model) return .keep;
    if (change.has_pass) {
        return if (!change.pays_for_model and change.pays_for_default) .pass_default else .keep;
    }
    return if (change.fx_chose_default and change.model_is_default and change.lists_builtin_default) .builtin_default else .keep;
}

pub const Speeds = struct { fast_mode: bool, ultrafast_mode: bool };

/// What a new session's speeds come from: the settings', with the
/// environment's ultrafast mode, and the launch's speed flags over them.
pub const SpeedInputs = struct {
    settings: Speeds,
    /// `--fast` (true) or `--no-fast` (false); null for neither.
    fast_flag: ?bool = null,
    /// `--ultrafast` (true) or `--no-ultrafast` (false); null for neither.
    ultrafast_flag: ?bool = null,
};

/// The speeds a new session runs at, for the terminal's start model and
/// `fx acp`, by the rule `fx ask` applies (`cli_ask.zig`): the settings',
/// then each flag, and turning one speed on turns the other off. A session
/// on the Token Pass default (`token_pass_start`) runs at standard speed,
/// which is all Token Pass credit pays for, unless a flag set the speed.
/// Fast and ultrafast never run together: when both are on, ultrafast wins,
/// as a fresh launch has it (`StartupState.applyLaunchTurnOverrides`).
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
    // The settings can name both, such as `fast_mode` with FX_ULTRAFAST.
    if (speeds.ultrafast_mode) speeds.fast_mode = false;
    return speeds;
}

/// Whether fx offers Fast mode for a model that `supports_fast_mode`, where
/// `paid_by_pass` says the team's Token Pass pays for it. Token Pass credit
/// does not pay for Fast mode, so such a model offers none.
pub fn offersFastMode(paid_by_pass: bool, supports_fast_mode: bool) bool {
    return supports_fast_mode and !paid_by_pass;
}

/// How a credential names its team, for the saved answer.
const IdentityKind = enum {
    /// fx login: the account and the team it chose. Its token changes as it
    /// renews, so the token is not part of the identity.
    login,
    /// An AI Gateway API key, which belongs to one team.
    api_key,
    /// A Vercel OIDC token: the team and project its claims name. The token
    /// renews often, and its claims stay the same.
    oidc,
    /// A token fx cannot name across renewals, such as an OIDC token without
    /// those claims: named by its team alone, for one run, and fx saves no
    /// answer for it.
    session_token,
};

/// The length of an `identity`: hex of the first 16 bytes of a SHA-256.
pub const identity_len = 32;

/// A name for the credential's team that holds no secret: a hash of `kind`,
/// `subject` (the account ID for a login, the key for an API key, the team
/// and project for an OIDC token), and the team fx sends with requests.
/// Writes into `buf` and returns it.
pub fn identity(buf: *[identity_len]u8, kind: IdentityKind, subject: []const u8, team: ?[]const u8) []const u8 {
    var hash = std.crypto.hash.sha2.Sha256.init(.{});
    hash.update(@tagName(kind));
    hash.update(&.{0});
    hash.update(subject);
    hash.update(&.{0});
    hash.update(team orelse "");
    var digest: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    hash.final(&digest);
    buf.* = std.fmt.bytesToHex(digest[0 .. identity_len / 2].*, .lower);
    return buf;
}

/// The provider AI Gateway reports for a request Token Pass served.
const provider_slug = "token-pass";

/// Where a team buys Token Pass.
const purchase_url = "https://vercel.com/get/token-pass";

/// The dim line under the Vercel team notice for a team that AI Gateway says
/// has no active Token Pass.
/// "Vercel Token Pass" is an OSC 8 link to `purchase_url`, so the terminal
/// shows the name and not the address.
const offer_line = "Get \x1b]8;;" ++ purchase_url ++ "\x1b\\Vercel Token Pass\x1b]8;;\x1b\\" ++ offer_plans ++ ".";

/// Plain-text form of `offer_line` for CLI output where OSC 8 escapes are not
/// rendered.
const plain_offer_line = "Get Vercel Token Pass" ++ offer_plans ++ " (" ++ purchase_url ++ ").";

/// The plans and their monthly prices, as the offer names them after
/// "Vercel Token Pass".
const offer_plans = " for $5 a month, or Token Pass Plus for $20 a month";

/// Confirmation line when a team has an active Token Pass and no balance was
/// returned.
const active_line = "Vercel Token Pass is active.";

/// How a Token Pass login or team notice formats links.
const LinkStyle = enum { osc8, plain };

/// What fx shows under a Vercel login or team selection notice.
const TeamNotice = union(enum) {
    /// The team has an active Token Pass, with its raw remaining credit when
    /// AI Gateway returned one.
    active: ?[]const u8,
    /// The team has a Token Pass whose credit is used up, with the day it
    /// resets when AI Gateway returned one.
    used_up: ?ResetDay,
    /// AI Gateway explicitly said the team has no active Token Pass.
    offer,
    /// Neither `/credits` nor the model catalog proved Token Pass status.
    none,
};

/// Decides what Token Pass notice to show at login or team selection.
/// A credits reply from this run wins over catalog marks; a catalog without
/// marks proves nothing when `/credits` did not answer.
pub fn resolveTeamNotice(
    credits_answer: ?Answer,
    credit: Credit,
    catalog_has_marks: bool,
) TeamNotice {
    if (credits_answer) |answer| return switch (answer) {
        .has_pass => if (credit.usedUp()) .{ .used_up = credit.resetDay() } else .{ .active = credit.remaining },
        .no_pass => .offer,
    };
    if (catalog_has_marks) return .{ .active = null };
    return .none;
}

/// Formats a non-negative decimal credit string as `$X.XX` into `buf`, or
/// returns null when `raw` is not a plain finite dollar amount.
fn formatCreditAmount(buf: []u8, raw: []const u8) ?[]const u8 {
    if (raw.len == 0 or raw.len > 32) return null;
    var dots: usize = 0;
    var digits: usize = 0;
    for (raw) |byte| {
        if (std.ascii.isDigit(byte)) {
            digits += 1;
        } else if (byte == '.' and dots == 0) {
            dots += 1;
        } else {
            return null;
        }
    }
    if (digits == 0) return null;
    const amount = std.fmt.parseFloat(f64, raw) catch return null;
    if (!std.math.isFinite(amount) or amount < 0 or amount >= 1e12) return null;
    return std.mem.print(buf, "${d:.2}", .{amount}) catch null;
}

/// Formats `notice` for display, or returns null when nothing should be shown.
/// Caller owns the returned slice when non-null.
pub fn formatTeamNotice(
    alloc: std.mem.Allocator,
    notice: TeamNotice,
    link_style: LinkStyle,
) std.mem.Allocator.Error!?[]u8 {
    return switch (notice) {
        .active => |remaining| blk: {
            if (remaining) |raw| {
                var amount_buf: [32]u8 = undefined;
                if (formatCreditAmount(&amount_buf, raw)) |formatted| {
                    break :blk try fmt_rt.allocPrint(alloc, "Vercel Token Pass is active ({s} remaining).", .{formatted});
                }
            }
            break :blk try alloc.dupe(u8, active_line);
        },
        .used_up => |reset_day| if (reset_day) |day|
            try fmt_rt.allocPrint(alloc, "Vercel Token Pass credit is used up until {s}.", .{&day})
        else
            try alloc.dupe(u8, "Vercel Token Pass credit is used up."),
        .offer => try alloc.dupe(u8, switch (link_style) {
            .osc8 => offer_line,
            .plain => plain_offer_line,
        }),
        .none => null,
    };
}

/// The dashboard's Token Pass tab, which shows the remaining credit and the
/// reset date. Vercel fills in the signed-in team for `[team]`.
pub const dashboard_url = "https://vercel.com/d?to=%2F%5Bteam%5D%2F%7E%2Fai-gateway%2Ftoken-pass";

/// Whether `provider` is the one AI Gateway names for a request Token Pass
/// served.
pub fn isTokenPassProvider(provider: []const u8) bool {
    return std.ascii.eqlIgnoreCase(provider, provider_slug);
}

/// The reason AI Gateway gives for a provider attempt it skipped because the
/// team's Token Pass is used up for now: the same for a used-up 5-hour window
/// and a spent monthly pass.
const used_up_reason = "token_pass_exhausted";

/// Whether a provider attempt that AI Gateway skipped, as a reply's routing
/// names it, skipped Token Pass because the team's Token Pass is used up. AI
/// Gateway then serves the model from another provider on AI Gateway credit.
pub fn skippedAsUsedUp(provider: []const u8, reason: []const u8) bool {
    return isTokenPassProvider(provider) and std.mem.eql(u8, reason, used_up_reason);
}

const used_up_notice_lead = "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in ";

/// What fx says, once per session, about a reply that AI Gateway credit paid
/// for because the team's Token Pass is used up. The terminal app names its
/// /usage.
pub const used_up_notice = used_up_notice_lead ++ "/usage.";

/// `used_up_notice` for `fx ask` and ACP, which have no /usage.
pub const plain_used_up_notice = used_up_notice_lead ++ "fx usage.";

/// A call fx makes on its own during a session, beside the session's turns.
pub const SideCall = enum {
    /// The automatic permission review. It needs reliable structured tool
    /// calls within the reviewer's output budget.
    review,
    /// The session title, within a 128-token reply.
    title,
    /// The vision tool, which reads images for a model that cannot.
    vision,
};

/// The Token Pass model for each side call. The reviewer must return one
/// structured decision within its output budget and its 30-second deadline:
/// DeepSeek V4.1 Flash does, while GLM 5.3 Flash can spend the budget on
/// reasoning and GLM 5.3 can miss the deadline. GLM 5.3 Flash writes a title
/// well within 128 tokens and reads images, so it takes both of those calls.
fn sideCallModel(call: SideCall) []const u8 {
    return switch (call) {
        .review => "deepseek/deepseek-v4.1-flash",
        .title, .vision => "zai/glm-5.3-flash",
    };
}

/// The model for an AI Gateway side call: fx's Token Pass model for the call
/// when the team's Token Pass pays for both it and the session's model, so
/// the whole session stays on Token Pass credit, and `fallback_model`
/// otherwise.
pub fn modelForSideCall(call: SideCall, session_model: []const u8, fallback_model: []const u8, team: *const Team) []const u8 {
    const chosen = sideCallModel(call);
    return if (team.paysFor(session_model) and team.paysFor(chosen)) chosen else fallback_model;
}

/// The Token Pass model of another family that retries a summary a Token
/// Pass model could not write. Null when the team's Token Pass does not pay
/// for `primary` or for that model, which leaves the choice to the
/// compactor.
pub fn compactionFallback(primary: []const u8, team: *const Team) ?[]const u8 {
    if (!team.paysFor(primary)) return null;
    const fallback = if (std.ascii.startsWithIgnoreCase(primary, "zai/")) "deepseek/deepseek-v4.1-flash" else "zai/glm-5.3";
    return if (team.paysFor(fallback)) fallback else null;
}

/// What fx knows of the current team's Token Pass. `unknown` covers a team
/// without one and a team fx has not heard about yet.
pub const Status = enum { unknown, active };

/// The current credential's Token Pass status. It starts from the answer fx
/// saved for the team, turns active when AI Gateway says the team has Token
/// Pass, and back to unknown when it says the team has no active Token Pass.
/// Its owner resets it when the credential or the team changes. It is read
/// and written on the main thread only.
pub const Tracker = struct {
    status: Status = .unknown,

    /// A tracker that starts from the answer fx saved for the team.
    pub fn fromSaved(saved: ?Answer) Tracker {
        return .{ .status = if (saved == .has_pass) .active else .unknown };
    }

    pub fn hasPass(self: Tracker) bool {
        return self.status == .active;
    }

    /// Records that AI Gateway said the team has Token Pass: a credits reply
    /// with Token Pass credit, or a response Token Pass served. Returns true
    /// when the status changed.
    pub fn observeCredit(self: *Tracker) bool {
        return self.markActive();
    }

    /// Records that AI Gateway said the team has no active Token Pass: a
    /// credits reply with `token_pass: null`, or a request it denied for that
    /// reason. Returns true when the status changed.
    pub fn observeNoPass(self: *Tracker) bool {
        if (self.status == .unknown) return false;
        self.status = .unknown;
        return true;
    }

    fn markActive(self: *Tracker) bool {
        if (self.status == .active) return false;
        self.status = .active;
        return true;
    }
};

/// The Token Pass reasons AI Gateway gives for a `403`
/// `no_providers_available` error.
pub const DeniedCause = enum {
    /// The team's Token Pass credit is used up for this billing period, and
    /// the request could not fall back to AI Gateway credits.
    credit_used_up,
    /// A Token Pass key called a model that is not featured, or Fast mode.
    scoped_key_model,
    /// The credential's team has no active Token Pass.
    no_active_pass,
};

const DeniedMarker = struct { text: []const u8, cause: DeniedCause };

// The message text each cause includes, from the Token Pass errors table.
const denied_markers = [_]DeniedMarker{
    .{ .text = "Token Pass credits are used up", .cause = .credit_used_up },
    .{ .text = "scoped to Vercel Token Pass", .cause = .scoped_key_model },
    .{ .text = "requires an active Vercel Token Pass", .cause = .no_active_pass },
};

/// The Token Pass cause a Gateway error message names, if any.
pub fn deniedCause(message: []const u8) ?DeniedCause {
    for (denied_markers) |marker| {
        if (std.ascii.findIgnoreCase(message, marker.text) != null) return marker.cause;
    }
    return null;
}

/// The words of AI Gateway's 402 for a request that no pass covers while the
/// team's AI Gateway balance is not positive.
const balance_refusal_marker = "requires a positive credit balance for all requests";

/// The Token Pass cause of an AI Gateway refusal with HTTP `status`. A 403
/// names its cause in its words. AI Gateway checks the balance before it
/// routes, and lets a request through on the team's pass credit while any is
/// left, so its balance 402 to a team with Token Pass means the pass credit
/// is used up; the same 402 to a team without one says nothing of Token Pass.
pub fn refusalCause(status: u16, message: []const u8, team_has_pass: bool) ?DeniedCause {
    return switch (status) {
        403 => deniedCause(message),
        402 => if (team_has_pass and std.ascii.findIgnoreCase(message, balance_refusal_marker) != null) .credit_used_up else null,
        else => null,
    };
}

/// The words AI Gateway's refusal holds when a team's Token Pass 5-hour limit
/// is used up. Its 429 has no code of its own: the type is the
/// `rate_limit_exceeded` of every other rate limit.
const window_limit_marker = "Token Pass 5-hour limit is used up";

/// Whether a Gateway error message says the team's Token Pass 5-hour limit is
/// used up. Only the window's reset, which the refusal's retry-after names,
/// lets the request through again, so a resend before then cannot work.
pub fn namesWindowLimit(message: []const u8) bool {
    return std.ascii.findIgnoreCase(message, window_limit_marker) != null;
}

/// What the user can do about `cause`, as one line.
pub fn deniedHint(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "See when Token Pass credit resets in the Token Pass tab at " ++ dashboard_url ++ ".",
        .scoped_key_model => "This API key works only with Token Pass models at standard speed. " ++
            "Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "Subscribe in the Token Pass tab at " ++ dashboard_url ++
            ", or switch to the team that has Token Pass with fx teams or /login.",
    };
}

/// What the user can do about `cause`, as notice tree rows; the TUI notice shows these, the CLI keeps `deniedHint`.
pub fn deniedActionRows(cause: DeniedCause) []const u8 {
    return switch (cause) {
        .credit_used_up => "└ \x1b]8;;" ++ dashboard_url ++ "\x1b\\See when Token Pass credit resets\x1b]8;;\x1b\\",
        .scoped_key_model => "└ This API key works only with Token Pass models at standard speed. Choose one under Token Pass in /models, or use a standard API key.",
        .no_active_pass => "├ \x1b]8;;" ++ dashboard_url ++ "\x1b\\Subscribe to Token Pass\x1b]8;;\x1b\\\n└ Or switch to the team that has Token Pass: /login",
    };
}

/// A team with Token Pass whose catalog marks `ids`, for tests.
fn testTeam(ids: []const []const u8) Team {
    var team: Team = .{ .has_pass = true };
    for (ids) |id| std.debug.assert(team.models.add(id));
    return team;
}

const test_pass_models = [_][]const u8{ "moonshotai/kimi-k3", "zai/glm-5.3", "zai/glm-5.3-flash", "deepseek/deepseek-v4.1-flash" };

test "token pass: a team's models match exactly, ignore case, and need the pass" {
    var team = testTeam(&test_pass_models);
    try std.testing.expect(team.paysFor("ZAI/GLM-5.3"));
    try std.testing.expect(!team.paysFor("zai/glm-5.3-fast"));
    try std.testing.expect(!team.paysFor("glm-5.3"));
    try std.testing.expect(!team.paysFor("openai/gpt-5.6-luna"));
    try std.testing.expect(!team.paysFor(""));
    team.has_pass = false;
    try std.testing.expect(!team.paysFor("zai/glm-5.3"));

    // The set refuses what it cannot hold and keeps each ID once.
    var models: TeamModels = .{};
    try std.testing.expect(models.add("zai/glm-5.3"));
    try std.testing.expect(models.add("ZAI/GLM-5.3"));
    try std.testing.expectEqual(@as(u8, 1), models.count);
    try std.testing.expect(!models.add(""));
    const too_long: [durable_model.max_bytes + 1]u8 = @splat('x');
    try std.testing.expect(!models.add(&too_long));
    var index: usize = 1;
    while (index < max_team_models) : (index += 1) {
        var buf: [16]u8 = undefined;
        try std.testing.expect(models.add(try std.mem.print(&buf, "acme/m{d}", .{index})));
    }
    try std.testing.expect(!models.add("acme/one-too-many"));
}

test "token pass: the set keeps a model ID of 300 and 1024 bytes and refuses 1025" {
    var models: TeamModels = .{};
    const mid: [300]u8 = @splat('m');
    const bound: [1024]u8 = @splat('b');
    const too_long: [1025]u8 = @splat('t');
    try std.testing.expect(models.add(&mid));
    try std.testing.expect(models.add(&bound));
    try std.testing.expect(!models.add(&too_long));
    try std.testing.expect(models.contains(&mid));
    try std.testing.expect(models.contains(&bound));
    try std.testing.expect(!models.contains(&too_long));

    // Eight IDs of 1024 bytes fill the shared pool, so a ninth is refused.
    var full: TeamModels = .{};
    for (0..max_team_model_bytes / 1024) |index| {
        var id: [1024]u8 = @splat('f');
        id[0] = 'a' + @as(u8, @intCast(index));
        try std.testing.expect(full.add(&id));
    }
    const ninth: [1024]u8 = @splat('z');
    try std.testing.expect(!full.add(&ninth));
    try std.testing.expect(!full.add("a"));
}

test "token pass: side calls stay on Token Pass models in a Token Pass session" {
    const fallback_model = "openai/gpt-5.6-luna";
    const team = testTeam(&test_pass_models);
    const no_pass: Team = .{ .models = team.models };
    for (test_pass_models) |session_model| {
        inline for (.{ SideCall.review, SideCall.title, SideCall.vision }) |call| {
            const chosen = modelForSideCall(call, session_model, fallback_model, &team);
            try std.testing.expect(team.paysFor(chosen));
            // A team without Token Pass keeps the usual side-call model.
            try std.testing.expectEqualStrings(fallback_model, modelForSideCall(call, session_model, fallback_model, &no_pass));
        }
    }
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.review, "anthropic/claude-opus-4.8", fallback_model, &team));
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.title, "zai/glm-5.3-fast", fallback_model, &team));

    // A side-call model the team's pass does not pay for is not used.
    const without_reviewer = testTeam(&.{ "zai/glm-5.3", "zai/glm-5.3-flash" });
    try std.testing.expectEqualStrings(fallback_model, modelForSideCall(.review, "zai/glm-5.3", fallback_model, &without_reviewer));
    try std.testing.expectEqualStrings("zai/glm-5.3-flash", modelForSideCall(.title, "zai/glm-5.3", fallback_model, &without_reviewer));
}

test "token pass: a compaction retry uses another Token Pass family" {
    const team = testTeam(&test_pass_models);
    const no_pass: Team = .{ .models = team.models };
    for (test_pass_models) |primary| {
        const fallback = compactionFallback(primary, &team).?;
        try std.testing.expect(team.paysFor(fallback));
        const family = primary[0 .. std.mem.findScalar(u8, primary, '/').? + 1];
        try std.testing.expect(!std.mem.startsWith(u8, fallback, family));
        try std.testing.expect(compactionFallback(primary, &no_pass) == null);
    }
    try std.testing.expect(compactionFallback("anthropic/claude-opus-4.8", &team) == null);
    // Without a Token Pass model of another family, the compactor chooses.
    try std.testing.expect(compactionFallback("zai/glm-5.3", &testTeam(&.{ "zai/glm-5.3", "zai/glm-5.3-flash" })) == null);
}

test "token pass: a team with Token Pass starts on the Token Pass default" {
    const builtin_default = "google/gemini-4-neon";
    try std.testing.expectEqualStrings(default_model, startModel(builtin_default, true));
    try std.testing.expectEqualStrings(builtin_default, startModel(builtin_default, false));

    // A session on either start model takes the one for its team.
    for ([_][]const u8{ builtin_default, default_model }) |current| {
        try std.testing.expectEqualStrings(default_model, startModelFor(current, builtin_default, true).?);
        try std.testing.expectEqualStrings(builtin_default, startModelFor(current, builtin_default, false).?);
    }
    // Any other model keeps its place.
    try std.testing.expect(startModelFor("zai/glm-5.3", builtin_default, false) == null);
    try std.testing.expect(startModelFor("openai/gpt-5.6-luna", builtin_default, true) == null);
}

test "token pass: a model the pass pays for offers no Fast mode" {
    try std.testing.expect(!offersFastMode(true, true));
    try std.testing.expect(offersFastMode(false, true));
    try std.testing.expect(!offersFastMode(false, false));
}

test "token pass: an identity names the team without the secret" {
    var first: [identity_len]u8 = undefined;
    var again: [identity_len]u8 = undefined;
    const key = "vck_example_secret_key";
    const named = identity(&first, .api_key, key, null);
    try std.testing.expectEqual(identity_len, named.len);
    try std.testing.expect(std.mem.find(u8, named, key) == null);
    for (named) |c| try std.testing.expect(std.ascii.isDigit(c) or (c >= 'a' and c <= 'f'));
    try std.testing.expectEqualStrings(named, identity(&again, .api_key, key, null));

    // Another team, another kind, or another subject is another identity.
    var other: [identity_len]u8 = undefined;
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .api_key, key, "example-team")));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .login, key, null)));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .oidc, key, null)));
    try std.testing.expect(!std.mem.eql(u8, named, identity(&other, .api_key, "vck_other_key", null)));
}

test "token pass: a tracker starts from the saved answer" {
    try std.testing.expect(Tracker.fromSaved(.has_pass).hasPass());
    try std.testing.expect(!Tracker.fromSaved(.no_pass).hasPass());
    try std.testing.expect(!Tracker.fromSaved(null).hasPass());
}

test "token pass: the tracker follows what AI Gateway says about the team" {
    try std.testing.expect(isTokenPassProvider("token-pass"));
    try std.testing.expect(isTokenPassProvider("Token-Pass"));
    try std.testing.expect(!isTokenPassProvider("baseten"));

    var from_credits: Tracker = .{};
    try std.testing.expect(from_credits.observeCredit());
    try std.testing.expect(!from_credits.observeCredit());
    try std.testing.expectEqual(Status.active, from_credits.status);

    // AI Gateway saying the team has no active Token Pass ends the status,
    // and a later Token Pass response starts it again.
    try std.testing.expect(from_credits.observeNoPass());
    try std.testing.expectEqual(Status.unknown, from_credits.status);
    try std.testing.expect(!from_credits.observeNoPass());
    try std.testing.expect(from_credits.observeCredit());
}

test "token pass: only a skipped token-pass attempt with the used-up reason means the pass is used up" {
    try std.testing.expect(skippedAsUsedUp("token-pass", "token_pass_exhausted"));
    try std.testing.expect(skippedAsUsedUp("Token-Pass", "token_pass_exhausted"));
    try std.testing.expect(!skippedAsUsedUp("deepseek", "token_pass_exhausted"));
    try std.testing.expect(!skippedAsUsedUp("token-pass", "rate_limited"));
    try std.testing.expect(!skippedAsUsedUp("token-pass", "TOKEN_PASS_EXHAUSTED"));
    try std.testing.expect(!skippedAsUsedUp("token-pass", "token_pass_exhausted "));
    try std.testing.expect(!skippedAsUsedUp("", ""));

    try std.testing.expectEqualStrings(
        "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in /usage.",
        used_up_notice,
    );
    try std.testing.expectEqualStrings(
        "Token Pass is used up for now, so AI Gateway credit paid for this reply. See when it resets in fx usage.",
        plain_used_up_notice,
    );
}

test "token pass: denied causes come from the documented messages" {
    try std.testing.expectEqual(
        DeniedCause.credit_used_up,
        deniedCause("Your Vercel Token Pass credits are used up until your next billing cycle.").?,
    );
    try std.testing.expectEqual(
        DeniedCause.scoped_key_model,
        deniedCause("This API key is scoped to Vercel Token Pass and can only be used with Token Pass models.").?,
    );
    try std.testing.expectEqual(
        DeniedCause.no_active_pass,
        deniedCause("This request requires an active Vercel Token Pass.").?,
    );
    try std.testing.expect(deniedCause("Your team has restricted access to this provider.") == null);
    try std.testing.expect(deniedCause("") == null);
}

test "token pass: the 5-hour limit refusal reads apart from a rate limit and a used-up pass" {
    try std.testing.expect(namesWindowLimit("Your Vercel Token Pass 5-hour limit is used up. It resets in 3h 13m (2026-12-14T23:12:30Z). " ++
        "Upgrade to Token Pass Plus to remove the 5-hour limit: https://vercel.com/acme/~/ai-gateway/token-pass."));
    try std.testing.expect(!namesWindowLimit("Rate limit exceeded"));
    try std.testing.expect(!namesWindowLimit("Your Vercel Token Pass credits are used up until your next billing cycle."));
    try std.testing.expect(!namesWindowLimit(""));
}

test "token pass: the hints point at the picker and the dashboard" {
    try std.testing.expect(std.mem.find(u8, deniedHint(.scoped_key_model), "Token Pass in /models") != null);
    try std.testing.expect(std.mem.find(u8, deniedHint(.no_active_pass), dashboard_url) != null);
}

test "denied action rows never read as a denial" {
    const causes = [_]DeniedCause{ .credit_used_up, .scoped_key_model, .no_active_pass };
    for (causes) |cause| {
        try std.testing.expect(deniedCause(deniedActionRows(cause)) == null);
    }
}

test "token pass: team notice resolves credits, catalog marks, and unknown safely" {
    const active_with_credit = resolveTeamNotice(.has_pass, .{ .remaining = "79.92906" }, false);
    try std.testing.expectEqualStrings("79.92906", active_with_credit.active.?);

    const active_from_marks = resolveTeamNotice(null, .{}, true);
    try std.testing.expect(active_from_marks == .active);
    try std.testing.expect(active_from_marks.active == null);

    // Explicit no_pass from credits outranks stale catalog marks.
    try std.testing.expectEqual(TeamNotice.offer, resolveTeamNotice(.no_pass, .{}, true));
    // Failed credits with no marks must not falsely offer to buy Token Pass.
    try std.testing.expectEqual(TeamNotice.none, resolveTeamNotice(null, .{}, false));
}

test "token pass: a pass with no credit left is used up until its reset day" {
    const used_up = resolveTeamNotice(.has_pass, .{ .remaining = "0", .resets_at = "2027-01-14T08:00:00.000Z" }, true);
    try std.testing.expectEqualStrings("2027-01-14", &used_up.used_up.?);
    const without_day = resolveTeamNotice(.has_pass, .{ .remaining = "0.00", .resets_at = "soon" }, false);
    try std.testing.expect(without_day == .used_up and without_day.used_up == null);

    // Only credit at or below zero is used up; credit fx cannot read is not.
    const cases = [_]struct { remaining: ?[]const u8, used_up: bool }{
        .{ .remaining = "0", .used_up = true },
        .{ .remaining = "0.000", .used_up = true },
        .{ .remaining = "-0.24", .used_up = true },
        .{ .remaining = "0.01", .used_up = false },
        .{ .remaining = "79.92906", .used_up = false },
        .{ .remaining = null, .used_up = false },
        .{ .remaining = "", .used_up = false },
        .{ .remaining = "-", .used_up = false },
        .{ .remaining = "nan", .used_up = false },
        .{ .remaining = "-inf", .used_up = false },
        .{ .remaining = "0x0", .used_up = false },
        .{ .remaining = "0.0.0", .used_up = false },
    };
    for (cases) |case| {
        errdefer std.debug.print("remaining {?s}\n", .{case.remaining});
        try std.testing.expectEqual(case.used_up, (Credit{ .remaining = case.remaining }).usedUp());
    }

    for ([_][]const u8{ "", "2027-01-1", "2027/01/14T08:00:00Z", "\x1b[2K2027-01-14" }) |bad| {
        try std.testing.expect((Credit{ .resets_at = bad }).resetDay() == null);
    }
}

test "token pass: a used-up pass says when it resets and that AI Gateway credit pays meanwhile" {
    const alloc = std.testing.allocator;
    const with_day = (try formatTeamNotice(alloc, .{ .used_up = "2027-01-14".* }, .osc8)).?;
    defer alloc.free(with_day);
    try std.testing.expectEqualStrings("Vercel Token Pass credit is used up until 2027-01-14.", with_day);
    const no_day = (try formatTeamNotice(alloc, .{ .used_up = null }, .plain)).?;
    defer alloc.free(no_day);
    try std.testing.expectEqualStrings("Vercel Token Pass credit is used up.", no_day);

    const start_with_day = try usedUpModelNotice(alloc, "2027-01-14".*);
    defer alloc.free(start_with_day);
    try std.testing.expectEqualStrings(
        "Token Pass credit is used up until 2027-01-14, so AI Gateway credit pays for deepseek/deepseek-v4.1-flash. Change it with /model.",
        start_with_day,
    );
    const start_no_day = try usedUpModelNotice(alloc, null);
    defer alloc.free(start_no_day);
    try std.testing.expectEqualStrings(
        "Token Pass credit is used up, so AI Gateway credit pays for deepseek/deepseek-v4.1-flash. Change it with /model.",
        start_no_day,
    );
}

test "token pass: team notice formats active credit, active fallback, and offers" {
    const alloc = std.testing.allocator;

    const with_credit = (try formatTeamNotice(alloc, .{ .active = "79.92906" }, .osc8)).?;
    defer alloc.free(with_credit);
    try std.testing.expectEqualStrings("Vercel Token Pass is active ($79.93 remaining).", with_credit);

    const zero_credit = (try formatTeamNotice(alloc, .{ .active = "0" }, .plain)).?;
    defer alloc.free(zero_credit);
    try std.testing.expectEqualStrings("Vercel Token Pass is active ($0.00 remaining).", zero_credit);

    const no_balance = (try formatTeamNotice(alloc, .{ .active = null }, .osc8)).?;
    defer alloc.free(no_balance);
    try std.testing.expectEqualStrings(active_line, no_balance);

    const bad_balance = (try formatTeamNotice(alloc, .{ .active = "\x1b[31m99" }, .osc8)).?;
    defer alloc.free(bad_balance);
    try std.testing.expectEqualStrings(active_line, bad_balance);

    const osc8_offer = (try formatTeamNotice(alloc, .offer, .osc8)).?;
    defer alloc.free(osc8_offer);
    try std.testing.expectEqualStrings(offer_line, osc8_offer);

    const plain_offer = (try formatTeamNotice(alloc, .offer, .plain)).?;
    defer alloc.free(plain_offer);
    try std.testing.expectEqualStrings(plain_offer_line, plain_offer);

    try std.testing.expect((try formatTeamNotice(alloc, .none, .osc8)) == null);
}

test "token pass: the offer names both plans at their prices and links the purchase page" {
    try std.testing.expectEqualStrings(
        "Get Vercel Token Pass for $5 a month, or Token Pass Plus for $20 a month (https://vercel.com/get/token-pass).",
        plain_offer_line,
    );
    try std.testing.expectEqualStrings(
        "Get \x1b]8;;https://vercel.com/get/token-pass\x1b\\Vercel Token Pass\x1b]8;;\x1b\\ for $5 a month, or Token Pass Plus for $20 a month.",
        offer_line,
    );
}

test "token pass: the balance 402 means a used-up pass only for a team with Token Pass" {
    const balance = "AI Gateway requires a positive credit balance for all requests (including BYOK requests). Buy AI Gateway Credit at https://vercel.com/acme/~/ai-gateway?modal=top-up.";
    try std.testing.expectEqual(DeniedCause.credit_used_up, refusalCause(402, balance, true).?);
    try std.testing.expect(refusalCause(402, balance, false) == null);
    // The 402 for a model the pass does not pay for names its own remedy.
    try std.testing.expect(refusalCause(402, "Your Token Pass only covers requests served by the token-pass provider. Other models and providers require a positive AI Gateway credit balance.", true) == null);
    try std.testing.expect(refusalCause(403, balance, true) == null);
    try std.testing.expect(refusalCause(429, balance, true) == null);
    try std.testing.expectEqual(DeniedCause.credit_used_up, refusalCause(403, "Your Vercel Token Pass credits are used up until your next billing cycle.", false).?);
    try std.testing.expect(refusalCause(402, "Your Vercel Token Pass credits are used up until your next billing cycle.", true) == null);
}

test "token pass: a used-up pass points at its reset date and names no kind of credential" {
    // AI Gateway sends this refusal to every credential that cannot fall
    // back, and its own message names what each one can do.
    for ([_][]const u8{ deniedHint(.credit_used_up), deniedActionRows(.credit_used_up) }) |text| {
        try std.testing.expect(std.mem.find(u8, text, dashboard_url) != null);
        try std.testing.expect(std.mem.find(u8, text, "API key") == null);
        try std.testing.expect(std.mem.find(u8, text, "login") == null);
    }
}

const test_fast: Speeds = .{ .fast_mode = true, .ultrafast_mode = false };
const test_ultrafast: Speeds = .{ .fast_mode = false, .ultrafast_mode = true };
const test_standard: Speeds = .{ .fast_mode = false, .ultrafast_mode = false };

test "runSpeeds: a flag that turns one speed on turns the other off, also over the settings and a Token Pass start model" {
    // `fx acp`'s parser sets both flags, so the table never sets one alone.
    try std.testing.expectEqual(test_fast, runSpeeds(.{ .settings = test_ultrafast, .fast_flag = true }, false));
    try std.testing.expectEqual(test_ultrafast, runSpeeds(.{ .settings = test_fast, .ultrafast_flag = true }, false));
    try std.testing.expectEqual(test_fast, runSpeeds(.{ .settings = test_ultrafast, .fast_flag = true }, true));
    try std.testing.expectEqual(test_ultrafast, runSpeeds(.{ .settings = test_fast, .ultrafast_flag = true }, true));
    // A flag that turns a speed off leaves the other to the settings, or to
    // the Token Pass start model, which turns it off.
    try std.testing.expectEqual(test_ultrafast, runSpeeds(.{ .settings = test_ultrafast, .fast_flag = false }, false));
    try std.testing.expectEqual(test_standard, runSpeeds(.{ .settings = test_ultrafast, .fast_flag = false }, true));
    try std.testing.expectEqual(test_fast, runSpeeds(.{ .settings = test_fast, .ultrafast_flag = false }, false));
    try std.testing.expectEqual(test_standard, runSpeeds(.{ .settings = test_fast, .ultrafast_flag = false }, true));
}

test "token pass: a change into a team's pass moves only a model the pass does not pay for, and out of it only the default fx chose" {
    const base: TeamChange = .{
        .has_pass = false,
        .pays_for_model = false,
        .pays_for_default = false,
        .lists_builtin_default = true,
        .model_is_default = false,
        .fx_chose_default = false,
        .env_chose_model = false,
    };
    const Case = struct { name: []const u8, change: TeamChange, want: TeamChangeModel };
    var into = base;
    into.has_pass = true;
    into.pays_for_default = true;
    var paid = into;
    paid.pays_for_model = true;
    var no_default = into;
    no_default.pays_for_default = false;
    var into_env = into;
    into_env.env_chose_model = true;
    var out_of = base;
    out_of.model_is_default = true;
    out_of.fx_chose_default = true;
    var out_of_user = out_of;
    out_of_user.fx_chose_default = false;
    var out_of_other = out_of;
    out_of_other.model_is_default = false;
    var out_of_unlisted = out_of;
    out_of_unlisted.lists_builtin_default = false;
    var out_of_env = out_of;
    out_of_env.env_chose_model = true;
    const cases = [_]Case{
        .{ .name = "a pass and a model it does not pay for", .change = into, .want = .pass_default },
        .{ .name = "a pass and a model it pays for", .change = paid, .want = .keep },
        .{ .name = "a pass whose catalog does not mark the default", .change = no_default, .want = .keep },
        .{ .name = "a pass and FX_MODEL", .change = into_env, .want = .keep },
        .{ .name = "no pass, on the default fx chose", .change = out_of, .want = .builtin_default },
        .{ .name = "no pass, on the default the user chose", .change = out_of_user, .want = .keep },
        .{ .name = "no pass, on another model", .change = out_of_other, .want = .keep },
        .{ .name = "no pass, a catalog without the built-in default", .change = out_of_unlisted, .want = .keep },
        .{ .name = "no pass and FX_MODEL", .change = out_of_env, .want = .keep },
        .{ .name = "no pass, nothing else", .change = base, .want = .keep },
    };
    for (cases) |case| {
        errdefer std.debug.print("case {s}\n", .{case.name});
        try std.testing.expectEqual(case.want, teamChangeModel(case.change));
    }
}
