#!/bin/sh
# Model-check IntercomDiscovery.tla (discovery v2 non-atomic protocol).
# CI does not run this check.
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<EOF
IntercomDiscovery discovery-design-b -
IntercomDiscovery discovery-design-b-faults-foreign -
IntercomDiscovery discovery-mutant-aba-unlink NoLiveUnlink
IntercomDiscovery discovery-mutant-rewrite-gap OpenRecordStays
EOF
