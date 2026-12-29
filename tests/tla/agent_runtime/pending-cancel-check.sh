#!/bin/sh
# Model-check PendingCallScope cancel, settle, and immediate-stop conflict
# outcomes (src/core/agent/runtime/orchestrator.zig) with TLC and require each
# config's expected verdict.
#
# PendingCancel.tla is a standalone sibling spec written ahead of the product
# fix. pending-cancel-fixed.cfg is the design and must pass with zero
# violations. Each pending-cancel-bug-*.cfg plants one defect, and the rule it
# names must catch it:
#
#   drop-finished         cancelAndPrepend skips buffered finished slots       EveryStartedHasExactlyOneOutcome
#   drop-tail-cancelled   persistCancelled drops remaining[1..] to pending UI  EveryStartedHasExactlyOneOutcome
#   skip-poll-terminal    cancelAndPrepend skips polling exited_unpolled slots FinishedPreservedAsCompleted
#   conflict-overwrite    resolveConflict(.immediate_stop) overwrites finished FinishedPreservedAsCompleted
#
# pending-cancel-witness-reordered.cfg proves the invariants are non-vacuous by
# reaching a cancel from [1=running, 2=finished, 3=running] plus unstarted 4
# that persists [1=aborted, 2=completed, 3=aborted] in call_index order and
# {4} only in cancelled_pending_calls (NoReorderedWitness violated).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./pending-cancel-check.sh
#   ./pending-cancel-check.sh pending-cancel-fixed
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./pending-cancel-check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
PendingCancel pending-cancel-fixed -
PendingCancel pending-cancel-bug-drop-finished EveryStartedHasExactlyOneOutcome
PendingCancel pending-cancel-bug-drop-tail-cancelled EveryStartedHasExactlyOneOutcome
PendingCancel pending-cancel-bug-skip-poll-terminal FinishedPreservedAsCompleted
PendingCancel pending-cancel-bug-conflict-overwrite FinishedPreservedAsCompleted
PendingCancel pending-cancel-witness-reordered NoReorderedWitness
VERDICTS
