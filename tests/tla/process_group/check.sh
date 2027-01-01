#!/bin/sh
# Model-check the process group that fx runs a child in
# (src/core/shared/process_group.zig) and the ending signals, and require
# each config's expected verdict.
#
# design.cfg is the design and must pass. current.cfg is fx before the
# change: a signal at its default ends fx at once while a group lives, and
# fx's own handlers end fx without stopping the runs (NoGroupAfterEnd). Each
# mutant-*.cfg removes one part of the design, and the rule it names must
# catch it:
#
#   handler-ends    the forwarder kills the listed groups and   NoGroupAfterEnd
#                   ends fx at once, missing a child that was
#                   spawned but not yet listed
#   no-list-check   a run that lists its child after a stop     PromptStop
#                   lets the child run on
#   no-leave-check  the last run to leave never ends fx by the  temporal (Ends)
#                   signal the forwarder recorded
#   leave-first     a run leaves before it kills its group      NoGroupAfterEnd
#   no-wait         stopAll ends fx while a run is in flight    NoGroupAfterEnd
#   no-stop-all     fx's own handlers end fx without stopAll    NoGroupAfterEnd
#   take-ignored    the forwarder takes an ignored signal       IgnoredStaysIgnored
#   restore-any     the last run to leave puts a default back   ForeignKept
#                   over another part of fx's handler
#   hangup-skips-door  the window's hang-up while no turn runs    NoGroupAfterEnd
#                   stops without closing the door, so a run
#                   starts before SIGHUP's default comes back
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-no-wait
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ProcessGroup design -
ProcessGroup current NoGroupAfterEnd
ProcessGroup mutant-handler-ends NoGroupAfterEnd
ProcessGroup mutant-no-list-check PromptStop
ProcessGroup mutant-no-leave-check temporal
ProcessGroup mutant-leave-first NoGroupAfterEnd
ProcessGroup mutant-no-wait NoGroupAfterEnd
ProcessGroup mutant-no-stop-all NoGroupAfterEnd
ProcessGroup mutant-take-ignored IgnoredStaysIgnored
ProcessGroup mutant-restore-any ForeignKept
ProcessGroup mutant-hangup-skips-door NoGroupAfterEnd
VERDICTS
