#!/bin/sh
# Model-check the shared gateway cancel watcher hub (WatcherHub.tla;
# `GatewayCancelWatcher` and `watcher_hub` in `src/gateway/client.zig`) with
# TLC and require each config's expected verdict.
#
# watcher-hub.cfg is the design and must pass. Each watcher-hub-mutation-*.cfg
# plants one defect, and the rule it names must catch it:
#
#   no-wait-in-step    unregister frees an entry while a step runs   NoUseAfterFree
#   no-wait-stopping   register spawns while a prior task is joining NoDoubleTask
#   no-broadcast-idle  join-done omits the broadcast on -> "idle"    temporal
#   no-take-task       unregister leaves hub_task set while stopping NoDoubleJoin
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh watcher-hub watcher-hub-mutation-no-wait-in-step
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
WatcherHub watcher-hub -
WatcherHub watcher-hub-mutation-no-wait-in-step NoUseAfterFree
WatcherHub watcher-hub-mutation-no-wait-stopping NoDoubleTask
WatcherHub watcher-hub-mutation-no-broadcast-idle temporal
WatcherHub watcher-hub-mutation-no-take-task NoDoubleJoin
VERDICTS
