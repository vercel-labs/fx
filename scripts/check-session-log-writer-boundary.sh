#!/usr/bin/env bash
# Only Session.writeHeld appends to a session's log, each batch of a write that
# Session.admit let through. Once a close reached the session, admit refuses
# every end of a turn that did not complete, so the turn
# stays open for the next launch (tests/tla/recovery/HeadlessClose.tla
# CloseResumes). Production code, everything outside each file's top-level tests,
# never appends to a session's log through its handle anywhere else; Zig's own
# parser reads the calls. scripts/check_boundaries.py holds the rule and runs
# the check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries session-log-writer
