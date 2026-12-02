#!/usr/bin/env bash
# fx-compactor keeps all compaction logic in src/libfx/compactor behind one
# front door, compactor.zig. Code outside imports only that file, and the
# compactor imports only fx's shared basics; anything else it needs, such as
# the model caller and the record store, is handed in through its API.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/libfx/compactor"

# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
outside_imports="$(zig_imports -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig")"
reaching_in="$({
  saved_imports "$outside_imports" | grep -E '@import\("[^"]*compactor/[a-z_]+\.zig"\)' || true
} | grep -v 'compactor/compactor\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/compactor.zig may be imported from outside the compactor:\n%s\n' "$folder" "$reaching_in" >&2
  exit 1
fi

allowed='^\.\./\.\./core/(shared/(types|debug_trace|token_estimate|text_utils|io|history_range|testing_allocator|json_decode|sort_utils)|config/(model_capabilities|model_provider))\.zig$'
reaching_out=""
inside_imports="$(zig_imports -- "$folder")"
while IFS= read -r line; do
  target="${line#*@import(\"}"
  target="${target%\")}"
  if [[ ! "$target" =~ $allowed ]]; then
    reaching_out+="$line"$'\n'
  fi
done < <(saved_imports "$inside_imports" | grep -E '@import\("\.\./[^"]+"\)$' || true)
if [[ -n "$reaching_out" ]]; then
  printf 'The compactor may import only shared basics; hand anything else in through its API:\n%s' "$reaching_out" >&2
  exit 1
fi
