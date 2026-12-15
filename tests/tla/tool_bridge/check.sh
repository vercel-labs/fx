#!/bin/sh
# Model-check two specs of this folder with TLC and require each config's
# expected verdict: the sweep of stale fx mcp call socket folders
# (SocketSweep.tla), and how a bash program's file change reaches fx
# (ToolEdit.tla), the design model for `fx tool edit` and `fx tool write`.
#
# SocketSweep: socket-sweep.cfg and socket-sweep-three.cfg are the design and
# must pass. socket-sweep-witness.cfg must fail NeverSwept, which shows a
# killed fx's folder does get removed. Each socket-sweep-mutation-*.cfg plants
# one defect, and the rule it names must catch it:
#
#   no-socket-check  a live file with a free lock is taken as stale    NoLiveFolderRemoved
#   lock-ignored     a held lock does not stop the removal             NoLiveFolderRemoved
#   follow-foreign   another user's folder, or a link, is swept        ForeignUntouched
#   open-blocks      the open of a FIFO live file waits forever        NeverStuck
#   follow-live      a live file that is a link is followed            HostileUntouched
#
# ToolEdit: design-bridge and design-diff must pass. current-raw shows that
# today a program's own edits are invisible. bridge-raw and the diff-* configs
# show each design's limit. current-late-prompt shows the MCP bridge today: a
# queued request can open a prompt after its program is gone. no-answer-teardown
# shows that teardown waits for that answer. Each mutant-* config plants a bug
# that its property must catch. The simulate-* configs run random behaviors;
# SIM_RUNS sets how many (default 20000). The witness-* configs show that an
# edit is applied, prompted, and refused as stale. The Bun driver in
# tests/tla/drivers/tool_bridge/ runs the real path along ToolEdit after TLC;
# FX_TLA_TOOL_BRIDGE_TLC_ONLY=1 skips it.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh socket-sweep socket-sweep-mutation-no-socket-check
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOT
SocketSweep socket-sweep -
SocketSweep socket-sweep-three -
SocketSweep socket-sweep-witness NeverSwept
SocketSweep socket-sweep-mutation-no-socket-check NoLiveFolderRemoved
SocketSweep socket-sweep-mutation-lock-ignored NoLiveFolderRemoved
SocketSweep socket-sweep-mutation-follow-foreign ForeignUntouched
SocketSweep socket-sweep-mutation-open-blocks NeverStuck
SocketSweep socket-sweep-mutation-follow-live HostileUntouched
ToolEdit design-bridge -
ToolEdit design-diff -
ToolEdit current-raw RawEditsVisible
ToolEdit bridge-raw RawEditsVisible
ToolEdit diff-nonideal HonestReport
ToolEdit diff-review ExactReview
ToolEdit current-late-prompt NoAskAfterGone
ToolEdit no-answer-teardown temporal
ToolEdit mutant-no-recheck NoStaleApply
ToolEdit mutant-no-withdraw temporal
ToolEdit mutant-apply-after-gone NoApplyAfterGone
ToolEdit mutant-skip-review ExactReview
ToolEdit mutant-double-publish ShownOnce
ToolEdit witness-applied NeverApplied
ToolEdit witness-prompted NeverPrompted
ToolEdit witness-stale NeverStale
ToolEdit simulate-ideal simulate $sim
ToolEdit simulate-nonideal simulate $sim
EOT

# The driver walks the design-bridge state graph on the real harness, checks
# recorded code traces with TraceToolEdit.tla, and catches each planted bug in
# mutations.json. FX_TLA_TOOL_BRIDGE_QUICK=1 runs the quick settings.
if [ "${FX_TLA_TOOL_BRIDGE_TLC_ONLY:-0}" != "1" ]; then
    bun ../drivers/tool_bridge/verify.ts
fi
