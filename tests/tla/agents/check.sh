#!/bin/sh
# Model-check WorkerStart, when a chat's worker thread starts and when it is
# joined (FXC-4422), and require each config's expected verdict.
#
# current.cfg is fx before FXC-4422, which started the thread when the chat
# opened, so an idle chat held one (IdleHoldsNoThread). design-a.cfg, the
# design fx implements, starts it in the admission that offers the chat its
# first work, before that admission queues, and design-a-wide.cfg checks it
# with three chats and two pieces of work each. design-b.cfg, a main loop pass
# that starts the thread of each chat with queued work, keeps the other rules
# and WorkRuns, but design-b-window.cfg shows the window in which its queued
# work has no thread (NoStrandedWork). Each mutant removes one guard of
# design a. SIM_RUNS sets how many runs each simulation makes (default 20000).
#
# Run the built fx along the design: bun test ./tests/tla/drivers/agents/
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 30 -seed 1"
tlc_verdicts "$@" <<EOT
WorkerStart current IdleHoldsNoThread
WorkerStart design-a -
WorkerStart design-a-wide -
WorkerStart design-b -
WorkerStart design-b-window NoStrandedWork
WorkerStart mutant-start-after-queue NoStrandedWork
WorkerStart mutant-mail-no-start NoStrandedWork
WorkerStart mutant-no-stop-guard JoinedWhenClosed
WorkerStart simulate-ideal simulate $sim
WorkerStart simulate-nonideal simulate $sim
EOT
