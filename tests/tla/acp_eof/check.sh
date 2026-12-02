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
set -eu

cd "$(dirname "$0")"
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
EOF
