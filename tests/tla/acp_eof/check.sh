#!/bin/sh
# Model-check AcpEof: stdin EOF vs outbound requests (permission, host tool,
# journal flush) in src/acp/server.zig and src/acp/prompt.zig.
#
# design-a and design-b must pass. current shows today's unbounded wait after
# EOF; mutant-* plant single defects that their named invariants must catch.
# simulate-ideal and simulate-nonideal run random simulation walks.
#
# CatalogWait: a request on the reader's thread waits for the model catalog's
# load while the client sends lines, a cancel, or EOF (src/acp/input_watch.zig).
# catalog-wait-design must pass; catalog-wait-current is fx before the watch,
# where EOF and the cancel wait for the load; each catalog-wait-mutant-* must
# fail its named check.
set -eu

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
AcpEof current NoWaitAfterEof
AcpEof design-a -
AcpEof design-b -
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
EOF
