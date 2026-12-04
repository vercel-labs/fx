#!/usr/bin/env bash
# fx's recovery module in src/core/recovery decides what to do about one model
# request and never acts: fx reports events to step() and carries out the
# plan it returns. Code outside imports only the front door, recovery.zig. The
# module imports only the standard library and its own files, and its
# production code, everything above each file's first test, performs no I/O,
# reads no clock, starts no thread, allocates nothing, and keeps no mutable
# global state.
# scripts/check_boundaries.py holds the rule and runs the check.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

exec python3 -B -m scripts.check_boundaries recovery
