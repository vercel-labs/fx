#!/usr/bin/env bash
# Every child fx starts goes through the process door,
# src/core/shared/process_group.zig: from a close's save no child starts, and
# a close stops every child the door lists, by the stop each was listed with
# (tests/tla/recovery/HeadlessClose.tla CloseStop, NoStepAfterClose).
# Production code outside the door, everything outside each file's top-level
# tests, never spawns, runs, execs, or forks a process itself; the few
# exceptions are named with their reasons in the rule.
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

exec python3 -B -m scripts.check_boundaries process-door
