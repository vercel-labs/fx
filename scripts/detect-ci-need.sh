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
# entry points, src/acp/, src/protocol/, src/core/hosts/,
# src/libfx/session_manager/, the storage it reaches through its socket in
# src/core/session_storage/, or scripts/sdk-model-check.sh.
#
# mcp: the TLA+ MCP jobs, the engine models and driver and the host models and
# drivers (three parts of one job: the SignIn model, the other models, and the
# drivers), model-check tests/tla/mcp/ and tests/tla/mcp_host/ and drive the
# MCP engine and fx along them. They run in parallel and take 7 to 28 minutes.
# A pull request runs them only when it touches src/mcp/,
# src/core/mcp_host/, src/libfx/mcp/, src/core/shared/net_connect.zig (the
# connect its model Connect.tla checks), those models, their drivers in
# tests/tla/drivers/mcp/, tests/tla/drivers/mcp_host/, and
# tests/tla/drivers/lib/, the shared TLC code in tests/tla/lib/ (the MCP
# driver's bridge runs it), the MCP fixtures in tests/e2e/fixtures/, or the
# helpers the drivers load: tests/e2e/tmux-helpers.ts,
# tests/evals/eval-helpers.ts, tests/e2e/render-lab/tape.ts,
# tests/e2e/mcp-rules-paths.ts, and tests/e2e/conditional-guidance-oracle.ts.
#
# The MCP jobs also run for three files outside those folders: two that the
# host models check and the host drivers run, src/core/app/app_mcp_runtime.zig
# (HostSwap.tla, HostLifecycle.tla, SignIn.tla) and src/builtins/mcp.zig
# (ConfigEdit.tla, HostSwap.tla), and src/core/hosts/native_keychain.zig, whose
# keychain_process_timeout is CallMax in StoreLockBudget.tla.
# tests/e2e/fixtures/mcp-modern-http.ts also starts the subagent check, because
# its accepted-input driver loads it. Files that only call into the host, such
# as src/main.zig and src/host/tools/tool_runtime.zig, are checked by the run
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
# subagent: the TLA+ subagent and session-write models job model-checks the
# design configs of tests/tla/subagent/ and the session-write, live sessions,
# and accepted-input models in tests/tla/session/, and drives a built fx along
# them, which takes a few minutes. The TLA+ storage socket model and driver
# job reads the same output: it checks the storage socket model,
# tests/tla/session_manager/StorageSocket.tla with its planted bugs, and runs
# the real session format over each planted storage defect
# (tests/tla/drivers/session_manager/storage-socket.test.ts). A pull request
# runs them only when it touches src/libfx/session_manager/,
# src/core/session_storage/, that model and its check.sh, that driver and its
# lab,
# src/libfx/subagent/, its host files in src/host/subagent/, src/libfx/session/,
# src/libfx/agent/worker_runtime.zig,
# src/libfx/agent/runtime/parallel_execution.zig,
# src/core/app/app_session_runtime.zig, those models, their drivers in
# tests/tla/drivers/subagent/, tests/tla/drivers/session/write.test.ts,
# tests/tla/drivers/session/live.test.ts, and
# tests/tla/drivers/session/accepted-input.test.ts, the shared code in
# tests/tla/lib/ and tests/tla/drivers/lib/, or the helpers those drivers load:
# tests/e2e/tmux-helpers.ts, tests/e2e/saved-sessions.ts, and
# tests/evals/eval-helpers.ts.
#
# managed_execution: the TLA+ shell quiet notice model job model-checks the
# design configs of tests/tla/managed_execution/ and drives quiet_notice.zig
# and a built fx along the model. A pull request runs it only when it touches
# src/core/shared/quiet_notice.zig,
# src/core/execution/managed_execution.zig, src/tools/shell/, that model, its
# drivers in tests/tla/drivers/managed_execution/, the shared code in
# tests/tla/lib/, tests/tla/drivers/lib/, and tests/tla/drivers/graph.mjs, or
# the helpers those drivers load: tests/e2e/tmux-helpers.ts and
# tests/evals/eval-helpers.ts.
#
# acp: the two TLA+ ACP models and drivers jobs model-check tests/tla/acp/ and
# drive the built fx acp along those models. A pull request runs them only when
# it touches src/acp/, src/protocol/, those models, their drivers in
# tests/tla/drivers/acp/, the code they share: tests/tla/drivers/lib/ and
# tests/tla/lib/, the helpers the drivers load: the fake Gateway in
# tests/e2e/tmux-helpers.ts and tests/evals/eval-helpers.ts, or the TUI's
# message shadow that the TUI-client driver runs:
# src/core/app/app_callbacks.zig and src/core/app/tui_messages.zig. It also runs
# when it touches the TUI's leader socket (src/core/app/tui_leader_connection.zig,
# tui_served_session.zig, app_session_leader_runtime.zig), which the TUI leader
# drivers run.
#
# turns: the turn event driver, tests/tla/drivers/agent_runtime/turn_events.ts,
# runs on every pull request on fx acp, fx ask, and the TUI. It also runs on
# the Node addon and fx-core.wasm, which the Model drivers job then builds,
# only when the change touches the turn's code or its check: sdk/, the
# Node-API and WebAssembly core entry points, src/libfx/, src/acp/,
# src/libfx/agent/, the turn event models in tests/tla/agent_runtime/
# (TurnEvents*, TurnRules.tla, MCTurnEvents.tla, and turn-events*), the
# driver and its runners (tests/tla/drivers/agent_runtime/turn_events*), the
# ACP client it loads (tests/tla/drivers/acp/turn_events/), or the shared
# driver code in tests/tla/drivers/lib/. The same builds then run libfx's
# socket driver (tests/tla/drivers/libfx/sockets.ts), which a change to its
# model (tests/tla/libfx/), the driver, or the rules it checks
# (src/host/tools/host_tool_runtime.zig, src/host/tools/tool_admission.zig,
# src/core/config/startup_state.zig, src/core/hosts/js_host_permission.zig)
# also starts.
#
# tui_leader: the TUI leader drivers job runs tests/tla/drivers/acp/tui_leader/join.ts
# and publish.ts against the built TUI. A pull request runs it only when it touches
# the TUI's leader socket (src/core/app/tui_leader_connection.zig,
# tui_served_session.zig, app_session_leader_runtime.zig), the places that publish to
# it (src/core/app/app_session_runtime.zig, src/main.zig), those drivers, the shared
# driver code in tests/tla/drivers/lib/, or the helpers they load: the fake Gateway in
# tests/e2e/tmux-helpers.ts and tests/evals/eval-helpers.ts.
#
# All eight run when the change touches build.zig, build.zig.zon,
# .github/workflows/ci.yml, this script, or scripts/ci-diff-base.sh, which picks
# the base it diffs against. A change to shared code the checks also run, such
# as the agent loop, is checked by the run on main. Set CI_NEED_REQUESTED to a
# reason to force every check.
#
# Writes libfx, mcp, transcript_window, subagent, managed_execution, acp,
# turns, and tui_leader, each true or false, to $GITHUB_OUTPUT and the reasons to $GITHUB_STEP_SUMMARY
# when those files are set. Exits non-zero when either revision cannot be read,
# so the checks fail instead of passing without having looked at the change.
set -euo pipefail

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
turns=false
tui_leader=false
libfx_reasons=()
mcp_reasons=()
transcript_window_reasons=()
subagent_reasons=()
managed_execution_reasons=()
acp_reasons=()
turns_reasons=()
tui_leader_reasons=()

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

require_turns() {
  turns=true
  turns_reasons+=("$1")
}

require_tui_leader() {
  tui_leader=true
  tui_leader_reasons+=("$1")
}

require_all() {
  require_libfx "$1"
  require_mcp "$1"
  require_transcript_window "$1"
  require_subagent "$1"
  require_managed_execution "$1"
  require_acp "$1"
  require_turns "$1"
  require_tui_leader "$1"
}

for revision in "$base" "$head"; do
  if ! git rev-parse --verify --quiet "$revision^{commit}" >/dev/null; then
    printf 'error: cannot read revision %s; CI cannot decide which checks to run\n' "$revision" >&2
    exit 1
  fi
done

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT

if ! git -c core.quotePath=false diff --name-only --no-renames -z "$base" "$head" > "$tmp"; then
  printf 'error: git diff %s %s failed; CI cannot decide which checks to run\n' "$base" "$head" >&2
  exit 1
fi

if [ -n "${CI_NEED_REQUESTED:-}" ]; then
  require_all "$CI_NEED_REQUESTED"
fi

while IFS= read -r -d '' path; do
  [ -n "$path" ] || continue
  case "$path" in
    .github/workflows/ci.yml | scripts/detect-ci-need.sh | scripts/ci-diff-base.sh)
      require_all "$path: the checks changed" ;;
    build.zig | build.zig.zon)
      require_all "$path: build configuration changed" ;;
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
    tests/tla/drivers/subagent/* | tests/tla/drivers/session/write.test.ts | tests/tla/drivers/session/live.test.ts | tests/tla/drivers/session/accepted-input.test.ts)
      require_subagent "$path: subagent, session-write, live sessions, or accepted-input driver changed" ;;
    tests/tla/drivers/managed_execution/*)
      require_managed_execution "$path: shell quiet notice driver changed" ;;
    tests/tla/drivers/transcript_window/*)
      require_transcript_window "$path: transcript window driver changed" ;;
    tests/tla/drivers/graph.mjs)
      require_libfx "$path: shared driver code changed"
      require_transcript_window "$path: shared driver code changed"
      require_managed_execution "$path: shared driver code changed" ;;
    tests/tla/drivers/*.mjs)
      # The other drivers' folders hold other models' code.
      if [[ "${path#tests/tla/drivers/}" != */* ]]; then
        require_libfx "$path: libfx driver changed"
      fi ;;
    src/napi_*.zig | src/wasm_core_main.zig)
      require_libfx "$path: libfx entry point changed" ;;
    src/acp/* | src/protocol/*)
      require_libfx "$path: code libfx owns changed"
      require_acp "$path: ACP code changed" ;;
    src/core/app/tui_leader_connection.zig | src/core/app/tui_served_session.zig | src/core/app/app_session_leader_runtime.zig)
      require_acp "$path: the TUI leader socket, which the TUI leader drivers run, changed" ;;
    # Before the src/core/hosts/* arm below, which would match this file and stop there.
    src/core/hosts/native_keychain.zig)
      require_libfx "$path: code libfx owns changed"
      require_mcp "$path: the keychain timeout StoreLockBudget.tla checks changed" ;;
    src/libfx/session_manager/* | src/core/session_storage/*)
      require_libfx "$path: code libfx owns changed"
      require_subagent "$path: the session format or its storage, which the storage socket driver runs, changed" ;;
    src/core/hosts/*)
      require_libfx "$path: code libfx owns changed" ;;
    src/mcp/* | src/core/mcp_host/* | src/libfx/mcp/* | src/core/shared/net_connect.zig)
      require_mcp "$path: MCP code changed" ;;
    # Each on a line of its own, so that a change to the list above never meets one to this.
    src/core/app/app_mcp_runtime.zig)
      require_mcp "$path: the host's leases, swaps and sign-in sink changed" ;;
    src/builtins/mcp.zig)
      require_mcp "$path: the host's loading and config reading changed" ;;
    src/core/app/app_callbacks.zig | src/core/app/tui_messages.zig)
      require_acp "$path: the TUI's message shadow, which the TUI-client driver runs, changed" ;;
    tests/tla/mcp/* | tests/tla/mcp_host/*)
      require_mcp "$path: MCP model changed" ;;
    src/ui/transcript/transcript_window*)
      require_transcript_window "$path: transcript window code changed" ;;
    tests/tla/transcript_window/*)
      require_transcript_window "$path: transcript window model changed" ;;
    src/core/shared/quiet_notice.zig | src/core/execution/managed_execution.zig | src/tools/shell/*)
      require_managed_execution "$path: shell quiet notice code changed" ;;
    tests/tla/managed_execution/*)
      require_managed_execution "$path: shell quiet notice model changed" ;;
    src/libfx/subagent/* | src/host/subagent/* | src/libfx/session/* | src/libfx/agent/worker_runtime.zig | src/libfx/agent/runtime/parallel_execution.zig | src/core/app/app_session_runtime.zig)
      require_subagent "$path: subagent, session, or accepted-input code changed" ;;
    tests/tla/subagent/* | tests/tla/session/SessionWrite* | tests/tla/session/session-write* | tests/tla/session/LiveSessions* | tests/tla/session/live-* | tests/tla/session/AcceptedInput* | tests/tla/session/accepted-*)
      require_subagent "$path: subagent, session-write, live sessions, or accepted-input model changed" ;;
    tests/tla/session_manager/StorageSocket* | tests/tla/session_manager/check.sh)
      require_subagent "$path: the storage socket model or its checker changed" ;;
    tests/tla/drivers/session_manager/storage-socket.test.ts | tests/tla/drivers/session_manager/storage_socket_lab.zig)
      require_subagent "$path: the storage socket driver changed" ;;
    tests/tla/acp/*)
      require_acp "$path: ACP model changed" ;;
    tests/tla/lib/*)
      require_libfx "$path: shared model-check code changed"
      require_mcp "$path: shared model-check code changed"
      require_subagent "$path: shared model-check code changed"
      require_managed_execution "$path: shared model-check code changed"
      require_acp "$path: shared TLC script changed" ;;
    tests/e2e/mcp-rules-paths.ts | tests/e2e/conditional-guidance-oracle.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
    # Before the mcp-* arm below, which would match this file and stop there.
    tests/e2e/fixtures/mcp-modern-http.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the accepted-input driver loads changed" ;;
    tests/e2e/tmux-helpers.ts | tests/evals/eval-helpers.ts)
      require_mcp "$path: a file the MCP drivers load changed"
      require_subagent "$path: a file the subagent and session drivers load changed"
      require_managed_execution "$path: a file the shell quiet notice driver loads changed"
      require_acp "$path: a file the ACP drivers load changed" ;;
    tests/e2e/saved-sessions.ts)
      require_subagent "$path: a file the accepted-input driver loads changed" ;;
    tests/e2e/fixtures/mcp-* | tests/e2e/render-lab/tape.ts)
      require_mcp "$path: a file the MCP drivers load changed" ;;
  esac
  # The transcript window drivers load these helpers too. The arms above
  # match them first, so they are checked here on their own.
  case "$path" in
    tests/e2e/tmux-helpers.ts | tests/e2e/saved-sessions.ts | tests/evals/eval-helpers.ts)
      require_transcript_window "$path: a file the transcript window drivers load changed" ;;
  esac
  # The turn event driver's libfx surfaces. Many of these paths start other
  # checks in the arms above, so they are checked here on their own.
  case "$path" in
    sdk/* | src/napi_*.zig | src/wasm_core_main.zig | src/libfx/* | src/acp/*)
      require_turns "$path: code a turn runs through on libfx changed" ;;
    tests/tla/agent_runtime/TurnEvents* | tests/tla/agent_runtime/TurnRules.tla | tests/tla/agent_runtime/MCTurnEvents.tla | tests/tla/agent_runtime/turn-events*)
      require_turns "$path: turn event model changed" ;;
    tests/tla/drivers/agent_runtime/turn_events* | tests/tla/drivers/acp/turn_events/* | tests/tla/drivers/lib/*)
      require_turns "$path: turn event driver or its shared code changed" ;;
    tests/tla/libfx/* | tests/tla/drivers/libfx/* | src/host/tools/host_tool_runtime.zig | src/host/tools/tool_admission.zig | src/core/config/startup_state.zig | src/core/hosts/js_host_permission.zig)
      require_turns "$path: libfx's socket model, its driver, or the rules it checks changed" ;;
  esac
  # The TUI leader drivers, tests/tla/drivers/acp/tui_leader/join.ts and publish.ts: the TUI's
  # leader socket and the places that publish its session and settings to it. Many of these
  # paths start other checks in the arms above, so they are checked here on their own.
  case "$path" in
    src/core/app/tui_leader_connection.zig | src/core/app/tui_served_session.zig | src/core/app/app_session_leader_runtime.zig | src/core/app/app_session_runtime.zig | src/main.zig)
      require_tui_leader "$path: the TUI's leader socket or a place that publishes to it changed" ;;
    tests/tla/drivers/acp/tui_leader/* | tests/tla/drivers/lib/* | tests/e2e/tmux-helpers.ts | tests/evals/eval-helpers.ts)
      require_tui_leader "$path: a TUI leader driver or a file it loads changed" ;;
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
report "turn events on libfx" "$turns" ${turns_reasons[@]+"${turns_reasons[@]}"}
report "TUI leader" "$tui_leader" ${tui_leader_reasons[@]+"${tui_leader_reasons[@]}"}

if [ -n "${GITHUB_OUTPUT:-}" ]; then
  {
    printf 'libfx=%s\n' "$libfx"
    printf 'mcp=%s\n' "$mcp"
    printf 'transcript_window=%s\n' "$transcript_window"
    printf 'subagent=%s\n' "$subagent"
    printf 'managed_execution=%s\n' "$managed_execution"
    printf 'acp=%s\n' "$acp"
    printf 'turns=%s\n' "$turns"
    printf 'tui_leader=%s\n' "$tui_leader"
  } >>"$GITHUB_OUTPUT"
fi
