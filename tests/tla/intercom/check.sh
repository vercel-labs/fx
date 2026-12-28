#!/bin/sh
# Model-check IntercomDiscovery.tla and IntercomSpool.tla.
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

rc=0
tlc_verdicts "$@" <<EOF || rc=$?
IntercomDiscovery discovery-design-b -
IntercomDiscovery discovery-design-b-faults-foreign -
IntercomDiscovery discovery-mutant-aba-unlink NoLiveUnlink
IntercomDiscovery discovery-mutant-rewrite-gap OpenRecordStays
IntercomSpool spool-design -
IntercomSpool spool-mutant-unlink-before-sync NoLostAfterAck
IntercomSpool spool-mutant-lost-doorbell-no-fallback PollFallbackArmed
IntercomSpool spool-mutant-recv-after-scan NoLostDoorbellOnScan
IntercomSpool spool-mutant-restart-hold-bypass HoldNotBypassed
IntercomSpool spool-mutant-ctrl-g-dup-wake NoDupWakeWhilePaused
EOF
if [ "$rc" -ne 0 ]; then
    for f in "${tlc_work:-/nonexistent}"/*.log; do
        [ -f "$f" ] || continue
        if ! grep -q -E "No error has been found|is violated|Temporal properties were violated" "$f"; then
            echo "=== $f ===" >&2
            sed -n '1,80p' "$f" >&2
        fi
    done
    exit "$rc"
fi
