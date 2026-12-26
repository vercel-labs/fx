#!/bin/sh
# Model-check simultaneous multi-login route resolution and side-call pinning
# (RouteResolution.tla, src/core/routing/routing.zig) and require each config's
# expected verdict.
#
#   RouteResolution                              design                  -
#   RouteResolution-mutant-silent-paid-fallback  skips direct sub        NoSilentPaidFallback
#   RouteResolution-mutant-sidecall-crosses-login uses default_login     SideCallMatchesChatLogin
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh RouteResolution
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOF'
RouteResolution RouteResolution -
RouteResolution RouteResolution-mutant-silent-paid-fallback NoSilentPaidFallback
RouteResolution RouteResolution-mutant-sidecall-crosses-login SideCallMatchesChatLogin
EOF
