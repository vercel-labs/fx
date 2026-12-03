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

cd "$(dirname "$0")" || exit 1

readonly MAX_TARGETED_RETRIES=20

# Read a failed Bun test log and emit two lines:
#   line 1: failed test count
#   line 2: anchored regex matching only those exact tests for `bun test -t`
# Emit nothing when the run should fall back to a whole-file retry.
build_retry_filter() {
  local log_file="$1"
  local parser
  IFS= read -r -d '' parser <<'EOF' || true
    const fs = require("node:fs");
    const maxRetries = Number(process.argv[2]);
    const text = fs.readFileSync(process.argv[1], "utf8");
    const ansi = /\x1b\[[0-9;]*[A-Za-z]/g;
    const failLine = /^(?:\(fail\)|✗) (.+?)(?: \[\d+(?:\.\d+)?(?:ns|us|µs|ms|s)\])?$/;
    const recapHeaderLine = /^(\d+)\s+tests?\s+failed:$/;
    const ranLine = /^Ran\s+\d+\s+tests?\s+across\s+1\s+file\./;
    const failSummaryLine = /^\s*(\d+)\s+fail$/;
    const errorSummaryLine = /^\s*([1-9]\d*)\s+errors?$/;

    const names = [];
    let recapNames = [];
    let recapExpected = null;
    let inRecap = false;
    let sawRanSummary = false;
    let sawErrorSummary = false;
    let summaryFailCount = null;

    for (const raw of text.split(/\r?\n/)) {
      const line = raw.replace(ansi, "");
      const trimmed = line.trim();
      if (inRecap) {
        if (trimmed === "") {
          inRecap = false;
          continue;
        }
        const rfm = line.match(failLine);
        if (rfm) {
          recapNames.push(rfm[1]);
          continue;
        }
        if (/^\s+\^ /.test(line)) {
          continue;
        }
        inRecap = false;
        recapExpected = null;
      }
      const rh = trimmed.match(recapHeaderLine);
      if (rh) {
        recapExpected = Number(rh[1]);
        recapNames = [];
        inRecap = true;
        continue;
      }
      const fm = line.match(failLine);
      if (fm) {
        names.push(fm[1]);
        continue;
      }
      if (ranLine.test(trimmed)) {
        sawRanSummary = true;
        continue;
      }
      const sm = line.match(failSummaryLine);
      if (sm) {
        summaryFailCount = Number(sm[1]);
        continue;
      }
      if (errorSummaryLine.test(line)) {
        sawErrorSummary = true;
      }
    }

    if (
      !sawRanSummary ||
      sawErrorSummary ||
      summaryFailCount === null ||
      names.length === 0 ||
      names.length > maxRetries ||
      names.length !== summaryFailCount ||
      (recapExpected !== null &&
        (recapNames.length !== recapExpected ||
          recapNames.length !== names.length))
    ) {
      process.exit(0);
    }

    for (const name of names) {
      if (name === "(unnamed)" || name.endsWith(" > (unnamed)")) {
        process.exit(0);
      }
    }

    const escapeSegment = (seg) =>
      seg.replace(/[\\^$.*+?()[\]{}|]/g, (ch) => "\\" + ch);
    const unique = [...new Set(names)];
    // Bun prints nested describes with " > " in (fail) lines, while `-t`
    // matches describe prefixes joined by a single space. Allowing either
    // preserves literal " > " inside a test or describe name as well.
    const alts = unique.map((name) =>
      name.split(" > ").map(escapeSegment).join("(?: > | )"),
    );
    process.stdout.write(names.length + "\n^(?:" + alts.join("|") + ")$\n");
EOF
  bun -e "$parser" "$log_file" "$MAX_TARGETED_RETRIES"
}

# Confirm a passing targeted retry actually ran and passed every failed test
# name from attempt 1 (and not just the same total count via a colliding name),
# so a partial regex match can never produce a false green.
targeted_retry_matched_all() {
  local attempt_log="$1"
  local retry_log="$2"
  local checker
  IFS= read -r -d '' checker <<'EOF' || true
    const fs = require("node:fs");
    const attemptText = fs.readFileSync(process.argv[1], "utf8");
    const retryText = fs.readFileSync(process.argv[2], "utf8");
    const ansi = /\x1b\[[0-9;]*[A-Za-z]/g;
    const failLine = /^(?:\(fail\)|✗) (.+?)(?: \[\d+(?:\.\d+)?(?:ns|us|µs|ms|s)\])?$/;
    const passLine = /^(?:\(pass\)|✓) (.+?)(?: \[\d+(?:\.\d+)?(?:ns|us|µs|ms|s)\])?$/;
    const recapHeaderLine = /^(\d+)\s+tests?\s+failed:$/;
    const passSummaryLine = /^\s*(\d+)\s+pass$/;
    const failSummaryLine = /^\s*(\d+)\s+fail$/;
    const errorSummaryLine = /^\s*([1-9]\d*)\s+errors?$/;
    const ranLine = /^Ran\s+(\d+)\s+tests?\s+across\s+1\s+file\./;

    const needed = new Map();
    const attemptPassed = new Map();
    let inRecap = false;
    for (const raw of attemptText.split(/\r?\n/)) {
      const line = raw.replace(ansi, "");
      const trimmed = line.trim();
      if (inRecap) {
        if (trimmed === "") {
          inRecap = false;
          continue;
        }
        if (failLine.test(line) || /^\s+\^ /.test(line)) {
          continue;
        }
        inRecap = false;
      }
      if (recapHeaderLine.test(trimmed)) {
        inRecap = true;
        continue;
      }
      const fm = line.match(failLine);
      if (fm) {
        needed.set(fm[1], (needed.get(fm[1]) || 0) + 1);
        continue;
      }
      const apm = line.match(passLine);
      if (apm) {
        attemptPassed.set(apm[1], (attemptPassed.get(apm[1]) || 0) + 1);
      }
    }

    const passed = new Map();
    let passedLineCount = 0;
    let passCount = null;
    let failCount = null;
    let ranCount = null;
    let sawErrorSummary = false;

    for (const raw of retryText.split(/\r?\n/)) {
      const line = raw.replace(ansi, "");
      const plm = line.match(passLine);
      if (plm) {
        passedLineCount += 1;
        passed.set(plm[1], (passed.get(plm[1]) || 0) + 1);
        continue;
      }
      const pm = line.match(passSummaryLine);
      if (pm) {
        passCount = Number(pm[1]);
        continue;
      }
      const fm = line.match(failSummaryLine);
      if (fm) {
        failCount = Number(fm[1]);
        continue;
      }
      if (errorSummaryLine.test(line)) {
        sawErrorSummary = true;
        continue;
      }
      const rm = line.trim().match(ranLine);
      if (rm) {
        ranCount = Number(rm[1]);
      }
    }

    let ok =
      needed.size > 0 &&
      !sawErrorSummary &&
      failCount === 0 &&
      passCount !== null &&
      ranCount !== null &&
      passCount === ranCount &&
      passedLineCount === passCount;

    if (ok) {
      for (const [name, count] of needed) {
        const required = count + (attemptPassed.get(name) || 0);
        if ((passed.get(name) || 0) < required) {
          ok = false;
          break;
        }
      }
    }
    process.exit(ok ? 0 : 1);
EOF
  bun -e "$checker" "$attempt_log" "$retry_log"
}

# Detect when `bun test -t` exited non-zero because the filter matched 0 tests
# (no tests ran or failed), so we can fall back to a whole-file retry.
targeted_retry_matched_zero() {
  local retry_log="$1"
  local checker
  IFS= read -r -d '' checker <<'EOF' || true
    const fs = require("node:fs");
    const text = fs.readFileSync(process.argv[1], "utf8");
    const ansi = /\x1b\[[0-9;]*[A-Za-z]/g;
    let sawZeroMatch = false;
    let sawFailSummary = false;
    for (const raw of text.split(/\r?\n/)) {
      const line = raw.replace(ansi, "");
      if (/error:\s+regex\s+".*"\s+matched\s+0\s+tests\./.test(line)) {
        sawZeroMatch = true;
      }
      if (/^\s*\d+\s+fail$/.test(line)) {
        sawFailSummary = true;
      }
    }
    process.exit(sawZeroMatch && !sawFailSummary ? 0 : 1);
EOF
  bun -e "$checker" "$retry_log"
}

# FX_E2E_PART is set only for a part, so a whole file's environment has
# nothing more than it had before parts existed.
run_unit() {
  if [ -n "$part" ]; then
    FX_E2E_PART="$part" TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  else
    env -u FX_E2E_PART TMUX_TMPDIR="$tmux_dir" bun test --max-concurrency 1 "$@" "./$test_file"
  fi
}

tmux_root="${RUNNER_TEMP:-${TMPDIR:-/tmp}}/fx-e2e-tmux"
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

  if [ "$run_status" -ne 0 ]; then
    retry_spec=$(build_retry_filter "$log_file" 2>/dev/null || true)
    failed_count=""
    retry_filter=""
    if [ -n "$retry_spec" ]; then
      failed_count="${retry_spec%%$'\n'*}"
      retry_filter="${retry_spec#*$'\n'}"
    fi

    TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true

    if [ -n "$retry_filter" ] && [ "$retry_filter" != "$retry_spec" ]; then
      printf 'Retrying %s failed E2E test(s) after resetting tmux: %s\n' "$failed_count" "$unit"
      run_unit -t "$retry_filter" 2>&1 | tee "$retry_log"
      retry_status=$?
      if [ "$retry_status" -eq 0 ]; then
        if targeted_retry_matched_all "$log_file" "$retry_log"; then
          printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
        else
          printf 'Targeted E2E retry did not run all %s failed test(s); falling back to whole-file retry: %s\n' "$failed_count" "$unit"
          TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
          if run_unit; then
            printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
          else
            status=1
          fi
        fi
      elif targeted_retry_matched_zero "$retry_log"; then
        printf 'Targeted E2E retry matched 0 tests; falling back to whole-file retry: %s\n' "$unit"
        TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
        if run_unit; then
          printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
        else
          status=1
        fi
      else
        status=1
      fi
    else
      printf 'Retrying failed E2E file after resetting tmux: %s\n' "$unit"
      if run_unit; then
        printf '::warning title=E2E passed only on retry::%s failed and then passed on retry. Investigate it as a possible race.\n' "$unit"
      else
        status=1
      fi
    fi
  fi

  rm -f "$log_file" "$retry_log"
  TMUX_TMPDIR="$tmux_dir" tmux kill-server 2>/dev/null || true
  index=$((index + 1))
done

exit "$status"
