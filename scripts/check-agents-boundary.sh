#!/usr/bin/env bash
# Agents keep one conversation's own state in src/core/agents behind one front
# door, agents.zig. Code outside imports only that file. An agent holds no
# screen or terminal state, so the folder never imports src/ui, the terminal
# runtime, or main.zig: the app that shows an agent owns those.
#
# The imports come from scripts/zig_imports.py, which reads them as the import
# graph reader does: also a call over several lines or with escapes in its
# path, and never one in a comment.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

folder="src/core/agents"
# Read whole before any pattern, so a failed read stops the check.
imports="$(python3 "$script_dir/zig_imports.py" src)"
folder_imports="$(grep "^$folder/" <<<"$imports" || true)"

reaching_in="$(grep -v "^$folder/" <<<"$imports" | grep -E '@import\("([^"]*/)?agents/[a-z_]+\.zig"\)' | grep -v 'agents/agents\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/agents.zig may be imported from outside the agents folder:\n%s\n' "$folder" "$reaching_in" >&2
  exit 1
fi

screen_imports="$(grep -E '@import\("([^"]*/)?(ui|terminal)/[^"]*"\)|@import\("([^"]*/)?main\.zig"\)' <<<"$folder_imports" || true)"
if [[ -n "$screen_imports" ]]; then
  printf 'An agent holds no screen or terminal state, so %s may not import src/ui, the terminal runtime, or main.zig:\n%s\n' "$folder" "$screen_imports" >&2
  exit 1
fi

# One step out: a file the folder imports may not import src/ui or main.zig
# itself, so the folder never holds a type through an app runtime that owns
# the screen.
screen_or_main='@import\("([^"]*/)?ui/[^"]*"\)|@import\("([^"]*/)?main\.zig"\)'
# Every file under src/ is in $imports, so the lines that import src/ui or
# main.zig are found once here, not once for each file the folder imports.
screen_importers=$'\n'"$(grep -E "$screen_or_main" <<<"$imports" || true)"
one_step=""
while IFS= read -r match; do
  [[ -z "$match" ]] && continue
  source_file="${match%%:*}"
  relative="${match#*@import(\"}"
  relative="${relative%%\")*}"
  [[ "$relative" == *.zig ]] || continue
  target_dir="$(cd "$(dirname "$source_file")/$(dirname "$relative")" 2>/dev/null && pwd -P)" || continue
  target="$target_dir/$(basename "$relative")"
  [[ -f "$target" ]] || continue
  case "$target" in "$repo_root/$folder/"*) continue ;; esac
  relative_target="${target#"$repo_root"/}"
  if [[ "$relative_target" == src/* ]]; then
    [[ "$screen_importers" == *$'\n'"$relative_target:"* ]] || continue
  else
    target_imports="$(python3 "$script_dir/zig_imports.py" "$relative_target")"
    grep -q -E "$screen_or_main" <<<"$target_imports" || continue
  fi
  one_step+="${source_file} imports ${relative_target}, which imports src/ui or main.zig"$'\n'
done <<<"$folder_imports"
if [[ -n "$one_step" ]]; then
  printf 'An agent reaches no screen through the files it imports:\n%s' "$one_step" >&2
  exit 1
fi
