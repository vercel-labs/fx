#!/usr/bin/env bash
# The control-file guard keeps the one list of the person's control files and
# every rule about them in src/core/control_files, behind one front door,
# control_files.zig. Code outside imports only that file, and the guard
# imports only fx's shared basics; the owners of the files hand their writers
# in through its API. scripts/check_boundaries.py holds the rule and runs the
# check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries control-files
