//! Shared authentication policy helpers and labels used across CLI, TUI, ACP,
//! and libfx so every surface makes the same decision (`RULES.md` R1.4, R5.2).
//! Has no `ui/` or `core/app/` dependencies.

const std = @import("std");
const credentials = @import("credentials.zig");
const io_mod = @import("../shared/io.zig");

/// Display label shown in diagnostics when authentication is host-managed.
pub const host_managed_auth_label: []const u8 = "host managed";

/// Returns `host_managed_auth_label` when `host_managed` is true, otherwise
/// returns `fallback_label`.
pub fn diagnosticsAuthLabel(host_managed: bool, fallback_label: []const u8) []const u8 {
    return if (host_managed) host_managed_auth_label else fallback_label;
}

/// Returns whether a logout that deleted the stored fx login session should
/// also clear the saved default gateway source preference.
pub fn shouldClearSavedGatewaySource(saved: ?credentials.Source, session_deleted: bool) bool {
    return session_deleted and saved == .fx_login;
}

/// Returns a static warning naming the non-empty AI Gateway environment
/// variable(s) still present after logout, or `null` when neither is set.
pub fn remainingGatewayEnvWarning() ?[]const u8 {
    const has_api_key = if (io_mod.getenv("AI_GATEWAY_API_KEY")) |value| value.len > 0 else false;
    const has_oidc = if (io_mod.getenv("VERCEL_OIDC_TOKEN")) |value| value.len > 0 else false;
    if (has_api_key and has_oidc) {
        return "AI_GATEWAY_API_KEY and VERCEL_OIDC_TOKEN are still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    if (has_api_key) {
        return "AI_GATEWAY_API_KEY is still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    if (has_oidc) {
        return "VERCEL_OIDC_TOKEN is still set in the environment and will continue to authenticate AI Gateway requests.";
    }
    return null;
}

/// Whether a completed Vercel sign-in should be persisted or discarded.
const SignInSaveDecision = enum { save, reject_empty, reject_unusable };

/// Decides whether to persist a completed Vercel sign-in given its team count
/// and whether `team_readiness.savesNewLogin` approved the selected team.
pub fn shouldSaveSignIn(team_count: usize, saves_new_login: bool) SignInSaveDecision {
    if (team_count == 0) return .reject_empty;
    if (!saves_new_login) return .reject_unusable;
    return .save;
}

/// Returns true when `FX_AUTH_MODE` (trimmed of ASCII whitespace) equals
/// `"host-managed"`.
pub fn hostManagedFromEnv() bool {
    const raw = io_mod.getenv("FX_AUTH_MODE") orelse return false;
    return std.mem.eql(u8, std.mem.trim(u8, raw, " \t\r\n"), "host-managed");
}

test "auth_service labels, saved-source clear, and save decision" {
    try std.testing.expectEqualStrings(host_managed_auth_label, diagnosticsAuthLabel(true, "Vercel login"));
    try std.testing.expectEqualStrings("Vercel login", diagnosticsAuthLabel(false, "Vercel login"));

    try std.testing.expect(shouldClearSavedGatewaySource(.fx_login, true));
    try std.testing.expect(!shouldClearSavedGatewaySource(.fx_login, false));
    try std.testing.expect(!shouldClearSavedGatewaySource(.ai_gateway_api_key, true));
    try std.testing.expect(!shouldClearSavedGatewaySource(null, true));

    try std.testing.expectEqual(SignInSaveDecision.save, shouldSaveSignIn(2, true));
    try std.testing.expectEqual(SignInSaveDecision.reject_empty, shouldSaveSignIn(0, true));
    try std.testing.expectEqual(SignInSaveDecision.reject_empty, shouldSaveSignIn(0, false));
    try std.testing.expectEqual(SignInSaveDecision.reject_unusable, shouldSaveSignIn(1, false));
}

test "auth_service reads gateway env warnings and FX_AUTH_MODE" {
    const alloc = std.testing.allocator;
    var env = std.process.Environ.Map.init(alloc);
    defer env.deinit();
    io_mod.setEnvironMap(&env);
    defer io_mod.resetEnvironForTest();

    try std.testing.expectEqual(@as(?[]const u8, null), remainingGatewayEnvWarning());
    try std.testing.expect(!hostManagedFromEnv());

    try env.put("AI_GATEWAY_API_KEY", "");
    try env.put("VERCEL_OIDC_TOKEN", "");
    try std.testing.expectEqual(@as(?[]const u8, null), remainingGatewayEnvWarning());

    try env.put("AI_GATEWAY_API_KEY", "test-key");
    const key_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, key_warn, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, key_warn, "VERCEL_OIDC_TOKEN") == null);

    try env.put("VERCEL_OIDC_TOKEN", "test-oidc");
    const both_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, both_warn, "AI_GATEWAY_API_KEY") != null);
    try std.testing.expect(std.mem.find(u8, both_warn, "VERCEL_OIDC_TOKEN") != null);

    try env.put("AI_GATEWAY_API_KEY", "");
    const oidc_warn = remainingGatewayEnvWarning().?;
    try std.testing.expect(std.mem.find(u8, oidc_warn, "AI_GATEWAY_API_KEY") == null);
    try std.testing.expect(std.mem.find(u8, oidc_warn, "VERCEL_OIDC_TOKEN") != null);

    try env.put("FX_AUTH_MODE", "local");
    try std.testing.expect(!hostManagedFromEnv());
    try env.put("FX_AUTH_MODE", "  host-managed \n");
    try std.testing.expect(hostManagedFromEnv());
    try env.put("FX_AUTH_MODE", "host-managed-extra");
    try std.testing.expect(!hostManagedFromEnv());
}
