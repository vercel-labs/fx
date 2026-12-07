#!/bin/sh
# Model-check SubmitGate, what Enter does while a prompt waits to start, and
# require each config's expected verdict.
#
# design.cfg must pass. current-local.cfg and current-pending.cfg show fx
# before the change: a local command held back by a waiting prompt, and a
# second pending prompt from a command that sends one. Each mutant-*.cfg
# plants one bug in the design that its rule must catch.
#
# The E2E test "/trace runs while a prompt waits for a skill refresh that mod
# pin locks hold back" in tests/e2e/mods.test.ts runs the real binary through
# the adopted phase.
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
CHECKS
