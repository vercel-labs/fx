#!/usr/bin/env bash
# fx's session manager in src/core/session_manager is its own build module,
# session_manager, and only src/core/session/session_adapter.zig may import
# it: the rest of fx reaches saved sessions through the adapter. The module's
# own imports are checked by the "every file under src stays inside the
# boundary" test in src/core/session_manager/api.zig.
#
# The edges come from scripts/zig_imports.py --edges, which reads each call as
# the import graph reader does: also a call over several lines or with escapes
# in its path, and never one in a comment or a string. It resolves the named
# module to its root file, and a path to the file it names.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

folder="src/core/session_manager"
adapter="src/core/session/session_adapter.zig"
# Read whole before any pattern, so a failed read stops the check.
edges="$(python3 "$script_dir/zig_imports.py" --edges src)"

# The adapter's own import shows that the list still resolves the module; with
# none, every import of it could be missing and the check would still pass.
if ! grep -qE "^$adapter:[0-9]+:[0-9]+:$folder/" <<<"$edges"; then
  printf '%s does not import the session manager in %s, so this check sees no import of it.\n' "$adapter" "$folder" >&2
  exit 2
fi

importers="$(grep -E "^[^:]+:[0-9]+:[0-9]+:$folder/" <<<"$edges" | grep -v -e "^$folder/" -e "^$adapter:" || true)"
if [[ -n "$importers" ]]; then
  printf 'Only %s may import the session manager in %s:\n%s\n' "$adapter" "$folder" "$importers" >&2
  exit 1
fi
