#!/bin/sh
# fx's live steering module in src/core/live_steering decides what fx does
# with each message a person sends while the main agent works, and never acts:
# each host reports events to State.step and carries out the effects it
# returns. Code outside imports only the front door, live_steering.zig, and
# State.step is its only public operation: no other public function, no
# re-export, and no public method on a type in a private file. The module
# imports only the standard library and its own files, and its production
# code, everything outside each file's top-level tests, performs no I/O,
# reads no clock, starts no thread, allocates nothing, and keeps no mutable
# global state.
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

exec python3 -B -m scripts.check_boundaries live-steering
