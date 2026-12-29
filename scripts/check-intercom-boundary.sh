#!/bin/sh
# fx's intercom module in src/core/intercom owns discovery, spool storage, and
# doorbell wakeup. Code outside imports only the front door, intercom.zig. The
# module imports only std, builtin, its own files, and the shared fuzz helpers,
# and never references std.c directly. Its pure state and decision file
# core.zig performs no I/O, reads no clock, starts no thread, allocates
# nothing, and keeps no mutable global state outside its tests.
# scripts/check_boundaries.py holds the rule and runs the check.

set -eu

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it. It is POSIX sh, so `sh` runs it too.
case "$0" in
  */*) scripts_dir="${0%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries intercom
