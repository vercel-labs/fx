#!/usr/bin/env bash
# fx's hooks engine in src/hooks matches user hooks to events, runs them
# through the host it is given, and merges their answers. Code outside
# imports only the front door, hooks.zig. The engine imports only the
# standard library and its own files, and its production code, everything
# above each file's first test, does no I/O of its own: it opens no files,
# starts no processes or threads, reads no clock, draws no random numbers,
# prints nothing, and keeps no mutable global state. The host it is given,
# src/hooks/host.zig, does all of that for it.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

exec python3 -B -m scripts.check_boundaries hooks
