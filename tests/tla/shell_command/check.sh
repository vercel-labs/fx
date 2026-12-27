#!/bin/sh
# Model-check the shell command models with TLC and require each config's
# expected verdict.
#
# GitAdmission (src/core/shell_command/safe_git.zig): how an agent git command
# is planned, admitted, and run in every permission mode and shell environment,
# and how a workspace capture writes into fx's own store. git-admission.cfg must
# pass; git-admission-mutation.cfg plants a bug that HoldSafety must catch, and
# the git-admission-capture-*-mutation.cfg files plant a store route that reads
# the repository, which CaptureNeverFires and CaptureLeavesUserIndex must catch.
#
# ShellContract: one model turn through the shell tool, for the design fx
# implements ("current") and a redesign ("proposed"). proposed.cfg and
# current-holds.cfg must pass. Each current-*.cfg shows a property the current
# design breaks, and each mutant-*.cfg plants a bug that its property must
# catch.
#
# FailureStreak (src/core/agent/runtime/tool_admission.zig
# ShellExecutionFailureRetryState): when repeated shell failures end a turn.
# failure-streak.cfg must pass. failure-streak-current.cfg is fx before the
# streak restarted on a file change, which breaks EditedRetryContinues, and
# each failure-streak-mutant-*.cfg plants a bug that its property must catch.
# failure-streak-key-order.cfg writes one command in two spellings, such as
# its fields in another order, and must pass; failure-streak-key-order-
# current.cfg is fx before its streaks read parsed arguments, which counts
# each spelling apart and breaks BlindLoopBounded.
#
# Run the real binary through every modeled shell call and every failure
# streak, and have TLC replay what it did:
#   bun test ../drivers/shell_command/
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
GitAdmission git-admission - -deadlock
GitAdmission git-admission-mutation HoldSafety -deadlock
GitAdmission git-admission-nul-mutation DirectNeverFires -deadlock
GitAdmission git-admission-capture-mutation CaptureNeverFires -deadlock
GitAdmission git-admission-capture-index-mutation CaptureLeavesUserIndex -deadlock
GitAdmission git-admission-reversible-mutation NoUnreviewedPlainGit -deadlock
GitAdmission git-admission-wrapped-hold-mutation HoldSafety -deadlock
ShellContract proposed -
ShellContract current-holds -
ShellContract current-completeness Completeness
ShellContract current-history HistoryFidelity
ShellContract current-zsh ZshForgiving
ShellContract mutant-admission-raw AdmissionConsistency
ShellContract mutant-guess Exactness
ShellContract mutant-repair-word Exactness
ShellContract mutant-repair-corrupted Exactness
FailureStreak failure-streak - -deadlock
FailureStreak failure-streak-current EditedRetryContinues -deadlock
FailureStreak failure-streak-mutant-any-write BlindLoopBounded -deadlock
FailureStreak failure-streak-mutant-late BlindLoopBounded -deadlock
FailureStreak failure-streak-mutant-early StopsOnlyAfterLimit -deadlock
FailureStreak failure-streak-key-order - -deadlock
FailureStreak failure-streak-key-order-current BlindLoopBounded -deadlock
EOF
