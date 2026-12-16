#!/usr/bin/env bash
# Only GatewayRouting in src/core/config/model_capabilities.zig decides the AI
# Gateway routing a request sends (RULES.md R1.8): GatewayRouting.on takes the
# session's routing for the request's own provider, and GatewayRouting.apply
# gives it to the request. No code, tests included, sets a request's
# provider_order or provider_strict by hand. scripts/check_boundaries.py holds
# the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries gateway-routing
