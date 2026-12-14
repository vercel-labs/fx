#!/usr/bin/env bash
# Print the commit that CI's change detectors diff HEAD against.
#
# Usage: ci-diff-base.sh
#
# A pull request's merge commit has the base branch as its first parent, so
# for a pull request this prints HEAD^1. A merge queue commit can sit on the
# pull requests queued before it, or on the other commits of a rebased pull
# request, so HEAD^1 can miss most of the change. For a merge_group event this
# reads the queue's base commit from the event, fetches it, and prints it.
#
# It fails, and prints nothing, when it cannot name the base, so the check
# that calls it fails instead of passing on a partial diff.
set -euo pipefail

# git runs on the checked repository alone, whatever the shell set
# (clean-git.sh, beside this script).
clean_git_script="${BASH_SOURCE[0]}"
[[ "$clean_git_script" == /* ]] || clean_git_script="$PWD/$clean_git_script"
# shellcheck source=scripts/clean-git.sh
source "${clean_git_script%/*}/clean-git.sh"

if [ "${GITHUB_EVENT_NAME:-}" != merge_group ]; then
  if ! clean_git . rev-parse --verify --quiet "HEAD^1^{commit}"; then
    echo "error: HEAD has no first parent; fetch at least 2 commits" >&2
    exit 1
  fi
  exit 0
fi

# jq checks the raw value: the shell drops a trailing newline from its output.
if ! base="$(jq -er '.merge_group.base_sha | strings | select(test("\\A[0-9a-f]{40}\\z"))' "${GITHUB_EVENT_PATH:?GITHUB_EVENT_PATH is not set}")"; then
  echo "error: the merge_group event has no base_sha" >&2
  exit 1
fi
fetch_git . fetch --quiet --no-tags --depth=1 origin "$base" >&2
if ! clean_git . rev-parse --verify --quiet "$base^{commit}"; then
  echo "error: cannot read the merge queue base $base" >&2
  exit 1
fi
