#!/bin/sh
# Model-check who billed each request of one session
# (src/core/session_usage/session_usage.zig, D121) with TLC and require each
# config's expected verdict.
#
# session-usage.cfg is the design and must pass: each recorded request
# counts once through every stop and resume, the D92 totals hold its tokens
# as the providers record does, and an open request keeps its newest
# evidence: its newest price, and its newest count unless a delivery left
# the count out. Each witness-*.cfg
# must be violated, which shows the state it names is reachable:
#
#   confirm-after-resume  a confirmation replaces a kept pending price  NoConfirmAfterResume
#   settled               a named request settles                      NoSettledNamed
#   late-duplicate        evidence after its request settled counts     CountedOnce
#                         twice, the bound D121 names
#
# Each mutant-*.cfg plants one defect, and the rule it names must catch it:
#
#   replay-on-resume  a resume records the saved requests again   CountedOnce
#   no-dedupe         the same request again is a new entry       CountedOnce
#   count-replaced    the totals count a repeated request again   TotalsMatch
#   totals-apart      the totals go in a second write             TotalsMatch
#   keep-first        a confirmation keeps the first evidence     NewestEvidence
#   totals-keep-first newer counts change the record, not the     TotalsMatch
#                     totals
#   forget-count      a delivery with no count forgets the known  NewestEvidence
#                     one
#
# tests/tla/drivers/session_usage/walk.ts walks the real module along the
# model's state graph; run it with --self-check after this script.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh session-usage mutant-no-dedupe
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SessionUsage session-usage -
SessionUsage witness-confirm-after-resume NoConfirmAfterResume
SessionUsage witness-settled NoSettledNamed
SessionUsage witness-late-duplicate CountedOnce
SessionUsage mutant-replay-on-resume CountedOnce
SessionUsage mutant-no-dedupe CountedOnce
SessionUsage mutant-count-replaced TotalsMatch
SessionUsage mutant-totals-apart TotalsMatch
SessionUsage mutant-keep-first NewestEvidence
SessionUsage mutant-totals-keep-first TotalsMatch
SessionUsage mutant-forget-count NewestEvidence
VERDICTS
