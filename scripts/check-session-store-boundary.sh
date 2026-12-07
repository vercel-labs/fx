#!/usr/bin/env bash
# src/acp reaches a session's store only through its sink,
# src/core/session/session_sink.zig. The sink's journal and snapshot store
# cases are opaque handles that only the sink opens, so the build refuses
# every reach into them; this checks that no file in src/acp imports the
# libfx journal, the snapshot store, or session_persistence.zig, whose
# JsHostSessionStore also reaches the snapshot store, and that no code there
# switches over the sink, takes its session log with @field, or declares a
# host import (extern "fx", @extern), which would reach a store with no
# import at all.
# So no code in src/acp holds a store, and every fact a session keeps names
# its barrier once (RULES.md R6.6). Zig's own parser reads the imports and
# which text is code; scripts/check_boundaries.py holds the rule and runs the
# check.

set -euo pipefail

# The repository root is the folder above this script's, found from the
# script's own path with no command substitution, so a line break at the
# end of a folder's name stays in it.
case "${BASH_SOURCE[0]}" in
  */*) scripts_dir="${BASH_SOURCE[0]%/*}" ;;
  *) scripts_dir=. ;;
esac
CDPATH='' cd -- "$scripts_dir/.."

exec python3 -B -m scripts.check_boundaries session-store
