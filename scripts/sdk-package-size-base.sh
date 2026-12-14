#!/usr/bin/env bash
# Find the libfx package sizes measured on the base of a pull request or a
# merge queue commit, for sdk/tests/test-package-size.mjs --base.
#
# Usage: sdk-package-size-base.sh <out-file>
#
# Each push to main uploads its sizes as the artifact
# sdk-package-sizes-<commit>. This names the base with scripts/ci-diff-base.sh,
# walks the base's first-parent history, at most 30 commits, and writes the
# sizes of the first commit that has them to <out-file> as
# {"commit": ..., "exact": ..., "sizes": ...}. exact is true when that commit
# is the base itself. When no commit in the walk has sizes, for example when
# the base's run is still going or the artifacts expired, it writes nothing,
# says so, and exits 0; the size check then warns. It fails when git or the
# GitHub API fails.
#
# Needs GITHUB_REPOSITORY, and GH_TOKEN with actions: read.
set -euo pipefail

# git runs on the checked repository alone, whatever the shell set
# (clean-git.sh, beside this script).
clean_git_script="${BASH_SOURCE[0]}"
[[ "$clean_git_script" == /* ]] || clean_git_script="$PWD/$clean_git_script"
# shellcheck source=scripts/clean-git.sh
source "${clean_git_script%/*}/clean-git.sh"

readonly max_commits=30
out="${1:?usage: sdk-package-size-base.sh <out-file>}"
repo="${GITHUB_REPOSITORY:?GITHUB_REPOSITORY is not set}"

base="$("$(dirname -- "$0")/ci-diff-base.sh")"
# The checkout holds only a commit or two; fetch the history the walk reads.
fetch_git . fetch --quiet --no-tags --depth="$max_commits" origin "$base"
commits="$(clean_git . log --first-parent --max-count="$max_commits" --format=%H "$base")"

for commit in $commits; do
  name="sdk-package-sizes-$commit"
  # Only this repository's own runs on main give a base: the repository is
  # public, and a fork's pull request runs its own ci.yml, so its run could
  # upload an artifact with this name and any sizes.
  mine="select((.expired | not) and .workflow_run.head_branch == \"main\" and .workflow_run.head_sha == \"$commit\" and .workflow_run.head_repository_id == .workflow_run.repository_id)"
  id="$(gh api "repos/$repo/actions/artifacts?name=$name&per_page=100" --jq "[.artifacts[] | $mine][0].id // empty")"
  if [ -z "$id" ]; then
    continue
  fi
  dir="$(mktemp -d)"
  gh api "repos/$repo/actions/artifacts/$id/zip" > "$dir/artifact.zip"
  unzip -q "$dir/artifact.zip" -d "$dir"
  exact=false
  if [ "$commit" = "$base" ]; then
    exact=true
  fi
  jq -n --arg commit "$commit" --argjson exact "$exact" --slurpfile sizes "$dir/package-sizes.json" \
    '{commit: $commit, exact: $exact, sizes: $sizes[0]}' > "$out"
  rm -rf "$dir"
  if [ "$exact" = true ]; then
    echo "Base package sizes: $name, the base itself"
  else
    echo "Base package sizes: $name, an older commit than the base $base"
  fi
  exit 0
done

echo "No sdk-package-sizes artifact for the base $base or the first-parent commits before it, $max_commits in all"
