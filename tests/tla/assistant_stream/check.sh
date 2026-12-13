#!/bin/sh
# Model-check how fx shows a streamed markdown reply while it arrives
# (StreamTail.tla), and the paced reply's restore after a live /theme
# (RestoreReplay.tla, FXC-3667), and require each config's expected verdict.
#
# design-a, design-paced, and design-chunked must pass every invariant and property. current-lag,
# current-paced, current-gate, current-repair, design-b, and each mutant must each
# break the invariant it names. The simulate-*.cfg configs run random traces; SIM_RUNS
# sets how many (default 20000).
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
StreamTail current-paced SmoothReveal
StreamTail current-gate SmoothReveal
StreamTail design-a -
StreamTail current-repair NoUnfinalCell
StreamTail design-paced -
StreamTail design-chunked -
StreamTail design-b CommittedIsPrefixOfFinal
StreamTail mutant-no-repair NoUnfinalMark
StreamTail mutant-tail-history HistoryOnlyCommitted
StreamTail mutant-commit-early CommittedIsPrefixOfFinal
StreamTail mutant-never-commit EndCommitsAll
StreamTail mutant-drop-waiting VisibleNeverShrinks
StreamTail mutant-finish-ignores-tail NoLossAtFinish
StreamTail mutant-boundary-flush BoundaryAfterQueue
StreamTail mutant-reject-commits NoRejectedCommit
StreamTail mutant-no-age-cap BoundedStall
StreamTail mutant-cut-replays RevealNeverShrinks
StreamTail mutant-burst-when-fits SmoothReveal
StreamTail mutant-burst-paced BurstShowsAtOnce
StreamTail simulate-ideal simulate $sim
StreamTail simulate-nonideal simulate $sim
StreamTail simulate-paced simulate $sim
StreamTail simulate-chunked simulate $sim
RestoreReplay restore-design -
RestoreReplay restore-design-collapse -
RestoreReplay restore-mutant-one-escape-per-channel RestoreMatchesRetint
RestoreReplay restore-mutant-color-only-retint RestoreMatchesRetint
RestoreReplay restore-mutant-tail-keeps-closes RestoreMatchesRetint
RestoreReplay restore-mutant-stale-gate RestoreMatchesRetint
RestoreReplay restore-mutant-collapsed-color-only RestoreMatchesRetint
RestoreReplay restore-mutant-attribute-close-is-closingfor FloorIsDirect
RestoreReplay restore-mutant-reopen-pushes FloorIsDirect
EOF
