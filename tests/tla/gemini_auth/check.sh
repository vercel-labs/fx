#!/bin/sh
# Model-check fx processes sharing one Google Gemini DPoP-bound login
# (GeminiDpopRefresh.tla), and require each config's expected verdict.
#
# design-a and design-a-no-rotate hold every invariant and Settles.
# design-b-no-rotate fails SignOutSticks (a late refresh write restores the
# saved login after SignOut deletes it; concurrent refreshes also violate
# NoStaleOverwrite).
# design-b-rotate now reports SignOutSticks first at depth 7 (before
# NoSpentRefresh at depth 10) because SignOutSticks is checked in all configs.
# mutant-signout-unlocked (Design A without locking SignOut) fails SignOutSticks.
#
# GoogleSignInCancel.tla: a Ctrl+C during a Google sign-in while another fx
# holds google-auth.lock. sign-in-design (the save passes the runtime's gate
# under the lock, the runtime's mutex is free while the save waits, the lock
# wait ends at the attempt's cancel, and a cancel after the gate is too late)
# holds every rule and Settles. sign-in-today (main's attempt runtime before
# the gate: the save runs under the mutex) fails InputNeverWaitsOnStore, and
# each sign-in-mutant-* config fails the rule named below.
#
# GoogleAccountRefresh.tla: fx processes that refresh the Google account they
# hold while others sign in or sign out of accounts. account-design (the account check
# on the record read inside google-auth.lock) holds every rule and Settles;
# account-today (the check on a read taken before the lock) fails
# NoForeignRedeem, and each account-mutant-* config fails the rule named below.
#
# tests/tla/drivers/gemini_auth/ runs real fx along GeminiDpopRefreshTrace.tla:
#   zig build && cd tests/tla/drivers/gemini_auth && bun test
#
# Usage:
#   ./check.sh
#   ./check.sh design-a design-b-no-rotate
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
GeminiDpopRefresh design-a -
GeminiDpopRefresh design-a-no-rotate -
GeminiDpopRefresh design-b-no-rotate SignOutSticks
GeminiDpopRefresh design-b-rotate SignOutSticks
GeminiDpopRefresh mutant-unbounded-nonce-retry NonceRetryAtMostOnce
GeminiDpopRefresh mutant-clear-on-offline ClearOnlyWithCause
GeminiDpopRefresh mutant-decide-outside-lock NoSpentRefresh
GeminiDpopRefresh mutant-signout-unlocked SignOutSticks
GeminiDpopRefresh simulate-ideal simulate $sim
GeminiDpopRefresh simulate-nonideal simulate $sim
GoogleSignInCancel sign-in-design -
GoogleSignInCancel sign-in-today InputNeverWaitsOnStore
GoogleSignInCancel sign-in-mutant-mutex-held-across-wait InputNeverWaitsOnStore
GoogleSignInCancel sign-in-mutant-lock-wait-ignores-cancel CancelStopsLockWait
GoogleSignInCancel sign-in-mutant-check-before-lock RevokeWhatIsDropped
GoogleSignInCancel sign-in-mutant-cancel-error-only RevokeWhatIsDropped
GoogleSignInCancel sign-in-mutant-cancelled-save-fails RevokeWhatIsDropped
GoogleSignInCancel sign-in-mutant-cli-ignores-cancel ToldMatchesSaved
GoogleSignInCancel sign-in-mutant-await-save-returns-early ToldMatchesSaved
GoogleSignInCancel sign-in-mutant-digest-after-write OwnSaveRecognized
GoogleSignInCancel sign-in-mutant-digest-kept-on-fail DigestClearedOnFailure
GoogleSignInCancel sign-in-mutant-too-late-cancel-closes NoFalseForeignClose
GoogleSignInCancel sign-in-mutant-team-picker-inactive TeamPickerVisible
GoogleAccountRefresh account-design -
GoogleAccountRefresh account-today NoForeignRedeem
GoogleAccountRefresh account-mutant-refresh-expected ActiveOnlyByPick
GoogleAccountRefresh account-mutant-sign-in-saves-peek NoLostAccount
GoogleAccountRefresh account-mutant-load-outside-lock NoForeignRedeem
GoogleAccountRefresh account-mutant-sign-out-promotes ActiveOnlyByPick
EOF
