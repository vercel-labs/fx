#!/usr/bin/env bash
# fx's task snapshot module in src/core/task_snapshot keeps the facts the
# Fast Talker reads about the running task, and only keeps them, so a report
# never waits. Code outside imports only the front door, task_snapshot.zig.
# The module imports only the standard library and its own files, and its
# production code, everything outside each file's top-level tests, performs
# no I/O, reads no clock, starts no thread, allocates nothing, and keeps no
# mutable global state.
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

exec python3 -B -m scripts.check_boundaries task-snapshot
