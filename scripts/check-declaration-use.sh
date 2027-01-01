#!/usr/bin/env bash
# No Zig declaration under src/ goes unused, and none is pub when only its own
# file uses it. scripts/check_declaration_use.py reads each file with Zig's own
# parser and names each finding with its file and line.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_declaration_use
