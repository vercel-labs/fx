#!/usr/bin/env bash
# fx's hooks engine in src/hooks matches user hooks to events, runs them
# through the host it is given, and merges their answers. Code outside
# imports only the front door, hooks.zig. The engine imports only the
# standard library and its own files, and its production code, everything
# above each file's first test, does no I/O of its own: it opens no files,
# starts no processes or threads, reads no clock, draws no random numbers,
# prints nothing, and keeps no mutable global state. The host it is given,
# src/hooks/host.zig, does all of that for it.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/hooks"

# Resolves "." and ".." parts of a path without touching the disk.
normalize() {
  local path="$1"
  local -a parts=()
  local -a kept=()
  local count=0
  local part
  # Read to the end, past any line break in a name. read fails at the end
  # of its input, which has no NUL to stop at.
  IFS='/' read -r -d '' -a parts < <(printf '%s' "$path") || true
  for part in "${parts[@]}"; do
    case "$part" in
      '' | '.') ;;
      '..')
        if ((count > 0)); then
          count=$((count - 1))
        fi
        ;;
      *)
        kept[count]="$part"
        count=$((count + 1))
        ;;
    esac
  done
  local joined=""
  local index=0
  while ((index < count)); do
    if [[ -z "$joined" ]]; then
      joined="${kept[$index]}"
    else
      joined="$joined/${kept[$index]}"
    fi
    index=$((index + 1))
  done
  printf '%s\n' "$joined"
}

# Imports are relative to the importing file, and src/core/hooks also has
# files named like this engine's, so resolve each path before comparing.
# Only a path that names "hooks" can resolve inside the folder, so the rest
# skip it without running a command.
# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
reaching_in=""
zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig" > "$zig_imports_dir/outside"
while read_import; do
  [[ "$import_target" == *.zig ]] || continue
  case "${import_file%/*}/$import_target" in
    *hooks*) ;;
    *) continue ;;
  esac
  resolved="$(normalize "${import_file%/*}/$import_target")"
  case "$resolved" in
    "$folder/hooks.zig") ;;
    "$folder"/*) reaching_in+="$import_shown"$'\n' ;;
  esac
done < "$zig_imports_dir/outside"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/hooks.zig may be imported from outside the hooks engine:\n%s' "$folder" "$reaching_in" | report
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
  printf 'The hooks engine may import only std and its own files:\n%s' "$reaching_out" | report
  exit 1
fi

acting=""
while IFS= read -r -d '' file; do
  found="$(awk '
    /^test "/ { exit }
    /^[[:space:]]*\/\// { next }
    {
      bad = ($0 ~ /^(pub )?var /)
      rest = $0
      while (!bad && (pos = index(rest, "std.Io")) > 0) {
        rest = substr(rest, pos + 6)
        if (substr(rest, 1, 7) != ".Writer") bad = 1
      }
      if (!bad && $0 ~ /std\.(fs|posix|os|process|Thread|time|net)([^A-Za-z0-9_]|$)/) bad = 1
      if (!bad && $0 ~ /std\.crypto\.random([^A-Za-z0-9_]|$)/) bad = 1
      if (!bad && $0 ~ /std\.debug\.print/) bad = 1
      if (!bad && $0 ~ /std\.heap\.(page_allocator|c_allocator|raw_c_allocator|smp_allocator|wasm_allocator|DebugAllocator|GeneralPurposeAllocator)([^A-Za-z0-9_]|$)/) bad = 1
      if (bad) print FNR ": " $0
    }
  ' "$file")"
  if [[ -n "$found" ]]; then
    acting+="$(printf '%s' "$found" | show_found "$file")"$'\n'
  fi
done < <(git ls-files -z --cached --others --exclude-standard -- "$folder/*.zig")
if [[ -n "$acting" ]]; then
  printf 'The hooks engine does no I/O of its own: no files, processes, threads, clocks, random numbers, printing, or mutable globals above its tests:\n%s' "$acting" | report
  exit 1
fi
