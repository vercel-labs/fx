#!/usr/bin/env bash
# Agents keep one conversation's own state in src/core/agents behind one front
# door, agents.zig. Code outside imports only that file. An agent holds no
# screen or terminal state, so the folder never imports src/ui, the terminal
# runtime, or main.zig: the app that shows an agent owns those.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/agents"

# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
outside_imports="$(zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig")"
reaching_in="$({
  saved_imports "$outside_imports" | grep -E '@import\("([^"]*/)?agents/[a-z_]+\.zig"\)' || true
} | grep -v 'agents/agents\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/agents.zig may be imported from outside the agents folder:\n%s\n' "$folder" "$reaching_in" | report
  exit 1
fi

inside_imports="$(zig_imports --untracked -- "$folder")"
screen_imports="$(saved_imports "$inside_imports" | grep -E '@import\("([^"]*/)?(ui|terminal)/[^"]*"\)|@import\("([^"]*/)?main\.zig"\)' || true)"
if [[ -n "$screen_imports" ]]; then
  printf 'An agent holds no screen or terminal state, so %s may not import src/ui, the terminal runtime, or main.zig:\n%s\n' "$folder" "$screen_imports" | report
  exit 1
fi

# One step out: a file the folder imports may not import src/ui or main.zig
# itself, so the folder never holds a type through an app runtime that owns
# the screen. Each import line is path:line:@import("target"). A path may
# hold a colon, and a target never holds a quote (the reader escapes it), so
# the path is what comes before the line's last :line:@import(" and the
# target what comes after it.
sources=()
targets=()
while IFS= read -r match; do
  [[ -z "$match" ]] && continue
  source_file="${match%:[0-9]*:@import(\"*}"
  relative="${match##*@import(\"}"
  relative="${relative%%\")*}"
  [[ "$relative" == *.zig ]] || continue
  target_dir="$(cd "$(dirname "$source_file")/$(dirname "$relative")" 2>/dev/null && pwd -P)" || continue
  target="$target_dir/$(basename "$relative")"
  [[ -f "$target" ]] || continue
  case "$target" in "$repo_root/$folder/"*) continue ;; esac
  sources+=("$source_file")
  targets+=("$target")
done < <(saved_imports "$inside_imports" | grep -E '@import\("[^"]+\.zig"\)$')
one_step=""
if ((${#targets[@]} > 0)); then
  # Every file the folder imports, read in one run of the reader.
  unique=()
  while IFS= read -r -d '' target; do
    unique+=("$target")
  done < <(printf '%s\0' "${targets[@]}" | sort -zu)
  target_imports="$(zig_imports_in "${unique[@]}")"
  reaching="$(saved_imports "$target_imports" | grep -E '@import\("([^"]*/)?ui/[^"]*"\)|@import\("([^"]*/)?main\.zig"\)' || true)"
  for index in "${!targets[@]}"; do
    target="${targets[$index]}"
    while IFS= read -r line; do
      [[ -n "$line" && "${line%:[0-9]*:@import(\"*}" == "$target" ]] || continue
      one_step+="${sources[$index]} imports ${target#"$repo_root"/}, which imports src/ui or main.zig"$'\n'
      break
    done <<< "$reaching"
  done
fi
if [[ -n "$one_step" ]]; then
  printf 'An agent reaches no screen through the files it imports:\n%s' "$one_step" | report
  exit 1
fi
