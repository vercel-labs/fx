#!/usr/bin/env bash
# A pull request without the `architecture` label may not create the new
# folders of the fx-architect v2 work (src/host/, src/libfx/, src/frontend/,
# src/bindings/), move files into or out of them, or move a file on the move
# map, scripts/architecture_move_map.txt. scripts/check_architecture_lane.py
# checks the change and names each such file.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_architecture_lane "$@"
