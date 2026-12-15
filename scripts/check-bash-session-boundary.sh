#!/usr/bin/env bash
# fx's bash session module in src/core/bash_session keeps one agent's saved bash
# state. Code outside imports only its front door, bash_session.zig. The module
# imports only the standard library and its own files.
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

exec python3 -B -m scripts.check_boundaries bash-session
