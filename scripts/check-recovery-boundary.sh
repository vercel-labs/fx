#!/usr/bin/env bash
# fx's recovery module in src/core/recovery decides what to do about one model
# request and never acts: fx reports events to step() and carries out the
# plan it returns. Code outside imports only the front door, recovery.zig. The
# module imports only the standard library and its own files, and its
# production code, everything above each file's first test, performs no I/O,
# reads no clock, starts no thread, allocates nothing, and keeps no mutable
# global state.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/recovery"

# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ recovery/[^/]+\.zig$ && ! "$import_target" =~ recovery/recovery\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/recovery.zig may be imported from outside the recovery module:\n%s' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^(std|[^/]+\.zig)$'
reaching_out=""
zig_imports --untracked -- "$folder" > "$zig_imports_dir/inside"
while read_import; do
  if [[ ! "$import_target" =~ $allowed ]]; then
    reaching_out+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/inside"
if [[ -n "$reaching_out" ]]; then
  printf 'The recovery module may import only std and its own files:\n%s' "$reaching_out" | report
  exit 1
fi

acting=""
while IFS= read -r -d '' file; do
  found="$(awk '
    /^test "/ { exit }
    /^[[:space:]]*\/\// { next }
    /std\.(Io|fs|posix|os|process|Thread|time|heap|crypto\.random)([^A-Za-z_]|$)|std\.debug\.print|Allocator|^(pub )?var / {
      print FNR ": " $0
    }
  ' "$file")"
  if [[ -n "$found" ]]; then
    acting+="$(printf '%s' "$found" | show_found "$file")"$'\n'
  fi
done < <(git ls-files -z --cached --others --exclude-standard -- "$folder/*.zig")
if [[ -n "$acting" ]]; then
  printf 'The recovery module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:\n%s' "$acting" | report
  exit 1
fi
