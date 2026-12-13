#!/usr/bin/env bash
# Every thread fx starts has one owner that stops it and waits for it
# (RULES.md R3.9): new background work runs as a std.Io task, io.concurrent
# or std.Io.Group, that its owner awaits or cancels. Production code, every
# line outside a file's top-level tests, never calls std.Thread.spawn or a
# handle's .detach(), but in the functions the rule lists, whose starts
# predate this check and which FXC-3245 moves to owned tasks.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries thread-start
