#!/usr/bin/env bash
# fx's workspace trust module in src/core/workspace_trust decides whether the
# TUI asks to trust the folder fx starts in, and which saved record covers it.
# Code outside imports only its front door, workspace_trust.zig. Inside the
# folder, the module imports only the standard library, its own files, and five
# files from outside it: repo_root.zig, io.zig, profile_paths.zig, debug_trace.zig,
# and config_runtime.zig.
#
# The imports come from scripts/zig_imports.py, which reads them as the import
# graph reader does: also a call over several lines or with escapes in its
# path, and never one in a comment.

set -euo pipefail

script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(git rev-parse --show-toplevel)"
cd "$repo_root"

folder="src/core/workspace_trust"
# Read whole before any pattern, so a failed read stops the check.
imports="$(python3 "$script_dir/zig_imports.py" src)"
folder_imports="$(grep "^$folder/" <<<"$imports" || true)"

reaching_in="$(grep -v "^$folder/" <<<"$imports" | grep -E '@import\("[^"]*workspace_trust/[a-z_]+\.zig"\)' | grep -v 'workspace_trust/workspace_trust\.zig")' || true)"
if [[ -n "$reaching_in" ]]; then
  printf 'Only %s/workspace_trust.zig may be imported from outside the workspace trust module:\n%s\n' "$folder" "$reaching_in" >&2
  exit 1
fi

allowed='^(std|[a-z_]+\.zig|\.\./workspace/repo_root\.zig|\.\./shared/(io|profile_paths|debug_trace)\.zig|\.\./config/config_runtime\.zig)$'
reaching_out=""
while IFS= read -r line; do
  [[ -z "$line" ]] && continue
  target="${line#*@import(\"}"
  target="${target%\")}"
  if [[ ! "$target" =~ $allowed ]]; then
    reaching_out+="$line"$'\n'
  fi
done <<<"$folder_imports"
if [[ -n "$reaching_out" ]]; then
  printf 'The workspace trust module may import only std, its own files, repo_root.zig, io.zig, profile_paths.zig, debug_trace.zig and config_runtime.zig:\n%s' "$reaching_out" >&2
  exit 1
fi
