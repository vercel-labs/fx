#!/bin/sh
# Model-check the ACP models with TLC and require each config's expected
# verdict.
#
# AcpPermissionModes: the ACP permission-mode contract, which matches the CLI's
# /permissions. AcpSpeed: the per-session Standard, Fast, and Ultrafast speed
# contract. Both configs must pass.
#
# AcpStopReasons: ACP v1 stop reasons for fx acp, fx's own names for libfx, and
# a stop reason that agrees with what the next prompt holds, for every cause: a
# failed turn that fx keeps in its history ends with end_turn, one it leaves out
# ends with refusal, and a step-limit stop ends with max_turn_requests and keeps
# its turn.
# AcpConfigCategories: only the model option has config category `model`.
# AcpCommandOutput: command progress text stays valid UTF-8 when a chunk ends
# inside a character. Their fixed configs must pass. The configs with fx's
# behavior before the fix (Unmapped, StepLimitRefused, KeptRefused, Shared, Raw)
# and the planted bugs (LibfxMapped, StepLimitDropped, DroppedEnded, SharedTail,
# NoFlush) must each violate the named invariant.
#
# The planted bugs and the runs of the real `fx acp` binary are in
# ../drivers/acp/:
#   bun ../drivers/acp/permission_modes/check-spec.ts
#   bun ../drivers/acp/permission_modes/driver.ts
#   bun ../drivers/acp/speed/check-spec.ts
#   bun ../drivers/acp/speed/driver.ts
#   bun ../drivers/acp/conformance/driver.ts
#
# With --ci it also runs every ../drivers/acp/*/driver.ts against
# zig-out/bin/fx, as CI does; the planted bugs stay local, since they measure
# the checks, not the code. Name configs to check only those.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes, and Bun and a
# built fx for --ci.
set -eu

ci=false
if [ "${1:-}" = "--ci" ]; then
    ci=true
    shift
fi

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

status=0
tlc_verdicts "$@" <<'EOF' || status=1
MCAcpPermissionModes MCAcpPermissionModes -
MCAcpSpeed MCAcpSpeed -
AcpStopReasons MCAcpStopReasons -
AcpStopReasons MCAcpStopReasonsUnmapped AcpStopReasonValid
AcpStopReasons MCAcpStopReasonsLibfxMapped LibfxKeepsNames
AcpStopReasons MCAcpStopReasonsStepLimitRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsStepLimitDropped TurnLimitKeepsTurn
AcpStopReasons MCAcpStopReasonsKeptRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsDroppedEnded DroppedTurnRefuses
AcpConfigCategories MCAcpConfigCategories -
AcpConfigCategories MCAcpConfigCategoriesShared ModelPickerFirst
AcpCommandOutput MCAcpCommandOutput -
AcpCommandOutput MCAcpCommandOutputRaw ProgressValidUtf8
AcpCommandOutput MCAcpCommandOutputSharedTail NothingLost
AcpCommandOutput MCAcpCommandOutputNoFlush NothingLost
EOF

if [ "$ci" = true ]; then
    for driver in ../drivers/acp/*/driver.ts; do
        echo "driver ${driver#../drivers/acp/}"
        if ! bun "$driver"; then
            echo "FAIL  ${driver#../drivers/acp/}"
            status=1
        fi
    done
fi
exit "$status"
