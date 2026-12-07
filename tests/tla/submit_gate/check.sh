#!/bin/sh
# Model-check SubmitGate, what Enter does while a prompt waits to start, and
# require each config's expected verdict.
#
# design.cfg must pass. current-local.cfg, current-pending.cfg, and
# current-drop.cfg show fx before the change: a local command held back by a
# waiting prompt, a second pending prompt from a command that sends one, and a
# session change that drops a prompt the worker does not have yet with no
# notice. Each mutant-*.cfg plants one bug in the design that its rule must
# catch.
#
# The E2E tests "/trace runs while a prompt waits for a skill refresh that mod
# pin locks hold back" and "/new while a prompt waits for a skill refresh says
# the prompt was not sent" in tests/e2e/mods.test.ts run the real binary
# through the adopted phase.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<CHECKS
SubmitGate design -
SubmitGate current-local LocalCommandRuns
SubmitGate current-pending OnePending
SubmitGate mutant-gate-skips-queued LocalCommandRuns
SubmitGate mutant-install-asserts OnePending
SubmitGate current-drop NoSilentDrop
SubmitGate mutant-drop-silently NoSilentDrop
CHECKS
