#!/bin/sh
# Model-check RoomOwner, who owns fx ask's terminal output: the room task or
# the takers (finish, an outside prompt, teardown), in one record under the
# presenter's lock, and require each config's expected verdict.
#
# design.cfg must pass. mutant-double-await.cfg lets a second taker await the
# task the first one is stopping. mutant-lost-start.cfg clears the task's
# running mark after its last unlock, as fx did before, so a push in between
# starts no task and owed bytes wait with nothing to send them.
# mutant-drop-retired.cfg overwrites a full retired slot, so a task is never
# awaited before teardown.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<EOT
RoomOwner design -
RoomOwner mutant-double-await NoDoubleAwait
RoomOwner mutant-lost-start NoLostStart
RoomOwner mutant-drop-retired NoneLeftAtTeardown
EOT
