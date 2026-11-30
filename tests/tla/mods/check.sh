#!/bin/sh
# Model-check the mod store (src/core/mods/) with TLC and require each
# config's expected verdict.
#
# ModStore.tla: `fx mod add`, `update`, `disable`, `enable` and `remove` at
# once with a running fx loading the mod, and an installer that crashes at any
# step. mods-current.cfg reuses today's skills install transaction, whose
# update leaves a moment with no mod (LoadsSeeCommitted). mods-design-a.cfg
# (a manifest index) and mods-design-b.cfg (versioned folders behind a
# symlink) must pass. Each mods-mutant-*.cfg plants one defect, and the rule it
# names must catch it. The simulate configs make random runs of design b.
#
# ModUse.tla: a running fx that loads, uses and reloads a mod while other fx
# processes update or remove it and cleanup deletes old versions. The
# mods-use-link configs read through the link, as PR 2's loaders do, and must
# fail; mods-use-pin (a shared lock on each version in use) must pass, and each
# mods-use-mutant-*.cfg must be caught by its rule.
#
# ModServe.tla: the MCP servers a running fx starts from a mod, one copy per
# fx, while other fx processes change the mod. mods-serve must pass;
# mods-serve-crash-window shows that a server fx's helper stops after a crash
# can lose its files, which the design accepts; each mods-serve-mutant-*.cfg
# must be caught by its rule.
#
# ModCleanup.tla: the store cleanup jobs that an owner starts when it releases
# mod versions (mods.mod_pins.CleanupGroup). mods-cleanup-group must pass: the
# owner waits for its jobs before it frees its memory. mods-cleanup-today (a
# detached job) and mods-cleanup-mutant-no-await (the owner frees without
# waiting) must each violate NoUseAfterFree.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh mods-design-b mods-mutant-b-no-lock
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ModStore mods-current LoadsSeeCommitted
ModStore mods-design-a -
ModStore mods-design-b -
ModStore mods-mutant-a-no-lock LoadsSeeCommitted
ModStore mods-mutant-b-no-lock LoadsSeeCommitted
ModStore mods-mutant-b-gc-live LoadsSeeCommitted
ModStore mods-mutant-b-add-replaces OneAddWins
ModStore mods-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ModStore mods-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
ModUse mods-use-link-files UseFindsFiles
ModUse mods-use-link-coherent UseIsCoherent
ModUse mods-use-pin -
ModUse mods-use-pin-deep -
ModUse mods-use-mutant-cleanup-ignores-pins UseFindsFiles
ModUse mods-use-mutant-no-check UseFindsFiles
ModUse mods-use-mutant-keeps-old-pin temporal
ModUse mods-use-mutant-no-reload temporal
ModServe mods-serve -
ModServe mods-serve-current temporal
ModServe mods-serve-crash-window DyingFindsFiles
ModServe mods-serve-mutant-no-collect-on-remove temporal
ModServe mods-serve-mutant-no-orphan-sweep temporal
ModServe mods-serve-mutant-release-on-reload ServersFindFiles
ModServe mods-serve-mutant-release-on-first-exit ServersFindFiles
ModServe mods-serve-mutant-outlives-reader ServersFindFiles
ModServe mods-serve-mutant-no-restart temporal
ModServe mods-serve-mutant-unpinned-fallback ServersPinned
ModCleanup mods-cleanup-group -
ModCleanup mods-cleanup-today NoUseAfterFree
ModCleanup mods-cleanup-mutant-no-await NoUseAfterFree
VERDICTS
