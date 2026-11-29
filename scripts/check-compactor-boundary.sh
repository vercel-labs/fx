#!/usr/bin/env bash
# fx-compactor keeps all compaction logic in src/core/compactor behind one
# front door, compactor.zig. Code outside imports only that file, and the
# compactor imports only fx's shared basics; anything else it needs, such as
# the model caller and the record store, is handed in through its API.
#
# The imports come from scripts/zig_imports.py, which reads them as the import
# graph reader does: also a call over several lines or with escapes in its
# path, and never one in a comment.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

folder="src/core/compactor"
# Read whole before any pattern, so a failed read stops the check.
imports="$(python3 "$script_dir/zig_imports.py" src)"
folder_imports="$(grep "^$folder/" <<<"$imports" || true)"

reaching_in="$(grep -v "^$folder/" <<<"$imports" | grep -E '@import\("[^"]*compactor/[a-z_]+\.zig"\)' | grep -v 'compactor/compactor\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/compactor.zig may be imported from outside the compactor:\n%s\n' "$folder" "$reaching_in" >&2
  exit 1
fi

allowed='^\.\./(shared/(types|debug_trace|token_estimate|text_utils|io|history_range|testing_allocator|json_decode|sort_utils)|config/(model_capabilities|model_provider))\.zig$'
reaching_out=""
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  target="${line#*@import(\"}"
  target="${target%\")}"
  if [[ ! "$target" =~ $allowed ]]; then
    reaching_out+="$line"$'\n'
  fi
done <<<"$(grep -E '@import\("\.\./[^"]+"\)' <<<"$folder_imports" || true)"
if [[ -n "$reaching_out" ]]; then
  printf 'The compactor may import only shared basics; hand anything else in through its API:\n%s' "$reaching_out" >&2
  exit 1
fi
