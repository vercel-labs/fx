//! Decisions about a saved login, as plain data in and a plan out: no I/O, no
//! clock, no allocation (`RULES.md` R1.5). The provider that refreshes a login
//! carries out the plan.
const std = @import("std");

/// Why a refresh of a saved login ended without a new login saved.
pub const RefreshFailure = enum {
    /// The issuer refused the saved refresh token or fx's client, such as
    /// `invalid_grant` or a revoked client.
    issuer_refused,
    /// The new token belongs to another account or team.
    account_changed,
    /// The saved login can never refresh again: its token names no usable
    /// team.
    saved_login_unusable,
    /// The issuer or its user-info endpoint did not answer: no network, a
    /// timeout, 429, or 5xx.
    temporary,
    /// The issuer answered with something that is not a usable reply, such as
    /// JSON without the token fields, no refresh token where one must come,
    /// or a lifetime of zero or less.
    malformed_reply,
    /// The refreshed login could not be saved.
    save_failed,
};

/// What happens to the saved login after a failed refresh.
pub const SavedLoginPlan = enum {
    /// Delete it: it can never work again, so the person must sign in.
    clear,
    /// Leave a legacy `auth.json` on disk untouched while marking the v2 store
    /// entry ended so a refused renewal never deletes legacy `auth.json`.
    mark_ended,
    /// Leave it as it is saved.
    keep,
    /// Leave it, with the refresh token the issuer rotated in place of the
    /// saved one, which the issuer has spent.
    keep_with_rotated_token,
};

/// A saved login is deleted only after a definite refusal, never after a
/// failure that a later try can get past (`tests/tla/auth/SubscriptionRefresh.tla`
/// ClearOnlyWithCause, RotatedTokenKept). `rotated_token_in_hand` says the
/// issuer sent a rotated refresh token that nothing has saved yet: one in its
/// reply, or one in the refreshed login whose save failed. The kept login
/// then gets that token in one more save.
pub fn afterFailedRefresh(failure: RefreshFailure, rotated_token_in_hand: bool) SavedLoginPlan {
    return afterFailedRefreshFor(failure, rotated_token_in_hand, false);
}

/// Like `afterFailedRefresh`, except that when `preserve_old_record` is true
/// (a login backed by legacy `auth.json`), a definite refusal returns
/// `.mark_ended` instead of `.clear` so the legacy record stays intact on disk.
pub fn afterFailedRefreshFor(
    failure: RefreshFailure,
    rotated_token_in_hand: bool,
    preserve_old_record: bool,
) SavedLoginPlan {
    return switch (failure) {
        .issuer_refused, .account_changed, .saved_login_unusable => if (preserve_old_record) .mark_ended else .clear,
        .temporary, .malformed_reply, .save_failed => if (rotated_token_in_hand) .keep_with_rotated_token else .keep,
    };
}

const failures = std.enums.values(RefreshFailure);

fn isDefiniteRefusal(failure: RefreshFailure) bool {
    return switch (failure) {
        .issuer_refused, .account_changed, .saved_login_unusable => true,
        .temporary, .malformed_reply, .save_failed => false,
    };
}

test "a saved login is cleared exactly when the failure is a definite refusal" {
    for (failures) |failure| {
        for ([_]bool{ false, true }) |rotated| {
            const cleared = afterFailedRefresh(failure, rotated) == .clear;
            try std.testing.expectEqual(isDefiniteRefusal(failure), cleared);
        }
    }
}

test "a temporary failure, a malformed reply, or a failed save keeps the saved login" {
    for ([_]RefreshFailure{ .temporary, .malformed_reply, .save_failed }) |failure| {
        try std.testing.expectEqual(SavedLoginPlan.keep, afterFailedRefresh(failure, false));
        try std.testing.expect(afterFailedRefresh(failure, true) != .clear);
    }
}

test "a rotated refresh token that nothing saved is kept after a temporary failure, a malformed reply, or a failed save" {
    for ([_]RefreshFailure{ .temporary, .malformed_reply, .save_failed }) |failure| {
        try std.testing.expectEqual(SavedLoginPlan.keep_with_rotated_token, afterFailedRefresh(failure, true));
    }
}

test "the plan saves a rotated token only when one is in hand" {
    for (failures) |failure| {
        try std.testing.expect(afterFailedRefresh(failure, false) != .keep_with_rotated_token);
    }
}

test "preserving an old record marks definite refusals ended instead of clearing them" {
    for (failures) |failure| {
        for ([_]bool{ false, true }) |rotated| {
            const preserved = afterFailedRefreshFor(failure, rotated, true);
            try std.testing.expectEqual(afterFailedRefresh(failure, rotated), afterFailedRefreshFor(failure, rotated, false));
            if (isDefiniteRefusal(failure)) {
                try std.testing.expectEqual(SavedLoginPlan.mark_ended, preserved);
            } else {
                try std.testing.expectEqual(afterFailedRefresh(failure, rotated), preserved);
            }
        }
    }
}
