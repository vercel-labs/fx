#!/usr/bin/env bash

set -euo pipefail

# Bytes, not characters: in a UTF-8 locale the greps skip or split a line
# with a byte that is not valid UTF-8, so a binary file could hide a match.
export LC_ALL=C

# report prints a finding to stderr with its control bytes and the bytes that
# are not UTF-8 written as \xNN, and the characters that change the layout
# around them, such as a bidi override, as \uNNNN, by the rule of display in
# zig_imports.py,
# which sits next to this script, so a path or a line from the repository
# cannot drive the terminal. The script keeps its own path whole before it
# changes folder, a relative one read from the folder it started in, and
# Python finds that folder, so no command substitution drops a line break at
# the end of a name.
script_path="${BASH_SOURCE[0]}"
[[ "$script_path" == /* ]] || script_path="$PWD/$script_path"
report() {
  python3 -B -c '
import os
import sys
sys.path.insert(0, os.path.dirname(sys.argv[1]))
from zig_imports import display
text = sys.stdin.buffer.read().decode("utf-8", "surrogateescape")
sys.stderr.buffer.write("\n".join(display(line) for line in text.split("\n")).encode("utf-8"))
' "$script_path"
}

# git runs on this repository alone, whatever the shell set (clean-git.sh,
# beside this script).
# shellcheck source=scripts/clean-git.sh
source "${script_path%/*}/clean-git.sh"
repo_root="$(clean_git . rev-parse --show-toplevel)"
CDPATH='' cd -- "$repo_root"

# -a reads binary files, such as saved fuzz inputs, as text, so the
# allowed paths in them are filtered like any other line. -o prints each
# match on a line of its own, after its file and line number, so an allowed
# path cannot hide a personal one on the same line. The leading / is
# optional because the match before takes it: in /Users/example/Users/alice/
# the second path is matched as Users/alice/, which no allowed path is.
personal_paths="$({
  clean_git . grep -a -n -o -E '/?Users/[^/[:space:]]+/' -- . ':(exclude)scripts/check-public-surface.sh' || true
} | grep -a -Ev ':/Users/(example|tester|private|me|<you>)/$' || true)"
if [[ -n "$personal_paths" ]]; then
  printf 'Tracked personal paths found:\n%s\n' "$personal_paths" | report
  exit 1
fi

real_team_ids="$({
  clean_git . grep -a -n -o -E 'team_[A-Za-z0-9]{24}' -- . ':(exclude)scripts/check-public-surface.sh' || true
} | grep -a -Ev ':team_0{24}$' || true)"
if [[ -n "$real_team_ids" ]]; then
  printf 'Tracked real-looking team identifiers found:\n%s\n' "$real_team_ids" | report
  exit 1
fi

internal_slugs="$(clean_git . grep -n -E 'vercel-internal-[a-z0-9-]+' -- . ':(exclude)scripts/check-public-surface.sh' || true)"
if [[ -n "$internal_slugs" ]]; then
  printf 'Tracked internal team slugs found:\n%s\n' "$internal_slugs" | report
  exit 1
fi

personal_project_slugs="$(clean_git . grep -n -E '[a-z]+-[0-9]+s-projects' -- . ':(exclude)scripts/check-public-surface.sh' || true)"
if [[ -n "$personal_project_slugs" ]]; then
  printf 'Tracked personal project slugs found:\n%s\n' "$personal_project_slugs" | report
  exit 1
fi

# Which ticket, pull request, or review led to a line is history: it goes in
# the commit and the pull request, not in code, a comment, or a test name
# (RULES W9). The patterns, in any case: a ticket ID with or without its
# dash; a review stage; a pull request named as the source of a line; a
# security finding ID; a #number in a comment, which reads as a pull request,
# so a comment writes "the 100th event", not "event #100"; and a #number in
# markdown prose. Only the code folders are scanned, because ci/arch-v2/ names
# its check files by ticket, and binary files are skipped, since they hold no
# comments. Each slow pattern sits behind a cheap one with --and, which is
# checked first, and letter classes stand in for the slower -i. A scan exits 1
# when nothing matches; any other failure stops the check, so a broken scan
# never passes.
code_paths=(src tests scripts benchmarks sdk build.zig build_test_env.zig build_cold_blobs.zig build_std_tls.zig
  ':(exclude)scripts/check-public-surface.sh' ':(exclude)sdk/AGENTS.md')
history_status=0
history_notes="$(clean_git . grep -n -I -E \
  \( -e '[Ff][Xx][Cc]' --and -e '(^|[^A-Za-z0-9])[Ff][Xx][Cc][-_]?[0-9]+' \) --or \
  \( -e '[Rr][Ee][Vv][Ii][Ee][Ww]|[Gg][Aa][Tt][Ee]' --and \
    \( -e '(^|[^A-Za-z])[Dd][Ee][Ee][Pp][ -][Rr][Ee][Vv][Ii][Ee][Ww]([^A-Za-z]|$)' \
    -e '(^|[^A-Za-z])[Ss][Hh][Ii][Pp] [Gg][Aa][Tt][Ee]([^A-Za-z]|$)' \
    -e '([Gg][Aa][Tt][Ee]|[Rr][Ee][Vv][Ii][Ee][Ww]) [Oo][Ff] #[0-9]+' \) \) --or \
  \( -e '#[0-9]' --and \
    \( -e "#[0-9]{3,}'s" -e '(^|[^A-Za-z0-9])[Ff][Xx]#[0-9]+' \
    -e '((^|[^:])//|(^|[[:space:]])(#[[:space:]]|\\\*|\(\*|%%|/\*|\*[[:space:]]|<!--)).*[^A-Za-z0-9_/]#[0-9]{3,5}([^0-9A-Za-z]|$)' \) \) --or \
  -e 'vercel-labs/fx/[0-9]+' \
  -- "${code_paths[@]}")" || history_status=$?
markdown_status=0
markdown_notes="$(clean_git . grep -n -I -E -e '(^|[[:space:](])#[0-9]{3,5}([^0-9A-Za-z]|$)' \
  -- ':(glob)src/**/*.md' ':(glob)tests/**/*.md' ':(glob)scripts/**/*.md' ':(glob)benchmarks/**/*.md' \
  ':(glob)sdk/**/*.md' ':(exclude)sdk/AGENTS.md')" || markdown_status=$?
if ((history_status > 1 || markdown_status > 1)); then
  printf 'The scan for ticket IDs and review notes failed (scan exit %s and %s)\n' "$history_status" "$markdown_status" | report
  exit 2
fi
history_notes="$history_notes${history_notes:+${markdown_notes:+$'\n'}}$markdown_notes"
if [[ -n "$history_notes" ]]; then
  printf 'Tracked ticket IDs or review notes found; keep that history in the commit and the pull request:\n%s\n' "$history_notes" | report
  exit 1
fi

capture='tests/e2e/fixtures/fx-render-bug-20260510-075848.tar.gz'
archive_listing="$(tar -tzvf "$capture")"
unexpected_owners="$(grep -Ev '[[:space:]]root([/]|[[:space:]]+)root[[:space:]]' <<<"$archive_listing" || true)"
if [[ -n "$unexpected_owners" ]]; then
  printf 'Render fixture archive metadata contains a non-root owner:\n%s\n' "$unexpected_owners" | report
  exit 1
fi
if grep -Eq '/\._' <<<"$archive_listing"; then
  printf 'Render fixture contains macOS AppleDouble metadata\n' >&2
  exit 1
fi

extract_dir="$(mktemp -d)"
trap 'rm -rf "$extract_dir"' EXIT
tar -xzf "$capture" -C "$extract_dir"

# As above, one match per line. The filter needs -a too: without it, GNU grep
# drops a line it reads as binary and only warns about it on stderr, so a
# match from a binary file in the archive would pass. Each match is named by
# its path inside the archive.
archive_matches="$({
  grep -R -a -n -o -E '/?Users/[^/[:space:]]+/|team_[A-Za-z0-9]{24}' "$extract_dir" || true
} | grep -a -Ev ':(/Users/(guest|example|tester|private|me)/|team_0{24})$' || true)"
# The prefix has its own variable: Bash 3.2, which macOS ships as /bin/bash,
# ends the pattern at a "/" even inside quotes in ${var//"$dir/"/}.
extract_prefix="$extract_dir/"
archive_matches="${archive_matches//"$extract_prefix"/}"
if [[ -n "$archive_matches" ]]; then
  printf 'Render fixture contains personal or internal data:\n%s\n' "$archive_matches" | report
  exit 1
fi

if ! grep -R -a -q 'sanitized-v1' "$extract_dir"; then
  printf 'Render fixture is missing its sanitized branch marker\n' >&2
  exit 1
fi
