#!/usr/bin/env bash
# The model catalog's state belongs to CapabilityResolver in
# src/core/gateway/gateway_provider.zig. Every check that depends on the
# catalog asks it the one rule, answered(), or reads catalogEntries(), so no
# check reads an idle, failed, or given-up catalog in its own way.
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

exec python3 -B -m scripts.check_boundaries capability-resolver
