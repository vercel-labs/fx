#!/usr/bin/env bash
# Decide whether a change needs the macOS arm64 checks.
#
# Usage: detect-macos-need.sh <base-revision> <head-revision>
#
# macOS runs only when a change touches behavior that can differ on macOS: a
# change to a Zig file's macOS, BSD, or Linux code before or after the change
# (scripts/zig_platform_code.py decides, from the changed lines), build.zig or
# build.zig.zon, the macOS signing script, the native SDK addon, an E2E file
# listed in tests/e2e/macos-platform-tests.json, a shared E2E helper that reads
# the platform before or after the change, a TLA+ driver that only macOS runs (one
# that macos.yml names) or a local file it imports or a model it checks, or
# the macOS checks themselves. A Linux
# branch counts because macOS takes its other path. A Windows-only branch does
# not, because macOS and Linux share its other path. Set MACOS_REQUESTED to a
# reason to force the checks, and SDK_NATIVE_REQUESTED=true to force the native
# SDK addon check.
#
# Writes needed=true|false and sdk_native=true|false to $GITHUB_OUTPUT and the
# reasons to $GITHUB_STEP_SUMMARY when those files are set. Exits non-zero when
# either revision cannot be read, so the macOS check fails instead of passing
# without having looked at the change.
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

base="$1"
head="$2"
platform_list=tests/e2e/macos-platform-tests.json

needed=false
sdk_native=false
reasons=()

require() {
  needed=true
  reasons+=("$1")
}

require_sdk_native() {
  sdk_native=true
  require "$1"
}

# Matches either side of the change, so removing a platform branch counts too.
# The shared E2E helpers use it; Zig files go to scripts/zig_platform_code.py.
has_platform_code() {
  local content
  content="$({ clean_git . show "$head:$1" 2>/dev/null; clean_git . show "$base:$1" 2>/dev/null; } || true)"
  grep -Eq "$2" <<<"$content"
}

ts_platform_code='process\.platform|platform\(\)'

if ! jq -e 'type == "array"' "$platform_list" >/dev/null 2>&1; then
  printf 'error: %s is missing or not a JSON array; the macOS check cannot decide\n' "$platform_list" >&2
  exit 1
fi

for revision in "$base" "$head"; do
  if ! clean_git . rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
    printf 'error: cannot read revision %s; the macOS check cannot decide\n' "$revision" >&2
    exit 1
  fi
done

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if ! clean_git . -c core.quotePath=false diff --name-only --no-renames -z "$base" "$head" > "$tmp"; then
  printf 'error: git diff %s %s failed; the macOS check cannot decide\n' "$base" "$head" >&2
  exit 1
fi

is_platform_test() {
  jq -e --arg file "$1" 'index($file) != null' "$platform_list" >/dev/null
}

# The TLA+ drivers that only macOS runs are the ones macos.yml names, on
# either side of the change. Each needs macOS when it changes, when a local
# file it imports changes, at any depth, and when a model it checks changes:
# its `module: "Name"`, the files tests/tla/<area>/Name* for its folder
# tests/tla/drivers/<area>/. Linux CI runs every other driver.
driver_inputs=""
driver_models=""

# Prints `path` with its `.` and `..` parts resolved, as a path from the repository root.
normalize_path() {
  local rest="$1/" part path=""
  while [ -n "$rest" ]; do
    part="${rest%%/*}"
    rest="${rest#*/}"
    case "$part" in
      "" | .) ;;
      ..) case "$path" in */*) path="${path%/*}" ;; *) path="" ;; esac ;;
      *) path="${path:+$path/}$part" ;;
    esac
  done
  printf '%s\n' "$path"
}

in_list() {
  case $'\n'"$2" in *$'\n'"$1"$'\n'*) return 0 ;; esac
  return 1
}

# Reads each driver and file once per revision, so a file that only the head
# imports is read on the head even when the base already listed its importer.
collect_driver_inputs() {
  local revision="$1" queue file spec target area name visited=""
  queue="$(clean_git . show "$revision:.github/workflows/macos.yml" 2>/dev/null | grep -oE 'tests/tla/drivers/[A-Za-z0-9_./-]+\.test\.ts' | sort -u || true)"
  while [ -n "$queue" ]; do
    file="${queue%%$'\n'*}"
    if [ "$file" = "$queue" ]; then queue=""; else queue="${queue#*$'\n'}"; fi
    in_list "$file" "$visited" && continue
    visited+="$file"$'\n'
    in_list "$file" "$driver_inputs" || driver_inputs+="$file"$'\n'
    while IFS= read -r spec; do
      target="$(normalize_path "${file%/*}/$spec")"
      case "$target" in *.ts | *.js | *.mjs | *.json) ;; *) target="$target.ts" ;; esac
      queue+="${queue:+$'\n'}$target"
    done < <(clean_git . show "$revision:$file" 2>/dev/null | grep -oE "from [\"']\.\.?/[^\"']+[\"']" | sed -E "s/^from [\"'](.*)[\"']$/\1/" || true)
    area="${file#tests/tla/drivers/}"
    area="${area%%/*}"
    while IFS= read -r name; do
      in_list "tests/tla/$area/$name" "$driver_models" || driver_models+="tests/tla/$area/$name"$'\n'
    done < <(clean_git . show "$revision:$file" 2>/dev/null | grep -oE 'module: "[A-Za-z0-9_]+"' | sed -E 's/^module: "(.*)"$/\1/' || true)
  done
}

collect_driver_inputs "$base"
collect_driver_inputs "$head"

# Whether a macOS-only driver runs `path`: the driver, a file it imports, or a model it checks.
driver_runs() {
  local model
  in_list "$1" "$driver_inputs" && return 0
  while IFS= read -r model; do
    [ -n "$model" ] || continue
    case "$1" in "$model"*) return 0 ;; esac
  done <<<"$driver_models"
  return 1
}

zig_paths=()

if [ -n "${MACOS_REQUESTED:-}" ]; then
  require "$MACOS_REQUESTED"
fi
if [ "${SDK_NATIVE_REQUESTED:-false}" = true ]; then
  require_sdk_native "native SDK addon check requested"
fi

while IFS= read -r -d '' path; do
  [ -n "$path" ] || continue
  case "$path" in
    .github/workflows/macos.yml)
      require_sdk_native "$path: the macOS checks changed" ;;
    scripts/detect-macos-need.sh | scripts/zig_platform_code.py | scripts/child_process.py | scripts/clean_git.py | scripts/clean-git.sh | scripts/zig_facts.py | scripts/zig_facts.zig | scripts/__init__.py | scripts/ci-diff-base.sh | scripts/smoke-binary.sh | scripts/unit_test_shards.py | scripts/named_modules.py | scripts/unit_test_weights.json | scripts/zig_imports.py | scripts/zig_text.py | scripts/download-tla2tools.sh | scripts/download-verified.sh | .github/actions/setup-zig/action.yml | tests/e2e/ci-run-files.sh | tests/e2e/ci-retry-filter.ts | tests/e2e/ci-shards.ts | tests/e2e/e2e-part.ts | "$platform_list" | tests/e2e/macos-shard-weights.json)
      require "$path: the macOS checks changed" ;;
    # The signing tests the unit job runs on macOS, and the files they load.
    scripts/tests/test_macos_signing.py | scripts/tests/test_signed_macos.py | scripts/compare_signed_macos.py | \
      scripts/tests/__init__.py | scripts/tests/workflow_text.py | scripts/zig_verbose.py | \
      scripts/pgso/__init__.py | scripts/pgso/ir_cold_pre_minsize.py | scripts/pgso/linux.py | scripts/pgso/macos.py | \
      scripts/pgso/model.py | scripts/pgso/outliner_suffix.py | scripts/pgso/pipeline.py | scripts/pgso/platforms.py | scripts/pgso/profile_supplement.py | \
      scripts/pgso/qualify.py | scripts/pgso/runner.py | scripts/pgso/toolchain.py)
      require "$path: the macOS signing tests run it" ;;
    # The build job runs the size report action's comparison script with macOS
    # bash 3.2, through the test that reads it and the modules that test imports.
    .github/actions/binary-size-report/action.yml | scripts/tests/test_binary_size.py | scripts/binary_size.py | \
      scripts/binary_size_attribution.py)
      require "$path: the macOS build job runs it" ;;
    build.zig | build.zig.zon)
      require "$path: build configuration changed" ;;
    scripts/sign-and-notarize-macos.sh)
      require "$path: macOS signing changed" ;;
    src/napi_*.zig | sdk/node.js | sdk/tests/test-node-napi.mjs)
      require_sdk_native "$path: native SDK addon changed" ;;
    *.zig)
      zig_paths+=("$path") ;;
    tests/e2e/*.test.ts)
      name="${path#tests/e2e/}"
      if [[ "$name" != */* ]] && is_platform_test "$name"; then
        require "$path: macOS platform E2E file changed"
      fi ;;
    tests/e2e/*.ts)
      if has_platform_code "$path" "$ts_platform_code"; then
        require "$path: shared E2E helper has a platform branch"
      fi ;;
  esac
  if driver_runs "$path"; then
    require "$path: a TLA+ driver that only macOS runs uses it (.github/workflows/macos.yml)"
  fi
done < "$tmp"

# A changed Zig line counts when it is macOS, BSD, or Linux code, or sits in
# or next to such code, before or after the change. When the helper cannot
# decide, the check fails instead of skipping macOS.
if [ "${#zig_paths[@]}" -gt 0 ]; then
  zig_out="$(mktemp)"
  # The helper beside this script, never a scripts/ folder in the checked repository.
  repo_root="$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)"
  if ! printf '%s\0' "${zig_paths[@]}" | PYTHONSAFEPATH=1 PYTHONPATH="$repo_root${PYTHONPATH:+:$PYTHONPATH}" python3 -m scripts.zig_platform_code "$base" "$head" > "$zig_out"; then
    rm -f "$zig_out"
    printf 'error: scripts/zig_platform_code.py failed; the macOS check cannot decide\n' >&2
    exit 1
  fi
  while IFS= read -r -d '' zig_path && IFS= read -r -d '' zig_reason; do
    require "$zig_path: changes macOS or Linux code ($zig_reason)"
  done < "$zig_out"
  rm -f "$zig_out"
fi

if [ "$needed" = true ]; then
  printf 'macOS arm64 checks needed:\n'
  printf '  %s\n' "${reasons[@]}"
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    {
      printf '### macOS arm64 checks run\n\n'
      printf -- '- %s\n' "${reasons[@]}"
    } >>"$GITHUB_STEP_SUMMARY"
  fi
else
  printf 'No macOS-specific change; macOS arm64 checks skipped.\n'
  if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
    printf 'No macOS-specific change; macOS arm64 checks skipped.\n' >>"$GITHUB_STEP_SUMMARY"
  fi
fi

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    printf 'needed=%s\n' "$needed"
    printf 'sdk_native=%s\n' "$sdk_native"
  } >>"$GITHUB_OUTPUT"
fi
