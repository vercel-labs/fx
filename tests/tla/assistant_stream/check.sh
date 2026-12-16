#!/bin/sh
# Model-check how fx shows a streamed markdown reply while it arrives
# (StreamTail.tla), and the live reply's restore after a live /theme
# (RestoreReplay.tla, FXC-3667), and require each config's expected verdict.
#
# design-a and design-next-frame must pass every invariant and property.
# current-lag, current-word-paced, current-repair, design-b, and each mutant
# must each break the invariant it names. The simulate-*.cfg configs run random
# traces; SIM_RUNS sets how many (default 20000).
#
# restore-design must pass RestoreMatchesRetint and FloorIsDirect. The
# restore mutants for the pacer must break RestoreMatchesRetint, and the two for
# the retint's span stack (#5311's review) must break FloorIsDirect.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
StreamTail current-lag EveryWordVisible
StreamTail current-word-paced NextFrameShowsAll
StreamTail design-a -
StreamTail current-repair NoUnfinalCell
StreamTail design-next-frame -
StreamTail design-b CommittedIsPrefixOfFinal
StreamTail mutant-no-repair NoUnfinalMark
StreamTail mutant-tail-history HistoryOnlyCommitted
StreamTail mutant-commit-early CommittedIsPrefixOfFinal
StreamTail mutant-never-commit EndCommitsAll
StreamTail mutant-drop-waiting VisibleNeverShrinks
StreamTail mutant-delayed-reveal NextFrameShowsAll
StreamTail mutant-finish-ignores-tail NoLossAtFinish
StreamTail mutant-boundary-skips-pending BoundaryShowsPending
StreamTail mutant-reject-commits NoRejectedCommit
StreamTail mutant-blank-handoff RevealNeverShrinks
StreamTail mutant-duplicate-history CommittedIsPrefixOfFinal
StreamTail simulate-ideal simulate $sim
StreamTail simulate-nonideal simulate $sim
StreamTail simulate-next-frame simulate $sim
RestoreReplay restore-design -
RestoreReplay restore-design-collapse -
RestoreReplay restore-mutant-one-escape-per-channel RestoreMatchesRetint
RestoreReplay restore-mutant-color-only-retint RestoreMatchesRetint
RestoreReplay restore-mutant-tail-keeps-closes RestoreMatchesRetint
RestoreReplay restore-mutant-stale-gate RestoreMatchesRetint
RestoreReplay restore-mutant-collapsed-color-only RestoreMatchesRetint
RestoreReplay restore-mutant-attribute-close-is-closingfor FloorIsDirect
RestoreReplay restore-mutant-reopen-pushes FloorIsDirect
StagedPreview staged-design -
StagedPreview staged-mutant-throttle NoStallPastCap
StagedPreview staged-mutant-trim-visible AllVisibleLinesKept
StagedPreview staged-mutant-drop-skipped-delta AllVisibleLinesKept
StagedPreview staged-mutant-stale-retry NoStalePrefixAcrossRetry
StagedPreview staged-mutant-staged-history StagedNeverInHistory
StagedPreview staged-mutant-reject-commits NoRejectedCommit
BlockHandoff block-handoff-design -
BlockHandoff block-handoff-mutant-blank-handoff AtomicHandoffNoBlank
BlockHandoff block-handoff-mutant-duplicate-history HistoryExactlyOnce
BlockHandoff block-handoff-mutant-overflow-scrolls PreviewFitsArea
BlockHandoff block-handoff-mutant-unpause-on-resize PausedStaysPaused
BlockHandoff block-handoff-mutant-blank-shrink ShrinkKeepsFittingPreview
EOF
