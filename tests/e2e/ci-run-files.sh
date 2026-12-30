#!/usr/bin/env bash
# Run E2E files one at a time, each in its own Bun process with its own tmux
# server, so terminal fixtures and process state cannot leak between files.
# When a file or part fails, reset its tmux server and retry only the named
# tests that failed (up to MAX_TARGETED_RETRIES), falling back to a whole-unit
# retry on a crash, hook failure, unhandled error, partial match, or unparseable
# output. A unit that passes only on retry prints a warning so flaky tests stay
# visible.
#
# An argument <test-file>#<part>/<parts>, as tests/e2e/ci-shards.ts plans it,
# runs only that part of the file's tests (tests/e2e/e2e-part.ts), and a
# failing part retries only within that part.
#
# With FX_E2E_FAILED_UNITS set to a file path, each unit that still fails
# after its retry gets a line in that file, so a workflow can name it.
#
# With FX_E2E_NO_RETRY=1, a unit that fails is not retried: it fails, as a pass
# on retry does not prove the unit works.
set -uo pipefail

if [ "$#" -eq 0 ]; then
  printf 'usage: %s <test-file>[#<part>/<parts>]...\n' "$0" >&2
  exit 2
fi

# Every argument is checked before any file runs, so a malformed plan fails at
# once. A part is refused here exactly when tests/e2e/e2e-part.ts would refuse
# it: <part> and <parts> are at most Number.MAX_SAFE_INTEGER, and <part> is not
# past <parts>. At most 16 digits keeps the numbers far below the 64-bit limit
# of bash arithmetic.
readonly max_safe_integer=9007199254740991
split_unit='^[^#]+#([1-9][0-9]{0,15})/([1-9][0-9]{0,15})$'
for unit in "$@"; do
  [[ "$unit" == *"#"* ]] || continue
  if [[ ! "$unit" =~ $split_unit ]] ||
    ((BASH_REMATCH[1] > BASH_REMATCH[2] || BASH_REMATCH[2] > max_safe_integer)); then
    printf '%s: each argument must be <test-file> or <test-file>#<part>/<parts>, such as 1/2: %s\n' "$0" "$unit" >&2
    exit 2
  fi
done

CDPATH='' cd -- "$(dirname -- "$0")/." || exit 1

# Every tmux call here and in the tests reaches only this script's own server
# under TMUX_TMPDIR. With TMUX set, as in a developer's tmux pane, tmux finds
# that server instead, and the kill-server below would stop it.
unset TMUX TMUX_PANE

# The tests never see the list's path or the retry choice.
failed_units_file="${FX_E2E_FAILED_UNITS:-}"
unset FX_E2E_FAILED_UNITS
no_retry="${FX_E2E_NO_RETRY:-}"
unset FX_E2E_NO_RETRY

readonly MAX_TARGETED_RETRIES=20
readonly RETRY_HELPER="./ci-retry-filter.ts"

# FX_E2E_PART is set only for a part, so a whole file's environment has
# nothing more than it had before parts existed.
run_unit() {
  if [ -n "$part" ]; then
    FX_E2E_PART="$part" TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  else
    env -u FX_E2E_PART TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  fi
}

# Stops every tmux server of the unit: each test process runs its own
# (tests/e2e/tmux-helpers.ts TEST_TMUX_SERVER), and all of them keep their
# sockets under the unit's TMUX_TMPDIR. -S names each socket, so no other
# server is reached.
reset_tmux() {
  local folder socket
  for folder in "$tmux_dir"/tmux-*; do
    # A real folder and a real socket only: a link at either level could
    # lead to a server outside the unit.
    if [ ! -d "$folder" ] || [ -L "$folder" ]; then
      continue
    fi
    for socket in "$folder"/*; do
      if [ -S "$socket" ] && [ ! -L "$socket" ]; then
        tmux -S "$socket" kill-server 2>/dev/null || true
      fi
    done
  done
}

fail_unit() {
  status=1
  if [ -n "$failed_units_file" ]; then
    printf '%s\n' "$unit" >> "$failed_units_file"
  fi
}

warn_retry() {
  printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
}

retry_whole_unit() {
  reset_tmux
  if run_unit; then
    warn_retry
  else
    fail_unit
  fi
}

if [ -n "${RUNNER_TEMP:-}" ]; then
  tmux_root="${RUNNER_TEMP}/fx-e2e-tmux"
else
  tmux_base="${TMPDIR:-/tmp}"
  if ! tmux_real="$(CDPATH='' cd -P -- "$tmux_base" 2>/dev/null && pwd -P)"; then
    tmux_real="$tmux_base"
  fi
  # macOS sun_path is 103 bytes and tmux resolves /var and /tmp via /private;
  # a long TMPDIR (such as /var/folders/.../T) overflows once
  # /fx-e2e-tmux-<n>/tmux-<uid>/<socket> (up to 64 bytes) is appended.
  if [ "${#tmux_real}" -gt 35 ]; then
    tmux_temp_dir="$(mktemp -d /tmp/fx-e2e-XXXXXX)" || exit 1
    trap 'rm -rf -- "$tmux_temp_dir" 2>/dev/null || true' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
    tmux_root="$tmux_temp_dir/fx-e2e-tmux"
  else
    tmux_root="${tmux_base%/}/fx-e2e-tmux"
  fi
fi
status=0
index=0

for unit in "$@"; do
  test_file="${unit%%#*}"
  part=""
  if [ "$test_file" != "$unit" ]; then
    part="${unit#*#}"
  fi
  tmux_dir="$tmux_root-$index"
  log_file="$tmux_dir/attempt1.log"
  retry_log="$tmux_dir/retry.log"
  mkdir -p "$tmux_dir"
  rm -f "$log_file" "$retry_log"

  run_unit 2>&1 | tee "$log_file"
  run_status=$?

  if [ "$run_status" -ne 0 ] && [ "$no_retry" = 1 ]; then
    printf 'E2E unit failed, and FX_E2E_NO_RETRY=1 allows no retry: %s\n' "$unit"
    fail_unit
  elif [ "$run_status" -ne 0 ]; then
    retry_spec=$(bun "$RETRY_HELPER" filter "$log_file" "$MAX_TARGETED_RETRIES" 2>/dev/null || true)
    failed_count=""
    retry_filter=""
    if [ -n "$retry_spec" ]; then
      failed_count="${retry_spec%%$'\n'*}"
      retry_filter="${retry_spec#*$'\n'}"
    fi

    reset_tmux

    if [ -n "$retry_filter" ] && [ "$retry_filter" != "$retry_spec" ]; then
      printf 'Retrying %s failed E2E test(s) after resetting tmux: %s\n' "$failed_count" "$unit"
      run_unit -t "$retry_filter" 2>&1 | tee "$retry_log"
      retry_status=$?
      if [ "$retry_status" -eq 0 ]; then
        if bun "$RETRY_HELPER" matched-all "$log_file" "$retry_log"; then
          warn_retry
        else
          printf 'Targeted E2E retry did not run all %s failed test(s); falling back to whole-file retry: %s\n' "$failed_count" "$unit"
          retry_whole_unit
        fi
      elif bun "$RETRY_HELPER" matched-zero "$retry_log"; then
        printf 'Targeted E2E retry matched 0 tests; falling back to whole-file retry: %s\n' "$unit"
        retry_whole_unit
      else
        fail_unit
      fi
    else
      printf 'Retrying failed E2E file after resetting tmux: %s\n' "$unit"
      retry_whole_unit
    fi
  fi

  rm -f "$log_file" "$retry_log"
  reset_tmux
  index=$((index + 1))
done

exit "$status"
