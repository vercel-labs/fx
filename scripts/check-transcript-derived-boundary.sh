#!/usr/bin/env bash
# The transcript's derived state in src/ui/transcript/derived keeps the
# tool-group projection a notebook's preparations built and the first entry
# a write changed since. Code outside imports only its front door,
# derived.zig, and the module imports only the standard library, the
# transcript entries, and the tool-group projection.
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

exec python3 -B -m scripts.check_boundaries transcript-derived
