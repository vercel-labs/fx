#!/usr/bin/env bash
# fx-compactor keeps all compaction logic in src/core/compactor behind one
# front door, compactor.zig. Code outside imports only that file, and the
# compactor imports only fx's shared basics; anything else it needs, such as
# the model caller and the record store, is handed in through its API.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/compactor"

# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
zig_imports -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ compactor/[^/]+\.zig$ && ! "$import_target" =~ compactor/compactor\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/compactor.zig may be imported from outside the compactor:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^\.\./(shared/(types|debug_trace|token_estimate|text_utils|io|history_range|testing_allocator|json_decode|sort_utils)|config/(model_capabilities|model_provider))\.zig$'
reaching_out=""
zig_imports -- "$folder" > "$zig_imports_dir/inside"
while read_import; do
  if [[ "$import_target" == ../* && ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$reaching_out" ]]; then
  printf 'The compactor may import only shared basics; hand anything else in through its API:\n%s' "$reaching_out" | report
  exit 1
fi
