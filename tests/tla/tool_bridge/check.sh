#!/bin/sh
# Model-check the sweep of stale fx mcp call socket folders
# (SocketSweep.tla) with TLC and require each config's expected verdict.
#
# socket-sweep.cfg and socket-sweep-three.cfg are the design and must pass. socket-sweep-witness.cfg must
# fail NeverSwept, which shows a killed fx's folder does get removed. Each
# socket-sweep-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   no-socket-check  a live file with a free lock is taken as stale    NoLiveFolderRemoved
#   lock-ignored     a held lock does not stop the removal             NoLiveFolderRemoved
#   follow-foreign   another user's folder, or a link, is swept        ForeignUntouched
#   open-blocks      the open of a FIFO live file waits forever        NeverStuck
#   follow-live      a live file that is a link is followed            HostileUntouched
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh socket-sweep socket-sweep-mutation-no-socket-check
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SocketSweep socket-sweep -
SocketSweep socket-sweep-three -
SocketSweep socket-sweep-witness NeverSwept
SocketSweep socket-sweep-mutation-no-socket-check NoLiveFolderRemoved
SocketSweep socket-sweep-mutation-lock-ignored NoLiveFolderRemoved
SocketSweep socket-sweep-mutation-follow-foreign ForeignUntouched
SocketSweep socket-sweep-mutation-open-blocks NeverStuck
SocketSweep socket-sweep-mutation-follow-live HostileUntouched
VERDICTS
