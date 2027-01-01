#!/bin/sh
# Model-check live steering v2 (src/core/live_steering/live_steering.zig) with
# TLC, and require each config's expected verdict.
#
# design.cfg and design-deep.cfg are the design and must pass. Each
# mutant-*.cfg plants one defect, and the rule it names must catch it:
#
#   tool-waits-for-talker  a tool starts only once no Talker
#                          request is out                         WorkNeverWaits
#   late-reply-posts       a late Talker reply posts its input
#                          again                                  PostOnce
#   clarify-blocks         an open question holds later posts back NothingReadyWaits
#   out-of-order           a decided input posts before an earlier
#                          one is decided                          OrderKept
#   no-receipt             an accepted input gets no receipt       ReceiptFirst
#   close-saves-handed     a close saves inputs the worker has     PostOnce
#   unbounded-talker       every admitted input gets a Talker
#                          request                                 TalkerBounded
#   status-posts           a status reply also posts its input     NoRevival
#   close-saves-withdrawn  a close saves a withdrawn input         NoRevival
#
# simulate-ideal.cfg and simulate-nonideal.cfg check 20,000 random behaviors
# of up to 60 steps past the exhaustive bounds, without and with faults.
#
# bun tests/tla/drivers/live_steering/driver.ts walks the module along the
# design's state graph.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-late-reply-posts
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
LiveSteering design -
LiveSteering design-deep -
LiveSteering mutant-tool-waits-for-talker WorkNeverWaits
LiveSteering mutant-late-reply-posts PostOnce
LiveSteering mutant-clarify-blocks NothingReadyWaits
LiveSteering mutant-out-of-order OrderKept
LiveSteering mutant-no-receipt ReceiptFirst
LiveSteering mutant-close-saves-handed PostOnce
LiveSteering mutant-unbounded-talker TalkerBounded
LiveSteering mutant-status-posts NoRevival
LiveSteering mutant-close-saves-withdrawn NoRevival
LiveSteering simulate-ideal simulate -simulate num=20000 -depth 60 -seed 1
LiveSteering simulate-nonideal simulate -simulate num=20000 -depth 60 -seed 1
VERDICTS
