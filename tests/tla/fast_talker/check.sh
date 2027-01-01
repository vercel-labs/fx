#!/bin/sh
# Model-check the Fast Talker settings of live steering v2
# (src/core/config/fast_talker.zig, experiments.zig, config_runtime.zig) with
# TLC, and require each config's expected verdict.
#
# FastTalkerRoute.tla: which model and effort one steer uses.
# route-design.cfg must pass. Each route-mutant-*.cfg plants one defect, and
# the rule it names must catch it:
#
#   inherit-main         the default effort copies the main one  NeverInheritsMain
#   first-listed         the default is the first listed level   LowestByDefault
#   unranked-first       an unranked model gets its first level  NoUnrankedGuess
#   effort-before-model  the main model's levels pick the effort EffortOfTalkerModel
#   auto-as-lowest       auto sends the lowest level             AutoOmits
#   unsupported-silent   an unlisted level falls back silently   UnsupportedWarns
#   bad-model-uses-main  an invalid entry model runs the main one ModelFirst
#   wait-for-catalog     a steer waits for the catalog           NoCatalogWait
#
# FastTalkerSettings.tla: where the switch and the entries come from, and
# when they take effect. settings-design.cfg must pass, settings-current.cfg
# (fx before live steering) must break HonorsSwitch, and each
# settings-mutant-*.cfg must break the rule it names:
#
#   hot-reload           an edit applies without a launch        ProfileOnlyAtLaunch
#   workspace-wins       a workspace entry wins                  ProfileOnlyAtLaunch
#   project-switch       .fx.json turns the switch on            ProfileOnlyAtLaunch
#   save-drops-talker    a save drops fast_talker                SaveKeeps
#   save-drops-switch    a save drops the switch                 SaveKeeps
#   talker-sets-main     the main request takes the Talker effort MainOwnEffort
#   other-provider       another provider's entry is used        ActiveProviderEntry
#   wait-for-catalog     a steer waits for the catalog           NoCatalogWait
#
# simulate-ideal.cfg and simulate-nonideal.cfg check 20,000 random behaviors
# of up to 20 steps past the exhaustive bounds, without and with faults.
#
# bun tests/tla/drivers/fast_talker/driver.ts walks the real code along both
# models.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh route-design settings-mutant-hot-reload
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
FastTalkerRoute route-design -
FastTalkerRoute route-mutant-inherit-main NeverInheritsMain
FastTalkerRoute route-mutant-first-listed LowestByDefault
FastTalkerRoute route-mutant-unranked-first NoUnrankedGuess
FastTalkerRoute route-mutant-effort-before-model EffortOfTalkerModel
FastTalkerRoute route-mutant-auto-as-lowest AutoOmits
FastTalkerRoute route-mutant-unsupported-silent UnsupportedWarns
FastTalkerRoute route-mutant-bad-model-uses-main ModelFirst
FastTalkerRoute route-mutant-wait-for-catalog NoCatalogWait
FastTalkerSettings settings-design -
FastTalkerSettings settings-current HonorsSwitch
FastTalkerSettings settings-mutant-hot-reload ProfileOnlyAtLaunch
FastTalkerSettings settings-mutant-workspace-wins ProfileOnlyAtLaunch
FastTalkerSettings settings-mutant-project-switch ProfileOnlyAtLaunch
FastTalkerSettings settings-mutant-save-drops-talker SaveKeeps
FastTalkerSettings settings-mutant-save-drops-switch SaveKeeps
FastTalkerSettings settings-mutant-talker-sets-main MainOwnEffort
FastTalkerSettings settings-mutant-other-provider ActiveProviderEntry
FastTalkerSettings settings-mutant-wait-for-catalog NoCatalogWait
FastTalkerSettings simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
FastTalkerSettings simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
VERDICTS
