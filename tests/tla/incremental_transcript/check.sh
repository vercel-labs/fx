#!/bin/sh
# Model-check IncrementalTranscript, what one transcript preparation and one
# store mutation cost and whether the rows shown stay a full render's, and
# require each config's expected verdict.
#
# design-ashadow.cfg is design a's floor and memo with today's shadow copies
# and frozen prefix key; command output writes apply in place, as design a's
# do, while other mutations still use a shadow copy. It must pass, while
# limit-ashadow-scan and limit-ashadow-copy show the hashing and the copies
# it still pays. design-ashadow-append.cfg models plain clean recorded appends
# applying in place over a non-empty session, and
# mutant-append-writes-before-reserve.cfg applies an append before its
# reservation, which Atomic must catch.
#
# design-c.cfg is the code now: design ashadow with a row floor beside the
# group floor, so a command output write rebuilds only its rows. It must pass its
# correctness and rebuild bounds, and each mutant-c-*.cfg plants one bug in
# it that its property must catch. design-c-ideal.cfg is design c with no
# rare event. Only it and the ideal mutants check the assistant tail and
# loose rows: with the rare events too, design-c.cfg does not end.
#
# design-a.cfg and current-holds.cfg must pass. design-b.cfg must pass its
# correctness and rebuild bounds; limit-b-scan.cfg shows the scan design b
# still pays per preparation. Each current-*.cfg shows a cost bound today's
# code breaks, and each mutant-*.cfg plants one bug in a design that its
# property must catch. The simulate-*.cfg configs run random behaviors of
# design a in ideal and non-ideal conditions; SIM_RUNS sets how many
# (default 20000).
#
# CommitRebase.tla checks when a store commit keeps the committed anchor
# without a rebase. rebase-design.cfg, the code now, must pass;
# rebase-main.cfg, the rule before, rebases at a command's end that drops
# only hidden rows and must break DropOnlySkips; each rebase-mutant-*.cfg
# skips on a weaker rule and must break the named law: rebase-mutant-no-text
# keeps the anchor after an entry it names grew a row.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOT
IncrementalTranscript design-ashadow -
IncrementalTranscript design-ashadow-append -
IncrementalTranscript mutant-append-writes-before-reserve Atomic
IncrementalTranscript limit-ashadow-scan BoundedScan
IncrementalTranscript limit-ashadow-copy BoundedCopy
IncrementalTranscript mutant-ashadow-missed-bump ShownMatchesFull
IncrementalTranscript mutant-split-group ShownMatchesFull
IncrementalTranscript mutant-noop-moves-floor BoundedRebuild
IncrementalTranscript mutant-shadow-writes-memo ShownMatchesFull
IncrementalTranscript design-c -
IncrementalTranscript design-c-ideal -
IncrementalTranscript mutant-c-status-tagged-row ShownMatchesFull
IncrementalTranscript mutant-c-row-widens-to-group BoundedRebuild
IncrementalTranscript mutant-c-output-notes-nothing ShownMatchesFull
IncrementalTranscript mutant-c-skips-closed-group ShownMatchesFull
IncrementalTranscript mutant-c-tail-notes-nothing ShownMatchesFull
IncrementalTranscript mutant-c-stops-at-loose ShownMatchesFull
IncrementalTranscript mutant-c-shadow-drops-tail ShadowMatchesFull
IncrementalTranscript design-a -
IncrementalTranscript design-b -
IncrementalTranscript current-holds -
IncrementalTranscript current-rebuild BoundedRebuild
IncrementalTranscript current-scan BoundedScan
IncrementalTranscript current-copy BoundedCopy
IncrementalTranscript limit-b-scan BoundedScan
IncrementalTranscript limit-bshadow-copy BoundedCopy
IncrementalTranscript mutant-missed-bump ShownMatchesFull
IncrementalTranscript mutant-floor-skips-reach ShownMatchesFull
IncrementalTranscript mutant-memo-on-screen ShownMatchesFull
IncrementalTranscript mutant-memo-ignores-width ShownMatchesFull
IncrementalTranscript mutant-resize-live-only ResizeReprints
IncrementalTranscript mutant-apply-before-reserve Atomic
IncrementalTranscript mutant-key-skips-ended ShownMatchesFull
CommitRebase rebase-design -
CommitRebase rebase-main DropOnlySkips
CommitRebase rebase-mutant-no-text KeptRowOwners
CommitRebase rebase-mutant-flow-only AnchorEntriesExist
CommitRebase rebase-mutant-no-order AnchorInOrder
IncrementalTranscript simulate-ideal simulate $sim
IncrementalTranscript simulate-nonideal simulate $sim
ViewportRules shell-rules -
ViewportRules mutant-ignores-queued ShownMatchesFull
ViewportRules mutant-only-new-queued ShownMatchesFull
ViewportRules mutant-note-first-diff ShownMatchesFull
ViewportRules mutant-hidden-marks-count ShownMatchesFull
EOT
