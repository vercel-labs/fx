#!/usr/bin/env bash
# Run E2E files one at a time, each in its own Bun process with its own tmux
# server, so terminal fixtures and process state cannot leak between files.
# A failing file gets one retry after its tmux server is reset. A file that
# passes only on retry is reported as a warning so flaky files stay visible.
#
# An argument <test-file>#<part>/<parts>, as tests/e2e/ci-shards.ts plans it,
# runs only that part of the file's tests (tests/e2e/e2e-part.ts), and a
# failing part retries only that part.
set -uo pipefail

if [ "$#" -eq 0 ]; then
  printf 'usage: %s <test-file>[#<part>/<parts>]...\n' "$0" >&2
  exit 2
fi

# Every argument is checked before any file runs, so a malformed plan fails at
# once. tests/e2e/e2e-part.ts checks that the part is not past the parts.
split_unit='^[^#]+#[1-9][0-9]*/[1-9][0-9]*$'
for unit in "$@"; do
  if [[ "$unit" == *"#"* && ! "$unit" =~ $split_unit ]]; then
    printf '%s: each argument must be <test-file> or <test-file>#<part>/<parts>, such as 1/2: %s\n' "$0" "$unit" >&2
    exit 2
  fi
done

cd "$(dirname "$0")" || exit 1

tmux_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fx-e2e-tmux"
status=0
index=0

# FX_E2E_PART is set only for a part, so a whole file's environment has
# nothing more than it had before parts existed.
run_unit() {
  if [ -n "$part" ]; then
    FX_E2E_PART="$part" TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "./$test_file"
  else
    env -u FX_E2E_PART TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "./$test_file"
  fi
}

for unit in "$@"; do
  test_file="${unit%%#*}"
  part=""
  if [ "$test_file" != "$unit" ]; then
    part="${unit#*#}"
  fi
  tmux_dir="$tmux_root-$index"
  mkdir -p "$tmux_dir"
  if ! run_unit; then
    printf 'Retrying failed E2E file after resetting tmux: %s\n' "$unit"
    TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
    if run_unit; then
      printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
    else
      status=1
    fi
  fi
  TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
  index=$((index + 1))
done

exit "$status"
