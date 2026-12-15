#!/usr/bin/env bash
# fx's session usage module in src/core/session_usage keeps who billed each
# request of a session, and reads and writes it in the `set usage` value.
# Code outside imports only the front door, session_usage.zig. The module
# imports only the standard library and its own files, so
# tests/tla/drivers/session_usage/walk.ts builds it alone, and its production
# code, everything outside each file's top-level tests, performs no I/O, reads
# no clock, starts no thread, makes no heap of its own, and keeps no mutable
# global state; a caller hands in the allocator that reading and writing the
# saved record take.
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

exec python3 -B -m scripts.check_boundaries session-usage
