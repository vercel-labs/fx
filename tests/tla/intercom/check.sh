#!/bin/sh
# Model-check the Intercom models.
#
# IntercomSwitch.tla is experimental.intercom, the personal switch (FXC-4543).
# design-b (the code) and design-a must pass. current, fx before the switch,
# must break SetSavesTheWord. design-a-starts must break
# InvalidValueStillStarts: in design a, the rule of every other typed switch,
# a value of the wrong type refuses the launch; in design b fx ignores that
# value alone and starts with Intercom off. Each mutant-* plants one bug in
# design b and must fail the rule named in its verdict below.
# simulate-ideal (fx config and launches only) and simulate-nonideal (with
# hand edits) run random walks; SIM_RUNS sets how many (default 20000).
#
# tests/tla/drivers/intercom/switch.ts walks the built fx along the walk-*
# configs. Needs Java 11+ and tla2tools.jar, as ../README.md describes. CI
# does not run this check.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
IntercomSwitch current SetSavesTheWord
IntercomSwitch design-b -
IntercomSwitch design-a -
IntercomSwitch design-a-starts InvalidValueStillStarts
IntercomSwitch mutant-workspace-entry LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-project LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-lenient-type LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-default-on LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-live-read RunningKeepsLaunchValue
IntercomSwitch mutant-flip SetSavesTheWord
IntercomSwitch mutant-refused-write RefusedWritesNothing
IntercomSwitch mutant-drop-others OthersKept
IntercomSwitch simulate-ideal simulate $sim
IntercomSwitch simulate-nonideal simulate $sim
EOF
