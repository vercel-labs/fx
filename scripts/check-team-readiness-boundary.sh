#!/usr/bin/env bash
# fx's team readiness module in src/core/team_readiness decides what fx knows
# about each Vercel team of an fx login, which row the team list offers, and
# what a pick does. It never acts: its callers carry out its answers. Code
# outside imports only the front door, team_readiness.zig. The module imports
# only the standard library and its own files, and its production code,
# everything above each file's first test, performs no I/O, reads no clock,
# starts no thread, allocates nothing, and keeps no mutable global state.


set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/team_readiness"

zig_imports --untracked -- src ":(exclude)$folder" > "$zig_imports_dir/outside"
reaching_in=""
while read_import; do
  if [[ "$import_target" =~ team_readiness/[^/]+\.zig$ && ! "$import_target" =~ team_readiness/team_readiness\.zig$ ]]; then
    reaching_in+="$import_shown"$'\n'
  fi
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/team_readiness.zig may be imported from outside the team readiness module:\n%s' "$folder" "$reaching_in" | report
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
  printf 'The team readiness module may import only std and its own files:\n%s' "$reaching_out" | report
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
  printf 'The team readiness module decides and never acts: no I/O, clocks, threads, allocation, or mutable globals above its tests:\n%s' "$acting" | report
  exit 1
fi
