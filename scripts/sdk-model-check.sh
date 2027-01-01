#!/usr/bin/env bash
# Model-checks the libfx durable-session models and drives libfx along their
# state graphs, either in four parts (each running tests/tla/sdk/check.sh
# first) or in ten balanced driver shards (reusing graphs that check.sh wrote).
#
#   scripts/sdk-model-check.sh <part>          part is 1, 2, 3, or 4
#   scripts/sdk-model-check.sh --shard <n>     shard is 1..10 (requires graphs)
#   scripts/sdk-model-check.sh --list          prints "<part><tab><command>" lines
#   scripts/sdk-model-check.sh --list-shards   prints "<shard><tab><command>" lines
#
# Each entry is "<part>|<shard>|<command>". The four parts hold about the same
# time of driver runs for nightly.yml; the ten shards hold 4 to 5 minutes each for
# pr.yml, measured on CI. Needs TLA2TOOLS_JAR, Java, Bun, and the SDK build in
# zig-out.
set -euo pipefail

entries=(
  # Part 1: DurableSteer and UiStreamOrder.
  "1|7|bun tests/tla/drivers/drive-steer.mjs ideal --walks 20 --seed 2"
  "1|7|bun tests/tla/drivers/drive-steer.mjs faults --walks 20 --seed 4"
  "1|8|bun tests/tla/drivers/drive-steer.mjs faults --walks 10 --seed 4 --hooks"
  "1|5|bun tests/tla/drivers/drive-steer.mjs faults --walks 10 --seed 6 --backend wasm"
  "1|8|bun tests/tla/drivers/drive-steer.mjs faults --walks 8 --seed 8 --stream-lag 400"
  "1|3|bun tests/tla/drivers/sdk/ui-order.ts"
  "1|3|bun tests/tla/drivers/sdk/ui-order.ts --fuzz 20 --seed 3"
  # Part 2: the send and lookup graphs.
  "2|5|bun tests/tla/drivers/drive.mjs send --walks 40"
  "2|8|bun tests/tla/drivers/drive.mjs send --walks 20 --seed 3 --hooks"
  "2|2|bun tests/tla/drivers/drive.mjs lookup --walks 40 --seed 7"
  "2|6|bun tests/tla/drivers/drive.mjs send --walks 20 --seed 3 --durability world"
  "2|6|bun tests/tla/drivers/drive.mjs lookup --walks 20 --seed 9 --durability world"
  # Part 3: the write, cutoff, hand-off, leased, and queue graphs.
  "3|9|bun tests/tla/drivers/drive.mjs write --walks 20 --seed 4"
  "3|10|bun tests/tla/drivers/drive.mjs cutoff --walks 20 --seed 5"
  "3|10|bun tests/tla/drivers/drive.mjs cutoff --walks 1 --seed 5 --release-lag 5200"
  "3|10|bun tests/tla/drivers/drive.mjs cutoff --walks 1 --seed 5 --record-lag 6500"
  "3|9|bun tests/tla/drivers/drive.mjs handoff --walks 25 --seed 7"
  "3|1|bun tests/tla/drivers/drive.mjs leased --walks 40 --seed 12"
  "3|4|bun tests/tla/drivers/drive.mjs leased --walks 20 --seed 12 --lease-lag 150"
  "3|4|bun tests/tla/drivers/drive.mjs leased --walks 5 --seed 12 --lease-lag 230"
  "3|3|bun tests/tla/drivers/drive.mjs queue --walks 40 --seed 4"
  # Part 4: PromptIntake, ImageStore, AgentRouting, TenantIsolation, and IdRetention.
  "4|10|bun tests/tla/drivers/drive-intake.mjs --walks 60 --seed 1"
  "4|10|bun tests/tla/drivers/drive-intake.mjs --walks 30 --seed 2 --durability world"
  "4|10|bun tests/tla/drivers/drive-images.mjs --walks 40 --seed 1"
  "4|7|bun tests/tla/drivers/drive-images.mjs --walks 20 --seed 2 --backend wasm"
  "4|7|bun tests/tla/drivers/drive-agents.mjs --walks 60 --seed 11"
  "4|7|bun tests/tla/drivers/drive-tenants.mjs --walks 60 --seed 11"
  "4|7|bun tests/tla/drivers/sdk/id-retention.ts --walks 400 --seed 1"
  "4|7|bun tests/tla/drivers/sdk/id-retention.ts --self-check"
)

usage() {
  echo "usage: scripts/sdk-model-check.sh <1|2|3|4> | --shard <1..10> | --list | --list-shards" >&2
  exit 2
}

mode=""
selected=""

case "$#" in
  1)
    case "$1" in
      --list | --list-shards) mode="$1" ;;
      1 | 2 | 3 | 4)
        mode="part"
        selected="$1"
        ;;
      *) usage ;;
    esac
    ;;
  2)
    [ "$1" = "--shard" ] || usage
    case "$2" in
      1 | 2 | 3 | 4 | 5 | 6 | 7 | 8 | 9 | 10)
        mode="shard"
        selected="$2"
        ;;
      *) usage ;;
    esac
    ;;
  *) usage ;;
esac

if [ "$mode" = "--list" ]; then
  for entry in "${entries[@]}"; do
    part="${entry%%|*}"
    rest="${entry#*|}"
    command="${rest#*|}"
    printf '%s\t%s\n' "$part" "$command"
  done
  exit 0
fi

if [ "$mode" = "--list-shards" ]; then
  for entry in "${entries[@]}"; do
    rest="${entry#*|}"
    shard="${rest%%|*}"
    command="${rest#*|}"
    printf '%s\t%s\n' "$shard" "$command"
  done
  exit 0
fi

: "${TLA2TOOLS_JAR:?set TLA2TOOLS_JAR to tla2tools.jar}"
export TLA2TOOLS_JAR

if [ "$mode" = "part" ]; then
  tests/tla/sdk/check.sh
else
  if [ ! -f tests/tla/sdk/graphs/send.dot ]; then
    echo "error: tests/tla/sdk/graphs/send.dot is missing; run tests/tla/sdk/check.sh or download sdk-model-graphs first" >&2
    exit 1
  fi
fi

for entry in "${entries[@]}"; do
  part="${entry%%|*}"
  rest="${entry#*|}"
  shard="${rest%%|*}"
  command="${rest#*|}"
  if [ "$mode" = "part" ]; then
    [ "$part" = "$selected" ] || continue
  else
    [ "$shard" = "$selected" ] || continue
  fi
  echo "== $command"
  # The entries are fixed words with no quotes or globs, so word splitting
  # gives the same arguments the CI step passed before the split.
  # shellcheck disable=SC2086
  $command
done
