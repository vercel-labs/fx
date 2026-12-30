#!/bin/sh
# Model-check FlowLedger, the one record that owns the boundary between a
# resumed history written to scrollback and the live view, and require each
# config's verdict. The design-* configs must pass; current shows the
# catch-up before this design hiding the live turn, main shows the older
# one-frame write, and each mutant-* plants one bug its property must catch.
# launch-design must pass and launch-main, the launch cursor wait before the
# design, must invent blank rows above fx (NoInventedRows); launch-before-fence,
# the wait that the theme probe's fence did not end, must break WaitEndsAtFence,
# and mutant-fence-drops-answer, which checks the fence before the answer in the
# same read, must break NoInventedRows.
# OwedQueue checks the bytes fx owes a busy terminal: owed-design must pass,
# and each owed-mutant-* plants one bug its property must catch.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 30 -seed 1"
tlc_verdicts "$@" <<CHECKS
FlowLedger design -
FlowLedger design-noshell -
FlowLedger design-tiny -
FlowLedger design-live -
FlowLedger design-tall -
FlowLedger design-tall-live -
FlowLedger current LiveShown
FlowLedger main FrameBudget
FlowLedger mutant-count-written LedgerExact
FlowLedger mutant-start-below-top ScrollbackOrdered
FlowLedger mutant-publish-mutable ScrollbackOrdered
FlowLedger mutant-alt-write LedgerExact
FlowLedger mutant-drop-debt LedgerExact
FlowLedger mutant-spin NoBusyFrames
FlowLedger mutant-recover-holds NoBusyFrames
FlowLedger mutant-recut-drops-behind temporal
FlowLedger mutant-reset-resends NoBusyFrames
FlowLedger mutant-replay-keeps-receipt LedgerExact
FlowLedger mutant-replay-extra-line LedgerExact
FlowLedger mutant-frame-while-owed OneFrameOwed
FlowLedger mutant-partial-counts-plan LedgerExact
FlowLedger mutant-partial-drops-debt LedgerExact
FlowLedger mutant-partial-moves-view LiveShown
FlowLedger mutant-partial-scrolls-screen ScrollbackOrdered
FlowLedger mutant-no-progress temporal
FlowLedger mutant-stale-prepare LiveShown
FlowLedger mutant-pacing-flag temporal
FlowLedger mutant-prepare-all FramePrepareBound
FlowLedger design-keys -
FlowLedger main-keys KeyWaitsForOneSlice
FlowLedger mutant-slice-ignores-keys KeyWaitsForOneSlice
FlowLedger keys-wait-one-slice KeyBeforeSlices
FlowLedger mutant-key-frame-slices KeyBeforeSlices
FlowLedger mutant-rewrite-drops-owed temporal
FlowLedger mutant-rebase-drops-passed temporal
FlowLedger design-busy -
FlowLedger design-busy-slow -
FlowLedger design-busy-scroll -
FlowLedger design-busy-tall -
FlowLedger current-busy-retry NoBusyFrames
FlowLedger current-busy-append ScrollbackOrdered
FlowLedger mutant-band-whole NoBusyFrames
FlowLedger mutant-band-whole-stuck temporal
FlowLedger mutant-resume-at-base ScrollbackOrdered
FlowLedger mutant-append-past-cut ScrollbackOrdered
FlowLedger mutant-rewrite-trusted ScrollbackOrdered
FlowLedger mutant-distrust-written NoBusyFrames
FlowLedger mutant-defer-forever NoBusyFrames
FlowLedger mutant-defer-forever-cut temporal
FlowLedger mutant-scroll-after-deferral ScrollbackOrdered
FlowLedger mutant-scroll-after-growback ScrollbackOrdered
FlowLedger mutant-cut-defer-trusted ScrollbackOrdered
FlowLedger mutant-cut-top-trusted ScrollbackOrdered
FlowLedger mutant-shadow-lost-trusted ScrollbackOrdered
FlowLedger mutant-rebase-keeps-top ScrollbackOrdered
FlowLedger launch-design -
FlowLedger launch-main NoInventedRows
FlowLedger mutant-launch-silent NoInventedRows
FlowLedger mutant-launch-no-reanchor NoInventedRows
FlowLedger launch-before-fence WaitEndsAtFence
FlowLedger mutant-fence-drops-answer NoInventedRows
OwedQueue owed-design -
OwedQueue owed-mutant-replace OwedInOrder
OwedQueue owed-mutant-progress-appends ProgressBounded
OwedQueue owed-mutant-title-appends TitleBounded
OwedQueue owed-mutant-drain-needs-frame temporal
FlowLedger simulate-ideal simulate $sim
FlowLedger simulate-nonideal simulate $sim
CHECKS
