#!/usr/bin/env bash
# Deletes main's older Actions cache entries for one Zig cache, so each job
# keeps one entry in the repository's cache quota.
#
# Usage: scripts/delete-older-caches.sh <key>
#
# <key> is the cache-key output of .github/actions/setup-zig: a prefix that
# names the runner, the Zig version, and the job, then the 64-digit hash of the
# build files. Every other entry on refs/heads/main whose key has the same
# prefix is deleted, but only once <key> itself is in the cache, so a save that
# failed never leaves the job with no entry. Needs gh with GH_TOKEN, which needs
# the actions: write permission, and GITHUB_REPOSITORY.
set -euo pipefail

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <key>" >&2
  exit 2
fi
key=$1
prefix=${key%-*}-
if ! [[ "$key" =~ ^[^-].*-[0-9a-f]{64}$ ]]; then
  echo "::error::$key does not end in a build-file hash" >&2
  exit 2
fi

# --paginate reads every page, so no older entry stays past the first 100.
entries=$(gh api --paginate "repos/$GITHUB_REPOSITORY/actions/caches?key=$prefix&ref=refs/heads/main&per_page=100" \
  --jq '.actions_caches[] | "\(.id) \(.key)"')

if ! awk -v key="$key" '$2 == key { found = 1 } END { exit !found }' <<<"$entries"; then
  echo "::warning::$key is not in the cache, so its older entries stay"
  exit 0
fi

deleted=0
while read -r id entry_key; do
  [ -n "$id" ] || continue
  # The API matches any key that starts with the prefix, such as another
  # job's whose name starts with this job's, so only a hash may follow it.
  rest=${entry_key#"$prefix"}
  if [ "$entry_key" = "$key" ] || [ "$rest" = "$entry_key" ] || ! [[ "$rest" =~ ^[0-9a-f]{64}$ ]]; then
    continue
  fi
  gh api -X DELETE "repos/$GITHUB_REPOSITORY/actions/caches/$id" >/dev/null
  echo "deleted $entry_key"
  deleted=$((deleted + 1))
done <<<"$entries"
echo "$key: kept, $deleted older entries deleted"
