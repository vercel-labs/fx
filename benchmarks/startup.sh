#!/usr/bin/env bash
#
# Startup latency benchmarks for fx.
#
# Measures wall-clock time for common CLI commands using hyperfine.
# Results are written to benchmarks/results/ in JSON format for CI consumption.
#
# Usage:
#   ./benchmarks/startup.sh              # run all benchmarks
#   ./benchmarks/startup.sh --quick      # fewer iterations (20 runs)
#   ./benchmarks/startup.sh --ci         # CI settings (100 runs, skip build)
#
# Requires: hyperfine (https://github.com/sharkdp/hyperfine)

set -euo pipefail

REPO_ROOT="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
FX_BIN="${REPO_ROOT}/zig-out/bin/fx"
RESULTS_DIR="${REPO_ROOT}/benchmarks/results"
SESSION_FIXTURE_ROOT="${TMPDIR:-/tmp}/fx-session-list-benchmark-$$"
SESSION_FIXTURE_HOME="${SESSION_FIXTURE_ROOT}/home"
SESSION_FIXTURE_WORKSPACE="${SESSION_FIXTURE_ROOT}/workspace"
GENERAL_FIXTURE_HOME="${SESSION_FIXTURE_ROOT}/general-home"

cleanup() {
  rm -rf "$SESSION_FIXTURE_ROOT"
}
trap cleanup EXIT

if ! command -v hyperfine &>/dev/null; then
  echo "error: hyperfine is not installed"
  echo "       brew install hyperfine  (macOS)"
  echo "       apt install hyperfine   (Debian/Ubuntu)"
  echo "       cargo install hyperfine (Rust/Cargo)"
  exit 1
fi

RUNS=100
WARMUP=10
SKIP_BUILD=false
SHELL_OPTS=(-N)
case "${1:-}" in
  --quick)  RUNS=20;  WARMUP=3 ;;
  --ci)     RUNS=100; WARMUP=10; SKIP_BUILD=true ;;
esac

if [ "$SKIP_BUILD" = false ]; then
  echo "Building fx (ReleaseSafe)..."
  (CDPATH='' cd -- "$REPO_ROOT" && zig build -Doptimize=ReleaseSafe)
fi

if [ ! -x "$FX_BIN" ]; then
  echo "error: fx binary not found at $FX_BIN"
  exit 1
fi

mkdir -p "$RESULTS_DIR"
rm -f "${RESULTS_DIR}/tasks.json"
mkdir -p "$SESSION_FIXTURE_HOME" "$SESSION_FIXTURE_WORKSPACE" "$GENERAL_FIXTURE_HOME"
mkdir -p "$GENERAL_FIXTURE_HOME/.fx"
chmod 700 "$GENERAL_FIXTURE_HOME/.fx"
printf '%s\n' \
  '{"model":"openai/gpt-5.4","effort":"high","fast_mode":false,"prompt_history":{"enabled":true},"statusLine":{"sandbox":true,"context":true},"permission":{"bash":{"git status *":"allow"}}}' \
  > "$GENERAL_FIXTURE_HOME/.fx/settings.json"
chmod 600 "$GENERAL_FIXTURE_HOME/.fx/settings.json"
python3 "${REPO_ROOT}/benchmarks/session_list_fixture.py" \
  --home "$SESSION_FIXTURE_HOME" \
  --workspace "$SESSION_FIXTURE_WORKSPACE"

if [ -x /usr/bin/true ]; then
  TRUE_BIN=/usr/bin/true
elif [ -x /bin/true ]; then
  TRUE_BIN=/bin/true
else
  TRUE_BIN=true
fi

echo "=== fx startup benchmarks ==="
echo "binary: $FX_BIN"
echo "runs:   $RUNS (warmup: $WARMUP)"
echo ""

# Baseline: process launch floor on this host. This is reported for context;
# the budget checker still enforces each fx command's raw wall-clock mean.
echo "--- process baseline ---"
HOME="$GENERAL_FIXTURE_HOME" hyperfine \
  "${SHELL_OPTS[@]}" \
  --runs "$RUNS" \
  --warmup "$WARMUP" \
  --export-json "${RESULTS_DIR}/baseline.json" \
  --command-name "process baseline" \
  "$TRUE_BIN"

echo ""

# Benchmark 0: fx startup (CLI dispatch, no TTY needed)
echo "--- fx (startup) ---"
HOME="$GENERAL_FIXTURE_HOME" FX_BENCH=1 hyperfine \
  "${SHELL_OPTS[@]}" \
  --runs "$RUNS" \
  --warmup "$WARMUP" \
  --export-json "${RESULTS_DIR}/startup.json" \
  --command-name "fx (startup)" \
  "$FX_BIN"

echo ""

# Benchmark 1: fx help (minimal startup path)
echo "--- fx help ---"
HOME="$GENERAL_FIXTURE_HOME" hyperfine \
  "${SHELL_OPTS[@]}" \
  --runs "$RUNS" \
  --warmup "$WARMUP" \
  --export-json "${RESULTS_DIR}/help.json" \
  --command-name "fx help" \
  "$FX_BIN help"

echo ""

# Benchmark 2: fx status --json (config load + JSON serialize)
echo "--- fx status --json ---"
HOME="$GENERAL_FIXTURE_HOME" hyperfine \
  "${SHELL_OPTS[@]}" \
  --runs "$RUNS" \
  --warmup "$WARMUP" \
  --export-json "${RESULTS_DIR}/status.json" \
  --command-name "fx status --json" \
  "$FX_BIN status --json"

echo ""

# Benchmark 3: fx sessions --json (file I/O path)
echo "--- fx sessions --json ---"
HOME="$SESSION_FIXTURE_HOME" hyperfine \
  "${SHELL_OPTS[@]}" \
  --runs "$RUNS" \
  --warmup "$WARMUP" \
  --export-json "${RESULTS_DIR}/sessions.json" \
  --command-name "fx sessions --json" \
  "$FX_BIN sessions --json"

echo ""

# Write the re-measurement manifest while fixture homes still exist, so
# check_budgets.py can re-measure any over-budget command once with the exact
# same runs, warmup, and environment.
REMEASURE_MANIFEST="${SESSION_FIXTURE_ROOT}/remeasure.json"
python3 - "$REMEASURE_MANIFEST" "$RUNS" "$WARMUP" "$FX_BIN" "$GENERAL_FIXTURE_HOME" "$SESSION_FIXTURE_HOME" <<'PYEOF'
import json
import sys

out_path, runs, warmup, fx_bin, general_home, session_home = sys.argv[1:7]
manifest = {
    "runs": int(runs),
    "warmup": int(warmup),
    "commands": {
        "fx (startup)": {"cmd": fx_bin, "env": {"HOME": general_home, "FX_BENCH": "1"}},
        "fx help": {"cmd": f"{fx_bin} help", "env": {"HOME": general_home}},
        "fx status --json": {"cmd": f"{fx_bin} status --json", "env": {"HOME": general_home}},
        "fx sessions --json": {"cmd": f"{fx_bin} sessions --json", "env": {"HOME": session_home}},
    },
}
with open(out_path, "w", encoding="utf-8") as file:
    json.dump(manifest, file)
PYEOF

# Enforce budgets (re-measuring any over-budget command once) and write summary.
echo "--- summary ---"
if python3 "${REPO_ROOT}/benchmarks/check_budgets.py" --remeasure-manifest "$REMEASURE_MANIFEST"; then
  python3 "${REPO_ROOT}/benchmarks/summarize.py"
else
  status=$?
  python3 "${REPO_ROOT}/benchmarks/summarize.py" || true
  exit "$status"
fi
