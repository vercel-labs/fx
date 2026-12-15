#!/usr/bin/env bash
# fx-indexer keeps native workspace discovery in src/core/indexer behind one
# front door, indexer.zig. Code outside imports only that file. The indexer
# imports only the standard library, its own files, and fx's shared io.zig and
# debug_trace.zig, and it never starts a process: it reads repository metadata
# as data, so a repository's configuration can never make it run a program.
# @-completion and the glob and grep tools list files only through it, so
# their production code, everything outside each file's top-level tests, never
# starts a process either.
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

exec python3 -B -m scripts.check_boundaries indexer
