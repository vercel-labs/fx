#!/usr/bin/env bash
# Decide whether a change needs the Session compatibility check
# (.github/workflows/session-compat.yml).
#
# Usage: detect-session-compat-need.sh <base-revision> <head-revision>
#
# The check runs for a change to the code that writes and reads sessions
# (src/core/session/, src/core/session_manager/, src/core/compactor/), to the
# corpus or the helpers it loads, to the build files, or to the check itself,
# with the scripts its detect job runs.
# Set SESSION_COMPAT_REQUESTED to a reason, such as a push to main, to run it
# for any change.
#
# Writes needed=true|false to $GITHUB_OUTPUT and the reasons to
# $GITHUB_STEP_SUMMARY when those files are set. Exits non-zero when it cannot
# read the change, so the check fails instead of passing without looking.
set -euo pipefail

# git runs on the checked repository alone, whatever the shell set
# (clean-git.sh, beside this script).
clean_git_script="${BASH_SOURCE[0]}"
[[ "$clean_git_script" == /* ]] || clean_git_script="$PWD/$clean_git_script"
# shellcheck source=scripts/clean-git.sh
source "${clean_git_script%/*}/clean-git.sh"

if [ "$#" -ne 2 ]; then
  printf 'usage: %s <base-revision> <head-revision>\n' "$0" >&2
  exit 2
fi

needed=false
reasons=()

if [ -n "${SESSION_COMPAT_REQUESTED:-}" ]; then
  needed=true
  reasons+=("requested: $SESSION_COMPAT_REQUESTED")
else
  if ! changed="$(clean_git . diff --name-only "$1" "$2")"; then
    printf 'error: cannot read the change from %s to %s\n' "$1" "$2" >&2
    exit 1
  fi
  while IFS= read -r path; do
    case "$path" in
      src/core/session/* | src/core/session_manager/* | src/core/compactor/* | \
        tests/e2e/session-compat/* | tests/e2e/saved-sessions.ts | tests/e2e/tmux-helpers.ts | \
        tests/e2e/fixtures/held-replies.ts | tests/e2e/fx-spawn.ts | tests/evals/eval-helpers.ts | \
        build.zig | build.zig.zon | .github/workflows/session-compat.yml | scripts/detect-session-compat-need.sh | \
        scripts/clean-git.sh | scripts/ci-diff-base.sh)
        needed=true
        reasons+=("$path")
        ;;
    esac
  done <<<"$changed"
fi

printf 'needed=%s\n' "$needed"
# Each need adds its reason, so the list is empty only when nothing is
# needed; bash 3.2, the macOS /bin/bash, refuses an empty "${reasons[@]}"
# under set -u.
if [ "$needed" = true ]; then
  printf '  %s\n' "${reasons[@]}"
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf 'needed=%s\n' "$needed" >>"$GITHUB_OUTPUT"
fi
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    if [ "$needed" = true ]; then
      printf 'Session compatibility runs for:\n\n'
      for reason in "${reasons[@]}"; do printf -- '- %s\n' "$reason"; done
    else
      printf 'No change to session code; the Session compatibility check has nothing to run.\n'
    fi
  } >>"$GITHUB_STEP_SUMMARY"
fi
