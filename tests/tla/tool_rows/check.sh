#!/bin/sh
# Model-check ToolRows, the lines of one live tool group while a turn runs,
# and require each config's expected verdict.
#
# design-a, design-b, design-b-twin, design-b-repeat, design-b-subagent, and
# design-b-subwait must pass.
# current-holds shows that origin/main keeps its lines when no frame paints
# while a label lags its call; current-skill-after-command shows the blank
# line it leaves when one does, and current-repeat the one a painted repeat
# leaves when it folds. Each mutant-*.cfg plants a bug in design B that its
# rules must catch.
# The simulate-*.cfg configs run random behaviors of design B in ideal and
# non-ideal conditions; SIM_RUNS sets how many (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOT
ToolRows design-a -
ToolRows design-b -
ToolRows design-b-twin -
ToolRows design-b-repeat -
ToolRows design-b-subagent -
ToolRows design-b-subwait -
ToolRows current-holds -
ToolRows current-skill-after-command LinesNeverShrink
ToolRows current-repeat LinesNeverShrink
ToolRows mutant-b-unsettled-row LinesNeverShrink
ToolRows mutant-b-first-row LinesNeverShrink
ToolRows mutant-b-fold-painted LinesNeverShrink
ToolRows mutant-b-unnamed-subagent LinesNeverShrink
ToolRows mutant-b-subwait-ignored LinesNeverShrink
ToolRows mutant-b-pending-short-shown NoPendingShortShown
ToolRows simulate-ideal simulate $sim
ToolRows simulate-nonideal simulate $sim
EOT
