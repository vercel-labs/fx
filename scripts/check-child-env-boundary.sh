#!/usr/bin/env bash
# src/core/child_env owns the variables fx gives a program that its agent
# starts: every name and the value each program gets. Code outside imports only
# the front door, child_env.zig, and the module imports only the standard
# library and its own files, so each place that starts such a program takes the
# same list. scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries child-env
