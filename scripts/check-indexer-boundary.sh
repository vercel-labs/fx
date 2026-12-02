#!/usr/bin/env bash
# fx-indexer keeps native workspace discovery in src/core/indexer behind one
# front door, indexer.zig. Code outside imports only that file. The indexer
# imports only the standard library, its own files, and fx's shared io.zig and
# debug_trace.zig, and it never starts a process: it reads repository metadata
# as data, so a repository's configuration can never make it run a program.
# @-completion and the glob and grep tools list files only through it, so
# their production code, everything above each file's first test, never
# starts a process either.

set -euo pipefail

repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"
# shellcheck source=scripts/zig-imports.sh
source scripts/zig-imports.sh

folder="src/core/indexer"

# src/unit_test_files.zig imports every file with tests for the unit test
# shards; it is a generated, test-only list, not a dependency.
outside_imports="$(zig_imports --untracked -- src ":(exclude)$folder" ":(exclude)src/unit_test_files.zig")"
reaching_in="$({
  saved_imports "$outside_imports" | grep -E '@import\("[^"]*indexer/[a-z_]+\.zig"\)' || true
} | grep -v 'indexer/indexer\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/indexer.zig may be imported from outside the indexer:\n%s\n' "$folder" "$reaching_in" | report
  exit 1
fi

allowed='^(std|builtin|[a-z_]+\.zig|\.\./shared/(io|debug_trace)\.zig)$'
reaching_out=""
inside_imports="$(zig_imports --untracked -- "$folder")"
while IFS= read -r line; do
  target="${line#*@import(\"}"
  target="${target%\")}"
  if [[ ! "$target" =~ $allowed ]]; then
    reaching_out+="$line"$'\n'
  fi
done < <(saved_imports "$inside_imports")
if [[ -n "$reaching_out" ]]; then
  printf 'The indexer may import only std, its own files, io.zig and debug_trace.zig:\n%s' "$reaching_out" | report
  exit 1
fi

spawning="$(git grep --untracked -n -E 'std\.process|posix_spawn|execv[pe]*\(|fork\(|popen\(' -- "$folder" || true)"
if [[ -n "$spawning" ]]; then
  printf 'The indexer must never start a process:\n%s\n' "$spawning" | report
  exit 1
fi

listing_features=(
  src/core/workspace/file_index.zig
  src/core/workspace/tool_files.zig
  src/core/workspace/grep_search.zig
  src/tools/filesystem/glob_files.zig
  src/tools/filesystem/grep_files.zig
)
feature_spawning=""
for file in "${listing_features[@]}"; do
  found="$(LC_ALL=C awk '/^test "/ { exit } /std\.process\.(run|spawn|Child)|safe_git/ { print FILENAME ":" FNR ": " $0 }' "$file")"
  if [[ -n "$found" ]]; then
    feature_spawning+="$found"$'\n'
  fi
done
if [[ -n "$feature_spawning" ]]; then
  printf '@-completion, glob_files and grep_files must list files through the indexer and never start a process:\n%s' "$feature_spawning" | report
  exit 1
fi
