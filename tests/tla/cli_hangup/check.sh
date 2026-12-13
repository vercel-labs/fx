#!/bin/sh
# Model-check CliHangup: CLI read/write hang-up classification vs open-terminal
# and file errors, CliHangupEffects: no effect after a hang-up, and CliHangupAsk: fx ask's refused or retried
# request and subagent tree after a hang-up (`src/core/cli/`, `src/core/auth/`, `src/ui/ask_presentation.zig`,
# `src/core/app/app_entry_runtime.zig`).
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
CliHangup current GoneIsQuiet
CliHangup design-a -
CliHangup design-b GoneIsQuiet
CliHangup mutant-swallow-catch GoneIsQuiet
CliHangup mutant-erase-eio GoneIsQuiet
CliHangup mutant-blind-eio OpenErrorIsReported
CliHangup mutant-ignore-hup-eof GoneIsQuiet
CliHangup simulate-ideal simulate $sim
CliHangup simulate-nonideal simulate $sim
CliHangupEffects effects-current NoEffectAfterGone
CliHangupEffects effects-design-a -
CliHangupEffects effects-design-b NoEffectAfterGone
# design-b fails even with both streams on the terminal: a hang-up after its
# status line is written and before the check is one no failed write can show.
CliHangupEffects effects-design-b-ideal NoEffectAfterGone
CliHangupEffects effects-mutant-skip-plain NoEffectAfterGone
CliHangupEffects effects-mutant-stdout-only NoEffectAfterGone
CliHangupEffects effects-mutant-stderr-only NoEffectAfterGone
CliHangupEffects effects-mutant-closed-counts ClosedIsNotGone
CliHangupEffects effects-simulate-ideal simulate $sim
CliHangupEffects effects-simulate-nonideal simulate $sim
CliHangupAsk ask-design -
CliHangupAsk ask-today-quiet RefusedAfterGoneIsQuiet
CliHangupAsk ask-today-tree NoTurnAfterGone
CliHangupAsk ask-mutant-presenter-only RefusedAfterGoneIsQuiet
CliHangupAsk ask-mutant-tree-question-only NoTurnAfterGone
CliHangupAsk ask-mutant-retry-unpolled NoResendAfterGone
EOF
