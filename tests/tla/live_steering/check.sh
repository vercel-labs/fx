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
# WorkerDelivery.tla models the worker's side of a correction live steering
# posts (WorkerRuntime.postCorrection, src/core/agent/correction_delivery.zig).
# delivery-design.cfg and delivery-design-deep.cfg are the design and must
# pass. delivery-design-b.cfg reports taken and confirmed together as a
# request leaves and must break NoFalseConfirm; delivery-current-v1.cfg
# sends a correction the way v1 sends steering, which stops the stream or
# yields the running tool, and must break NeverInterrupts. Each
# delivery-mutant-*.cfg plants one defect:
#
#   retake-new-only     a retry reports only corrections no earlier
#                       request carried                         HostAccepts
#   report-history      a request reports every correction the
#                       model has seen                          Settled
#   confirm-inflight    a confirm skips earlier unconfirmed
#                       requests' corrections                   Settled
#   withdraw-drops      a withdrawn request's corrections are
#                       forgotten                               DeliveryTracked
#   finish-drops-queue  a turn's end drops what waits           NothingLost
#   take-mid-tool       a boundary takes corrections while a
#                       tool runs                               CallsPaired
#   double-take         a take leaves what it took queued       OnceInContext
#   no-note             a correction comes without fx's note    Noted
#   mail-reported       a subagent's report is reported taken   HostAccepts
#   tool-waits          a tool starts only once nothing waits   WorkNeverWaits
#
# bun tests/tla/drivers/live_steering/delivery.ts walks the real worker
# along the design's state graph.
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
WorkerDelivery delivery-design - -deadlock
WorkerDelivery delivery-design-deep - -deadlock
WorkerDelivery delivery-design-b NoFalseConfirm -deadlock
WorkerDelivery delivery-current-v1 NeverInterrupts -deadlock
WorkerDelivery delivery-mutant-retake-new-only HostAccepts -deadlock
WorkerDelivery delivery-mutant-report-history Settled -deadlock
WorkerDelivery delivery-mutant-confirm-inflight Settled -deadlock
WorkerDelivery delivery-mutant-withdraw-drops DeliveryTracked -deadlock
WorkerDelivery delivery-mutant-finish-drops-queue NothingLost -deadlock
WorkerDelivery delivery-mutant-take-mid-tool CallsPaired -deadlock
WorkerDelivery delivery-mutant-double-take OnceInContext -deadlock
WorkerDelivery delivery-mutant-no-note Noted -deadlock
WorkerDelivery delivery-mutant-mail-reported HostAccepts -deadlock
WorkerDelivery delivery-mutant-tool-waits WorkNeverWaits -deadlock
WorkerDelivery delivery-simulate-ideal simulate -simulate num=20000 -depth 40 -seed 1 -deadlock
WorkerDelivery delivery-simulate-nonideal simulate -simulate num=20000 -depth 40 -seed 1 -deadlock
VERDICTS
