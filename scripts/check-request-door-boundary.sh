#!/usr/bin/env bash
# Every request fx sends opens through net_proxy.open: each model request of
# every agent and provider, the safety reviewer's, and the requests around
# them. Once a close saved the turns, net_proxy.open holds every request until
# the closer ends fx (tests/tla/recovery/HeadlessClose.tla NoStepAfterClose).
# Production code outside the door, everything above each file's first test,
# never opens a request with std.http.Client itself.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries request-door
