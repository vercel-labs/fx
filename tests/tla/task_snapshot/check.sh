#!/bin/sh
# Model-check the task snapshot the Fast Talker reads
# (src/core/task_snapshot/task_snapshot.zig) with TLC, and require each
# config's expected verdict.
#
# design.cfg is the design and must pass. Each mutant-*.cfg plants one
# defect, and the rule it names must catch it:
#
#   silence-passes  a turn's end marks an open tool call confirmed Faithful
#   no-owner-check  a board takes another conversation's report   NoMix
#   older-wins      an older report replaces a newer fact         NewestWins
#   no-floor        a late report revives a dropped fact's old
#                   result                                        NewestWins
#   silent-drop     a full board drops a fact without counting it LeftOutCounted
#   no-drop         a full board takes one more fact              Bounded
#   full-waits      a report waits while the board is full of
#                   open facts                                    ReadNeverWaits
#   stale-publish   an old copy replaces a newer published one    PublishedNewest
#
# simulate-ideal.cfg and simulate-nonideal.cfg check 10,000 random behaviors
# of up to 40 steps past the exhaustive bounds, without and with the host's
# mistakes.
#
# bun tests/tla/drivers/task_snapshot/driver.ts walks the module along the
# design's state graph.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-no-floor
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
TaskSnapshot design -
TaskSnapshot mutant-silence-passes Faithful
TaskSnapshot mutant-no-owner-check NoMix
TaskSnapshot mutant-older-wins NewestWins
TaskSnapshot mutant-no-floor NewestWins
TaskSnapshot mutant-silent-drop LeftOutCounted
TaskSnapshot mutant-no-drop Bounded
TaskSnapshot mutant-full-waits ReadNeverWaits
TaskSnapshot mutant-stale-publish PublishedNewest
TaskSnapshot simulate-ideal simulate -simulate num=10000 -depth 40 -seed 1
TaskSnapshot simulate-nonideal simulate -simulate num=10000 -depth 40 -seed 1
VERDICTS
