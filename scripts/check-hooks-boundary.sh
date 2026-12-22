#!/usr/bin/env bash
# fx's hooks engine in src/hooks matches user hooks to events, runs them
# through the host it is given, and merges their answers. Code outside
# imports only the front door, hooks.zig. The engine imports only the
# standard library, its own files, and the std-only regex front door
# (src/core/regex/regex.zig). Production code in both, everything outside each
# file's top-level tests, does no I/O of its own: it opens no files, starts no
# processes or threads, reads no clock, draws no random numbers, prints
# nothing, and keeps no mutable global state. The host it is given,
# src/hooks/host.zig, does all of that for it. fx's native host implementation
# in src/core/hooks_host/ sits behind its own front door, hooks_host.zig, and
# outside its tests must reuse shared/io.zig and shared/process_group.zig
# instead of calling wait4, createFileAbsolute, or renameAbsolute directly, or
# re-exporting test helpers.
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

exec python3 -B -m scripts.check_boundaries hooks
