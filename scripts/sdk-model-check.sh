#!/usr/bin/env bash
# Model-checks the libfx durable-session models and drives libfx along their
# state graphs, in one of four parts that CI runs side by side.
#
#   scripts/sdk-model-check.sh <part>     part is 1, 2, 3, or 4
#   scripts/sdk-model-check.sh --list     prints "<part><tab><command>" lines
#
# Every part first runs tests/tla/sdk/check.sh, which checks the models with
# TLC and writes the graphs the drivers walk; each driver needs those graphs.
# The parts hold about the same time of driver runs, measured on CI.
# Needs TLA2TOOLS_JAR, Java, Bun, and the SDK build in zig-out.
set -euo pipefail

parts=(
  # Part 1: DurableSteer and UiStreamOrder.
  "1|bun tests/tla/drivers/drive-steer.mjs ideal --walks 20 --seed 2"
  "1|bun tests/tla/drivers/drive-steer.mjs faults --walks 20 --seed 7"
  "1|bun tests/tla/drivers/drive-steer.mjs faults --walks 10 --seed 4 --hooks"
  "1|bun tests/tla/drivers/drive-steer.mjs faults --walks 10 --seed 6 --backend wasm"
  "1|bun tests/tla/drivers/drive-steer.mjs faults --walks 8 --seed 8 --stream-lag 400"
  "1|bun tests/tla/drivers/sdk/ui-order.ts"
  "1|bun tests/tla/drivers/sdk/ui-order.ts --fuzz 20 --seed 3"
  # Part 2: the send and lookup graphs.
  "2|bun tests/tla/drivers/drive.mjs send --walks 40"
  "2|bun tests/tla/drivers/drive.mjs send --walks 20 --seed 3 --hooks"
  "2|bun tests/tla/drivers/drive.mjs lookup --walks 40 --seed 7"
  "2|bun tests/tla/drivers/drive.mjs send --walks 20 --seed 3 --durability world"
  "2|bun tests/tla/drivers/drive.mjs lookup --walks 20 --seed 9 --durability world"
  # Part 3: the write, cutoff, hand-off, leased, and queue graphs.
  "3|bun tests/tla/drivers/drive.mjs write --walks 20 --seed 4"
  "3|bun tests/tla/drivers/drive.mjs cutoff --walks 20 --seed 5"
  "3|bun tests/tla/drivers/drive.mjs handoff --walks 25 --seed 7"
  "3|bun tests/tla/drivers/drive.mjs leased --walks 40 --seed 12"
  "3|bun tests/tla/drivers/drive.mjs queue --walks 40 --seed 4"
  # The stop limits on an open turn (DurableStops): a stopped turn is halted or
  # stuck, as a cut-off or hand-off leaves it, so the cutoff and hand-off graphs
  # are its neighbors. The driver takes about 25 seconds.
  "3|bun tests/tla/drivers/drive-stops.mjs"
  # Part 4: PromptIntake, ImageStore, AgentRouting, and TenantIsolation.
  "4|bun tests/tla/drivers/drive-intake.mjs --walks 60 --seed 1"
  "4|bun tests/tla/drivers/drive-intake.mjs --walks 30 --seed 2 --durability world"
  "4|bun tests/tla/drivers/drive-images.mjs --walks 40 --seed 1"
  "4|bun tests/tla/drivers/drive-images.mjs --walks 20 --seed 2 --backend wasm"
  "4|bun tests/tla/drivers/drive-agents.mjs --walks 60 --seed 11"
  "4|bun tests/tla/drivers/drive-tenants.mjs --walks 60 --seed 11"
  # A retried prompt with the same message id (RetryOutcome): prompt intake, so it
  # sits with PromptIntake. Its unsure case waits 30 seconds for an end, so the
  # driver takes about 40 seconds.
  "4|bun tests/tla/drivers/drive-retry.mjs"
)

usage() {
  echo "usage: scripts/sdk-model-check.sh <1|2|3|4> | --list" >&2
  exit 2
}

[ "$#" -eq 1 ] || usage

if [ "$1" = "--list" ]; then
  for entry in "${parts[@]}"; do
    printf '%s\t%s\n' "${entry%%|*}" "${entry#*|}"
  done
  exit 0
fi

case "$1" in
  1 | 2 | 3 | 4) part="$1" ;;
  *) usage ;;
esac

: "${TLA2TOOLS_JAR:?set TLA2TOOLS_JAR to tla2tools.jar}"
export TLA2TOOLS_JAR

tests/tla/sdk/check.sh
for entry in "${parts[@]}"; do
  [ "${entry%%|*}" = "$part" ] || continue
  command="${entry#*|}"
  echo "== $command"
  # The entries are fixed words with no quotes or globs, so word splitting
  # gives the same arguments the CI step passed before the split.
  # shellcheck disable=SC2086
  $command
done
