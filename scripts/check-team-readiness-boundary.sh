#!/usr/bin/env bash
# fx's team readiness module in src/core/team_readiness decides what fx knows
# about each Vercel team of an fx login, which row the team list offers, and
# what a pick does. It never acts: its callers carry out its answers. Code
# outside imports only the front door, team_readiness.zig. The module imports
# only the standard library and its own files, and its production code,
# everything outside each file's top-level tests, performs no I/O, reads no clock,
# starts no thread, allocates nothing, and keeps no mutable global state.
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

exec python3 -B -m scripts.check_boundaries team-readiness
