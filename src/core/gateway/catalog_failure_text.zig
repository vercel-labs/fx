//! The words fx shows when a provider switch stops because the target's model
//! list did not load: what failed, the HTTP status when there is one, and
//! what to do next. The TUI, `fx login`, `fx provider` and ACP share them, so
//! each surface gives the same reason for the same failure (RULES.md R1.4,
//! R2.3).

const std = @import("std");
const fmt_rt = @import("../shared/fmt_rt.zig");
const model_catalog = @import("model_catalog.zig");
const model_provider = @import("../config/model_provider.zig");
const provider_catalog = @import("../auth/provider_catalog.zig");
const types = @import("../shared/types.zig");

/// Where the text shows. It decides how the text names the sign-in step.
pub const Surface = enum { tui, cli, acp };

pub const Context = struct {
    surface: Surface,
    /// The credential the switch used, when fx knows it. A rejected API key
    /// needs a different next step than a rejected sign-in.
    source: ?types.CredentialSource = null,
};

/// Why the model list of `target` did not load, and what to do next. The
/// text is one or two sentences and ends with a period. The caller owns it.
pub fn reason(
    alloc: std.mem.Allocator,
    target: model_provider.ProviderId,
    failure: model_catalog.Failure,
    context: Context,
) std.mem.Allocator.Error![]u8 {
    const name = provider_catalog.label(target);
    var status_buf: [16]u8 = undefined;
    const status: []const u8 = if (failure.http_status) |code|
        fmt_rt.bufPrint(&status_buf, " (HTTP {d})", .{@backingInt(code)}) catch ""
    else
        "";
    return switch (failure.category) {
        .cancellation => alloc.dupe(u8, "Provider switching was cancelled."),
        .transport => fmt_rt.allocPrint(alloc, "fx couldn't connect to {s} to load the target provider catalog. Check your network connection or firewall.", .{model_catalog.serviceName(target)}),
        .authentication => if (isForbidden(failure))
            fmt_rt.allocPrint(alloc, "{s} refused access to its model list{s}. Check that this account or team can use {s}, then switch again.", .{ name, status, name })
        else
            fmt_rt.allocPrint(alloc, "{s} did not accept {s} for its model list{s}. {s}", .{ name, credentialNoun(context.source), status, rejectedNextStep(context) }),
        .rate_limited => fmt_rt.allocPrint(alloc, "{s} is busy{s}, so fx could not load its model list. Try again in a moment.", .{ name, status }),
        .gateway_unavailable => fmt_rt.allocPrint(alloc, "{s} did not answer{s}, so fx could not load its model list. Try again in a moment.", .{ name, status }),
        .malformed_response => fmt_rt.allocPrint(alloc, "{s} sent a model list fx could not read{s}. Try again in a moment.", .{ name, status }),
        .http_status => fmt_rt.allocPrint(alloc, "{s} refused the model list request{s}.", .{ name, status }),
        .resource_exhausted => fmt_rt.allocPrint(alloc, "fx ran out of memory while it loaded the {s} model list.", .{name}),
        .runtime => fmt_rt.allocPrint(alloc, "fx could not load the {s} model list because of an internal error.", .{name}),
    };
}

/// A 403 means the credential works but has no access, so a new sign-in does
/// not help. `model_catalog` puts 401 and 403 in the same category.
fn isForbidden(failure: model_catalog.Failure) bool {
    const code = failure.http_status orelse return false;
    return @backingInt(code) == 403;
}

const CredentialKind = enum { sign_in, api_key, oidc_token, other };

fn credentialKind(source: ?types.CredentialSource) CredentialKind {
    const value = source orelse return .sign_in;
    return switch (value) {
        .fx_login, .chatgpt_subscription, .grok_subscription, .google_subscription => .sign_in,
        .ai_gateway_api_key, .stored_key, .gemini_api_key => .api_key,
        .vercel_oidc_token => .oidc_token,
        .host_managed, .configured, .gateway_endpoint => .other,
    };
}

fn credentialNoun(source: ?types.CredentialSource) []const u8 {
    return switch (credentialKind(source)) {
        .sign_in => "the sign-in",
        .api_key => "the API key",
        .oidc_token => "the Vercel OIDC token",
        .other => "the credentials",
    };
}

fn rejectedNextStep(context: Context) []const u8 {
    return switch (credentialKind(context.source)) {
        .sign_in => switch (context.surface) {
            .tui => "Sign in again with /login, then switch again.",
            .cli => "Sign in again with fx login, then switch again.",
            .acp => "Sign in again, then switch again.",
        },
        .api_key => "Check the API key, then switch again.",
        .oidc_token => "Get a new Vercel OIDC token, then switch again.",
        .other => "Check the credentials, then switch again.",
    };
}

fn testStatus(code: u10) std.http.Status {
    return @fromBackingInt(code);
}

test "each failure category says what failed and what to do next" {
    const alloc = std.testing.allocator;
    const Case = struct { target: model_provider.ProviderId, failure: model_catalog.Failure, want: []const u8 };
    const cases = [_]Case{
        .{ .target = .gateway, .failure = .{ .category = .cancellation }, .want = "Provider switching was cancelled." },
        .{ .target = .gateway, .failure = .{ .category = .transport }, .want = "fx couldn't connect to AI Gateway to load the target provider catalog. Check your network connection or firewall." },
        .{ .target = .codex, .failure = .{ .category = .transport }, .want = "fx couldn't connect to the model provider to load the target provider catalog. Check your network connection or firewall." },
        .{ .target = .grok, .failure = .{ .category = .rate_limited, .http_status = testStatus(429) }, .want = "Grok subscription is busy (HTTP 429), so fx could not load its model list. Try again in a moment." },
        .{ .target = .codex, .failure = .{ .category = .gateway_unavailable, .http_status = testStatus(503) }, .want = "Codex subscription did not answer (HTTP 503), so fx could not load its model list. Try again in a moment." },
        .{ .target = .gateway, .failure = .{ .category = .gateway_unavailable }, .want = "Vercel AI Gateway did not answer, so fx could not load its model list. Try again in a moment." },
        .{ .target = .codex, .failure = .{ .category = .malformed_response, .http_status = testStatus(200) }, .want = "Codex subscription sent a model list fx could not read (HTTP 200). Try again in a moment." },
        .{ .target = .gateway, .failure = .{ .category = .http_status, .http_status = testStatus(404) }, .want = "Vercel AI Gateway refused the model list request (HTTP 404)." },
        .{ .target = .grok, .failure = .{ .category = .resource_exhausted }, .want = "fx ran out of memory while it loaded the Grok subscription model list." },
        .{ .target = .google, .failure = .{ .category = .runtime }, .want = "fx could not load the Google model list because of an internal error." },
    };
    for (cases) |case| {
        const text = try reason(alloc, case.target, case.failure, .{ .surface = .tui });
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.want, text);
    }
}

test "a rejected credential names the next step for that credential and surface" {
    const alloc = std.testing.allocator;
    const Case = struct { target: model_provider.ProviderId, status: u10, context: Context, want: []const u8 };
    const cases = [_]Case{
        .{ .target = .gateway, .status = 401, .context = .{ .surface = .tui, .source = .fx_login }, .want = "Vercel AI Gateway did not accept the sign-in for its model list (HTTP 401). Sign in again with /login, then switch again." },
        .{ .target = .gateway, .status = 401, .context = .{ .surface = .tui }, .want = "Vercel AI Gateway did not accept the sign-in for its model list (HTTP 401). Sign in again with /login, then switch again." },
        .{ .target = .codex, .status = 401, .context = .{ .surface = .cli, .source = .chatgpt_subscription }, .want = "Codex subscription did not accept the sign-in for its model list (HTTP 401). Sign in again with fx login, then switch again." },
        .{ .target = .grok, .status = 401, .context = .{ .surface = .acp, .source = .grok_subscription }, .want = "Grok subscription did not accept the sign-in for its model list (HTTP 401). Sign in again, then switch again." },
        .{ .target = .gateway, .status = 401, .context = .{ .surface = .tui, .source = .ai_gateway_api_key }, .want = "Vercel AI Gateway did not accept the API key for its model list (HTTP 401). Check the API key, then switch again." },
        .{ .target = .google, .status = 401, .context = .{ .surface = .cli, .source = .gemini_api_key }, .want = "Google did not accept the API key for its model list (HTTP 401). Check the API key, then switch again." },
        .{ .target = .gateway, .status = 401, .context = .{ .surface = .tui, .source = .vercel_oidc_token }, .want = "Vercel AI Gateway did not accept the Vercel OIDC token for its model list (HTTP 401). Get a new Vercel OIDC token, then switch again." },
        .{ .target = .gateway, .status = 401, .context = .{ .surface = .acp, .source = .host_managed }, .want = "Vercel AI Gateway did not accept the credentials for its model list (HTTP 401). Check the credentials, then switch again." },
        .{ .target = .gateway, .status = 403, .context = .{ .surface = .tui, .source = .ai_gateway_api_key }, .want = "Vercel AI Gateway refused access to its model list (HTTP 403). Check that this account or team can use Vercel AI Gateway, then switch again." },
        .{ .target = .codex, .status = 403, .context = .{ .surface = .tui, .source = .chatgpt_subscription }, .want = "Codex subscription refused access to its model list (HTTP 403). Check that this account or team can use Codex subscription, then switch again." },
    };
    for (cases) |case| {
        const failure: model_catalog.Failure = .{ .category = .authentication, .http_status = testStatus(case.status) };
        const text = try reason(alloc, case.target, failure, case.context);
        defer alloc.free(text);
        try std.testing.expectEqualStrings(case.want, text);
    }
}
