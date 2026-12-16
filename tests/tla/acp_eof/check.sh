#!/bin/sh
# Model-check AcpEof: stdin EOF vs outbound requests (permission, host tool,
# journal flush) in src/acp/server.zig and src/acp/prompt.zig.
#
# design-a and design-b, which are `fx acp` (Host fx_acp: the end of input while
# a prompt runs closes fx), and design-a-libfx, where the end of input cancels
# and reaps, must pass. current shows the old unbounded wait after EOF;
# mutant-* plant single defects that their named invariants must catch, and
# mutant-eof-cancels is `fx acp` before the close (EofLeavesRunningTurnOpen),
# and mutant-eof-closes-cancelled keeps a prompt the client cancelled
# (CancelledNeverLeftOpen).
# simulate-ideal and simulate-nonideal run random simulation walks.
#
# CatalogWait: a request on the reader's thread waits for the model catalog's
# load while the client sends lines, a cancel, or EOF (src/acp/input_watch.zig).
# catalog-wait-design must pass; catalog-wait-current is fx before the watch,
# where EOF and the cancel wait for the load; each catalog-wait-mutant-* must
# fail its named check.
#
# CatalogUpdate: a setup reply lists what fx holds while the catalog's first
# load may still run, and one config_option_update follows when the load
# lands and changes it (src/acp/catalog_update.zig), and a mode reply during a
# turn reads the catalog only under the lock the turn's adoption takes, and
# the reader reads the load only while no turn runs.
# catalog-update-design
# must pass; catalog-update-current is fx before it, whose reply waits for
# the load; each catalog-update-mutant-* must fail its named check.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
AcpEof current NoWaitAfterEof
AcpEof design-a -
AcpEof design-b -
AcpEof design-a-libfx -
AcpEof mutant-eof-cancels EofLeavesRunningTurnOpen
AcpEof mutant-eof-closes-cancelled CancelledNeverLeftOpen
AcpEof mutant-no-check NoWaitAfterEof
AcpEof mutant-unlocked NoWaitAfterEof
AcpEof mutant-cancel-latch ClientStillServed
AcpEof mutant-b-no-loop NoWaitAfterEof
AcpEof mutant-drop-answered AnsweredNeverEndsCancelled
AcpEof simulate-ideal simulate $sim
AcpEof simulate-nonideal simulate $sim
CatalogWait catalog-wait-current temporal
CatalogWait catalog-wait-design -
CatalogWait catalog-wait-mutant-eof-ignored temporal
CatalogWait catalog-wait-mutant-skip-buffered temporal
CatalogWait catalog-wait-mutant-no-join OneReader
CatalogWait catalog-wait-mutant-drop-buffered InOrder
CatalogWait catalog-wait-mutant-any-cancel OnlyItsCancel
CatalogWait catalog-wait-mutant-reread-after-end deadlock
CatalogWait catalog-wait-mutant-result-after-flag ResultOnlyWithoutFlag
CatalogWait catalog-wait-mutant-stop-skips-input StopReadsArrived
CatalogUpdate catalog-update-design -
CatalogUpdate catalog-update-current temporal
CatalogUpdate catalog-update-mutant-load-thread-sends UpdateAfterReply
CatalogUpdate catalog-update-mutant-unchanged UpdateChanges
CatalogUpdate catalog-update-mutant-send-on-failure NoUpdateOnFailure
CatalogUpdate catalog-update-mutant-no-wake temporal
CatalogUpdate catalog-update-mutant-lost-wake temporal
CatalogUpdate catalog-update-mutant-no-quiet-wake temporal
CatalogUpdate catalog-update-mutant-busy-reads-input temporal
CatalogUpdate catalog-update-mutant-taken-load-reads-input temporal
CatalogUpdate catalog-update-mutant-adopt-during-prompt CatalogStillDuringPrompt
CatalogUpdate catalog-update-mutant-cancel-ignored temporal
CatalogUpdate catalog-update-mutant-no-wake-after-turn temporal
CatalogUpdate catalog-update-mutant-turn-after-wait-ended NoTurnAfterWaitEnded
CatalogUpdate catalog-update-mutant-cancel-after-load-missed NoTurnAfterWaitEnded
CatalogUpdate catalog-update-mutant-unlocked-mode-reply ReplyNeverReadsAdoption
CatalogUpdate catalog-update-mutant-eager-load-read NoLoadReadDuringTurn
EOF
