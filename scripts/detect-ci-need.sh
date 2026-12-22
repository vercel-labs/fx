#!/usr/bin/env bash
# Decide which of CI's long model checks a change needs.
#
# Usage: detect-ci-need.sh <base-revision> <head-revision>
#
# libfx: the SDK durable model check, four parts that run
# scripts/sdk-model-check.sh side by side, model-checks tests/tla/sdk/ and
# drives libfx along its state graphs, which takes about 45 minutes in all. A
# pull request runs it only when it touches code libfx owns: sdk/, the SDK
# models in tests/tla/sdk/, their drivers in tests/tla/drivers/*.mjs and
# tests/tla/drivers/sdk/, the shared driver code in tests/tla/drivers/lib/,
# the shared TLC code in tests/tla/lib/, the Node-API and WebAssembly core
# entry points, src/acp/, src/core/hosts/, src/core/session_manager/, or
# scripts/sdk-model-check.sh.
#
# mcp: the TLA+ MCP jobs, the engine models and driver and the host models and
# drivers (three parts of one job: the SignIn model, the other models, and the
# drivers), model-check tests/tla/mcp/ and tests/tla/mcp_host/ and drive the
# MCP engine and fx along them. They run in parallel and take 7 to 28 minutes.
# A pull request runs them only when it touches src/mcp/,
# src/core/mcp_host/, src/core/mcp/, src/core/tool_bridge/ (the fx mcp call
# bridge the host serves), src/core/shared/net_connect.zig (the connect its
# model Connect.tla checks), those models, their drivers in
# tests/tla/drivers/mcp/, tests/tla/drivers/mcp_host/, and
# tests/tla/drivers/lib/, the state graph reader tests/tla/drivers/graph.mjs
# (the menu selection driver reads with it), the shared TLC code in tests/tla/lib/ (the MCP
# driver's bridge runs it), the MCP fixtures in tests/e2e/fixtures/, or the
# helpers the drivers load: tests/e2e/tmux-helpers.ts,
# tests/evals/eval-helpers.ts, tests/e2e/render-lab/tape.ts,
# tests/e2e/mcp-rules-paths.ts and the tests/e2e/fx-spawn.ts it imports, and
# tests/e2e/conditional-guidance-oracle.ts.
#
# The MCP jobs also run for three files outside those folders: two that the
# host models check and the host drivers run, src/core/app/app_mcp_runtime.zig
# (HostSwap.tla, HostLifecycle.tla, SignIn.tla) and src/builtins/mcp.zig
# (ConfigEdit.tla, HostSwap.tla), and src/core/hosts/native_keychain.zig, whose
# keychain_process_timeout is CallMax in StoreLockBudget.tla.
# tests/e2e/fixtures/mcp-modern-http.ts also starts the subagent check, because
# its accepted-input driver loads it. Files that only call into the host, such
# as src/main.zig and src/core/tooling/tool_runtime.zig, are checked by the run
# on main. src/acp/sessions.zig (appendMcpConfigs) is also modeled by
# ConfigEdit.tla, but a change to it starts only the libfx and ACP jobs, not
# these MCP jobs, so when you change appendMcpConfigs, run
# tests/tla/mcp_host/check.sh --model ConfigEdit and
# bun test ./tests/tla/drivers/mcp_host/config-edit.test.ts by hand, or run
# gh workflow run ci.yml --ref <branch>.
#
# transcript_window: the TLA+ transcript window job model-checks
# tests/tla/transcript_window/ and drives the window's core along the model
# both ways. A pull request runs it only when it touches
# src/ui/transcript/transcript_window*, that model, its drivers in
# tests/tla/drivers/transcript_window/, the driver code they share:
# tests/tla/drivers/lib/ and tests/tla/drivers/graph.mjs, or the helpers
# those drivers load: tests/e2e/tmux-helpers.ts, tests/e2e/saved-sessions.ts,
# and tests/evals/eval-helpers.ts.
#
# subagent: the TLA+ subagent deep models, subagent, turn cancel, and
# session models, and subagent and session-write drivers jobs
# model-check the design configs of tests/tla/subagent/,
# tests/tla/turn_cancel/, and tests/tla/submit_gate/ and the session-write,
# live sessions, and accepted-input models in tests/tla/session/, and drive a
# built fx along them; they run in parallel and take 10 to 14 minutes. A pull
# request runs them only when it touches src/core/subagent/, src/core/session/,
# src/core/agent/worker_runtime.zig,
# src/core/agent/runtime/parallel_execution.zig,
# src/core/app/app_session_runtime.zig, src/core/app/input_submit_runtime.zig,
# src/core/app/app_agents_runtime.zig (the view's lent cards and the drop
# notice of a session change or close), those models, their drivers in
# tests/tla/drivers/subagent/, tests/tla/drivers/session/write.test.ts,
# tests/tla/drivers/session/live.test.ts, and
# tests/tla/drivers/session/accepted-input.test.ts, the full-disk cancel
# driver in tests/tla/drivers/turn_cancel/, the session log's reserve in
# src/core/session_manager/log.zig and storage.zig, the batch writes in
# src/core/session_manager/session.zig that the accepted-input and turn
# cancel models check, src/core/execution/managed_execution_contract.zig and
# src/tools/shell/ (shell wait behavior used by the quiet-relay driver), the
# shared code in
# tests/tla/lib/ and tests/tla/drivers/lib/, or the helpers those drivers load:
# tests/e2e/tmux-helpers.ts, tests/e2e/saved-sessions.ts,
# tests/evals/eval-helpers.ts, tests/e2e/fixtures/mcp-modern-http.ts,
# tests/e2e/fixtures/shared-helpers.ts, tests/e2e/preloaded-libraries.ts, and
# tests/e2e/fixtures/session-write-fault.c.
#
# managed_execution: the TLA+ shell quiet notice model job model-checks the
# design configs of tests/tla/managed_execution/ and drives quiet_notice.zig
# and a built fx along the model. A pull request runs it only when it touches
# src/core/execution/quiet_notice.zig,
# src/core/execution/managed_execution.zig,
# src/core/execution/managed_execution_contract.zig, src/tools/shell/, that
# model, its
# drivers in tests/tla/drivers/managed_execution/, the shared code in
# tests/tla/lib/, tests/tla/drivers/lib/, and tests/tla/drivers/graph.mjs, or
# the helpers those drivers load: tests/e2e/tmux-helpers.ts and
# tests/evals/eval-helpers.ts.
#
# acp: the TLA+ ACP models and drivers job model-checks tests/tla/acp/ and
# drives the built fx acp along those models. A pull request runs it only when
# it touches src/acp/, those models, their drivers in tests/tla/drivers/acp/,
# the code they share: tests/tla/drivers/lib/ and tests/tla/lib/, or the
# helpers the drivers load: the fake Gateway in tests/e2e/tmux-helpers.ts,
# tests/evals/eval-helpers.ts, and the saved-session helpers in
# tests/e2e/saved-sessions.ts.
#
# login_per_team: the TLA+ login per team job model-checks
# tests/tla/auth/LoginPerTeam.tla: on a pull request the login store's configs
# and planted bugs; on a push to main or a dispatch every LoginPerTeam config.
# A pull request runs it when it touches src/core/auth/,
# src/core/hosts/native_keychain.zig (the keyed Keychain items), the auth
# callers that enforce login binding and team readiness
# (src/core/team_readiness/, src/core/app/app_auth_runtime.zig,
# src/core/app/app_callbacks.zig, src/core/gateway/gateway_provider.zig,
# src/core/gateway_endpoint/, src/acp/server.zig, src/acp/prompt.zig,
# src/core/cli/cli_surface.zig), the models in tests/tla/auth/, or the shared
# TLC code in tests/tla/lib/.
#
# tests/e2e/tmux-helpers.ts imports tests/e2e/fixtures/held-replies.ts, so
# each check that tmux-helpers.ts starts also runs when that file changes.
#
# All seven run when the change touches build.zig, build.zig.zon,
# .github/workflows/ci.yml, this script, the scripts/clean-git.sh it sources,
# scripts/ci-diff-base.sh, which picks the base it diffs against, or
# scripts/download-tla2tools.sh and the scripts/download-verified.sh it runs,
# which every one of them uses to fetch TLC. A change to shared code the checks
# also run, such
# as the agent loop, is checked by the run on main. Set CI_NEED_REQUESTED to a
# reason to force every check.
#
# Writes libfx, mcp, transcript_window, subagent, managed_execution, acp, and
# login_per_team, each true or false, to $GITHUB_OUTPUT and the reasons to $GITHUB_STEP_SUMMARY
# when those files are set. Exits non-zero when either revision cannot be read,
# so the checks fail instead of passing without having looked at the change.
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

libfx=false
mcp=false
transcript_window=false
subagent=false
managed_execution=false
acp=false
login_per_team=false
libfx_reasons=()
mcp_reasons=()
transcript_window_reasons=()
subagent_reasons=()
managed_execution_reasons=()
acp_reasons=()
login_per_team_reasons=()

require_libfx() {
  libfx=true
  libfx_reasons+=("$1")
}

require_mcp() {
  mcp=true
  mcp_reasons+=("$1")
}

require_transcript_window() {
  transcript_window=true
  transcript_window_reasons+=("$1")
}

require_subagent() {
  subagent=true
  subagent_reasons+=("$1")
}

require_managed_execution() {
  managed_execution=true
  managed_execution_reasons+=("$1")
}

require_acp() {
  acp=true
  acp_reasons+=("$1")
}

require_login_per_team() {
  login_per_team=true
  login_per_team_reasons+=("$1")
}

require_all() {
  require_libfx "$1"
  require_mcp "$1"
  require_transcript_window "$1"
  require_subagent "$1"
  require_managed_execution "$1"
  require_acp "$1"
  require_login_per_team "$1"
}

for revision in "$base" "$head"; do
  if ! clean_git . rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
    printf 'error: cannot read revision %s; CI cannot decide which checks to run\n' "$revision" >&2
    exit 1
  fi
done

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if ! clean_git . -c core.quotePath=false diff --name-only --no-renames -z "$base" "$head" > "$tmp"; then
  printf 'error: git diff %s %s failed; CI cannot decide which checks to run\n' "$base" "$head" >&2
  exit 1
fi

if [ -n "${CI_NEED_REQUESTED:-}" ]; then
  require_all "$CI_NEED_REQUESTED"
fi

while IFS= read -r -d '' path; do
  [ -n "$path" ] || continue
  case "$path" in
    .github/workflows/ci.yml | scripts/detect-ci-need.sh | scripts/ci-diff-base.sh | scripts/clean-git.sh)
      require_all "$path: the checks changed" ;;
    build.zig | build.zig.zon)
      require_all "$path: build configuration changed" ;;
    scripts/download-tla2tools.sh | scripts/download-verified.sh)
      require_all "$path: the model checks' TLC download changed" ;;
    sdk/*)
      require_libfx "$path: libfx SDK changed" ;;
    tests/tla/sdk/* | scripts/sdk-model-check.sh)
      require_libfx "$path: libfx model or its check changed" ;;
    # Before the libfx drivers: in a case pattern * also matches /, so the
    # *.mjs pattern below would take these folders' .mjs files too.
    tests/tla/drivers/mcp/* | tests/tla/drivers/mcp_host/*)
      require_mcp "$path: MCP driver changed" ;;
    tests/tla/drivers/acp/*)
      require_acp "$path: ACP driver changed" ;;
    tests/tla/drivers/sdk/*)
      require_libfx "$path: libfx driver changed" ;;
    tests/tla/drivers/lib/*)
      require_libfx "$path: shared driver code changed"
      require_mcp "$path: shared driver code changed"
      require_transcript_window "$path: shared driver code changed"
      require_subagent "$path: shared driver code changed"
      require_managed_execution "$path: shared driver code changed"
      require_acp "$path: shared driver code changed" ;;
    tests/tla/drivers/subagent/* | tests/tla/drivers/session/write.test.ts | tests/tla/drivers/session/live.test.ts | tests/tla/drivers/session/accepted-input.test.ts | tests/tla/drivers/turn_cancel/*)
      require_subagent "$path: subagent, session-write, live sessions, accepted-input, or full-disk cancel driver changed" ;;
    tests/tla/drivers/managed_execution/*)
      require_managed_execution "$path: shell quiet notice driver changed" ;;
    tests/tla/drivers/transcript_window/*)
      require_transcript_window "$path: transcript window driver changed" ;;
    tests/tla/drivers/graph.mjs)
      require_libfx "$path: shared driver code changed"
      require_mcp "$path: shared driver code changed"
      require_transcript_window "$path: shared driver code changed"
      require_managed_execution "$path: shared driver code changed" ;;
    tests/tla/drivers/*.mjs)
      # The other drivers' folders hold other models' code.
      if [[ "${path#tests/tla/drivers/}" != */* ]]; then
        require_libfx "$path: libfx driver changed"
      fi ;;
    src/napi_*.zig | src/wasm_core_main.zig)
      require_libfx "$path: libfx entry point changed" ;;
    # Before the src/acp/* arm below, which would match these files and stop there.
    src/acp/server.zig | src/acp/prompt.zig)
      require_libfx "$path: code libfx owns changed"
      require_acp "$path: ACP code changed"
      require_login_per_team "$path: ACP auth and login-binding code changed" ;;
    src/acp/* | src/protocol/jsonrpc_codec.zig)
      require_libfx "$path: code libfx owns changed"
      require_acp "$path: ACP code changed" ;;
    # Before the src/core/hosts/* arm below, which would match this file and stop there.
    src/core/hosts/native_keychain.zig)
      require_libfx "$path: code libfx owns changed"
      require_mcp "$path: the keychain timeout StoreLockBudget.tla checks changed"
      require_login_per_team "$path: the keyed login Keychain items changed" ;;
    src/core/session_manager/log.zig | src/core/session_manager/storage.zig)
      require_libfx "$path: code libfx owns changed"
      require_subagent "$path: the session log's reserve for the cancel mark changed" ;;
    src/core/session_manager/session.zig)
      require_libfx "$path: code libfx owns changed"
      require_subagent "$path: the batch writes the accepted-input and turn cancel models check changed" ;;
    src/core/hosts/* | src/core/session_manager/*)
      require_libfx "$path: code libfx owns changed" ;;
    src/mcp/* | src/core/mcp_host/* | src/core/mcp/* | src/core/tool_bridge/* | src/core/shared/net_connect.zig)
      require_mcp "$path: MCP code changed" ;;
    # Each on a line of its own, so that a change to the list above never meets one to this.
    src/core/app/app_mcp_runtime.zig)
      require_mcp "$path: the host's leases, swaps and sign-in sink changed" ;;
    src/builtins/mcp.zig)
      require_mcp "$path: the host's loading and config reading changed" ;;
    tests/tla/mcp/* | tests/tla/mcp_host/*)
      require_mcp "$path: MCP model changed" ;;
    src/ui/transcript/transcript_window*)
      require_transcript_window "$path: transcript window code changed" ;;
    tests/tla/transcript_window/*)
      require_transcript_window "$path: transcript window model changed" ;;
    src/core/execution/quiet_notice.zig | src/core/execution/managed_execution.zig)
      require_managed_execution "$path: shell quiet notice code changed" ;;
    src/core/execution/managed_execution_contract.zig | src/tools/shell/*)
      require_managed_execution "$path: shell quiet notice code changed"
      require_subagent "$path: shell wait behavior used by subagent quiet-relay driver changed" ;;
    tests/tla/managed_execution/*)
      require_managed_execution "$path: shell quiet notice model changed" ;;
    src/core/auth/* | src/core/team_readiness/* | src/core/app/app_auth_runtime.zig | src/core/app/app_callbacks.zig | src/core/gateway/gateway_provider.zig | src/core/gateway_endpoint/* | src/core/cli/cli_surface.zig)
      require_login_per_team "$path: login store, sign-in, or auth caller code changed" ;;
    tests/tla/auth/*)
      require_login_per_team "$path: login per team model changed" ;;
    src/core/subagent/* | src/core/session/* | src/core/agent/worker_runtime.zig | src/core/agent/runtime/parallel_execution.zig | src/core/app/app_session_runtime.zig | src/core/app/input_submit_runtime.zig | src/core/app/app_agents_runtime.zig)
      require_subagent "$path: subagent, session, accepted-input, or submit gate code changed" ;;
    tests/tla/subagent/* | tests/tla/turn_cancel/* | tests/tla/session/check.sh | tests/tla/session/SessionWrite* | tests/tla/session/session-write* | tests/tla/session/LiveSessions* | tests/tla/session/live-* | tests/tla/session/AcceptedInput* | tests/tla/session/accepted-* | tests/tla/submit_gate/*)
      require_subagent "$path: subagent, session-write, live sessions, accepted-input, or submit gate model changed" ;;
    tests/tla/acp/*)
      require_acp "$path: ACP model changed" ;;
    tests/tla/lib/*)
      require_libfx "$path: shared model-check code changed"
      require_mcp "$path: shared model-check code changed"
      require_subagent "$path: shared model-check code changed"
      require_managed_execution "$path: shared model-check code changed"
      require_acp "$path: shared TLC script changed"
      require_login_per_team "$path: shared TLC script changed" ;;
    tests/e2e/mcp-rules-paths.ts | tests/e2e/fx-spawn.ts | tests/e2e/conditional-guidance-oracle.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
    # Before the mcp-* arm below, which would match this file and stop there.
    tests/e2e/fixtures/mcp-modern-http.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the accepted-input driver loads changed" ;;
    tests/e2e/tmux-helpers.ts | tests/e2e/fixtures/held-replies.ts | tests/evals/eval-helpers.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the subagent and session drivers load changed"
      require_managed_execution "$path: a file the shell quiet notice driver loads changed"
      require_acp "$path: a file the ACP drivers load changed" ;;
    tests/e2e/saved-sessions.ts)
      require_subagent "$path: a file the accepted-input driver loads changed"
      require_acp "$path: a file the ACP drivers load changed" ;;
    tests/e2e/fixtures/shared-helpers.ts)
      require_subagent "$path: a file the subagent view waits driver loads changed" ;;
    tests/e2e/preloaded-libraries.ts | tests/e2e/fixtures/session-write-fault.c)
      require_subagent "$path: a file the accepted-input driver loads changed" ;;
    tests/e2e/fixtures/mcp-* | tests/e2e/render-lab/tape.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
  esac
  # The transcript window drivers load these helpers too. The arms above
  # match them first, so they are checked here on their own.
  case "$path" in
    tests/e2e/tmux-helpers.ts | tests/e2e/fixtures/held-replies.ts | tests/e2e/saved-sessions.ts | tests/evals/eval-helpers.ts)
      require_transcript_window "$path: a file the transcript window drivers load changed" ;;
  esac
done < "$tmp"

# Prints whether one check runs, and why. The reasons follow the name and
# whether it is needed.
report() {
  local name="$1" needed="$2"
  shift 2
  if [ "$needed" = true ]; then
    printf '%s check needed:\n' "$name"
    printf '  %s\n' "$@"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      {
        printf '### %s check runs\n\n' "$name"
        printf -- '- %s\n' "$@"
        printf '\n'
      } >>"$GITHUB_STEP_SUMMARY"
    fi
  else
    printf 'No %s change; the %s check runs on main.\n' "$name" "$name"
    if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
      printf 'No %s change; the %s check runs on main.\n\n' "$name" "$name" >>"$GITHUB_STEP_SUMMARY"
    fi
  fi
}

# The ${array[@]+...} form keeps an empty array from tripping set -u in bash
# 3.2, which macOS ships.
report libfx "$libfx" ${libfx_reasons[@]+"${libfx_reasons[@]}"}
report MCP "$mcp" ${mcp_reasons[@]+"${mcp_reasons[@]}"}
report "transcript window" "$transcript_window" ${transcript_window_reasons[@]+"${transcript_window_reasons[@]}"}
report "subagent and session-write" "$subagent" ${subagent_reasons[@]+"${subagent_reasons[@]}"}
report "shell quiet notice" "$managed_execution" ${managed_execution_reasons[@]+"${managed_execution_reasons[@]}"}
report ACP "$acp" ${acp_reasons[@]+"${acp_reasons[@]}"}
report "login per team" "$login_per_team" ${login_per_team_reasons[@]+"${login_per_team_reasons[@]}"}

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    printf 'libfx=%s\n' "$libfx"
    printf 'mcp=%s\n' "$mcp"
    printf 'transcript_window=%s\n' "$transcript_window"
    printf 'subagent=%s\n' "$subagent"
    printf 'managed_execution=%s\n' "$managed_execution"
    printf 'acp=%s\n' "$acp"
    printf 'login_per_team=%s\n' "$login_per_team"
  } >>"$GITHUB_OUTPUT"
fi
