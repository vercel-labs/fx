#!/bin/sh
# Model-check the Intercom models.
#
# IntercomSwitch.tla is experimental.intercom, the personal switch (FXC-4543).
# design-b (the code) and design-a must pass. current, fx before the switch,
# must break SetSavesTheWord. design-a-starts must break
# InvalidValueStillStarts: in design a, the rule of every other typed switch,
# a value of the wrong type refuses the launch; in design b fx ignores that
# value alone and starts with Intercom off. Each mutant-* plants one bug in
# design b and must fail the rule named in its verdict below.
# simulate-ideal (fx config and launches only) and simulate-nonideal (with
# hand edits) run random walks; SIM_RUNS sets how many (default 20000).
#
# tests/tla/drivers/intercom/switch.ts walks the built fx along the walk-*
# configs.
#
# IntercomDiscovery.tla is discovery before the first prompt (FXC-4547).
# discovery-design-b (the code: a record per chat beside a lock its process
# holds) must pass, alone, with a third process of each kind, with records a
# scan cannot read, and with three ids. discovery-current, fx before it, must
# break Complete: a chat that holds no turn is never found.
# discovery-design-a (a record per process) must break OneOwner, as a chat
# that moves between processes is offered by both for a moment, and passes
# every other rule (discovery-design-a-rest). Each discovery-mutant-* plants
# one bug in design b and must fail the rule named in its verdict below.
# tests/tla/drivers/intercom/discovery.ts walks the built fx and the real
# scan along the discovery-walk-* configs.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes. CI does not
# run this check.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
IntercomSwitch current SetSavesTheWord
IntercomSwitch design-b -
IntercomSwitch design-a -
IntercomSwitch design-a-starts InvalidValueStillStarts
IntercomSwitch mutant-workspace-entry LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-project LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-lenient-type LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-default-on LaunchReadsOnlyProfileTrue
IntercomSwitch mutant-live-read RunningKeepsLaunchValue
IntercomSwitch mutant-flip SetSavesTheWord
IntercomSwitch mutant-refused-write RefusedWritesNothing
IntercomSwitch mutant-drop-others OthersKept
IntercomSwitch simulate-ideal simulate $sim
IntercomSwitch simulate-nonideal simulate $sim
IntercomDiscovery discovery-current Complete
IntercomDiscovery discovery-design-b -
IntercomDiscovery discovery-design-b-off -
IntercomDiscovery discovery-design-b-headless -
IntercomDiscovery discovery-design-b-foreign -
IntercomDiscovery discovery-design-b-faults -
IntercomDiscovery discovery-design-b-ids -
IntercomDiscovery discovery-design-a OneOwner
IntercomDiscovery discovery-design-a-rest -
IntercomDiscovery discovery-mutant-pre-paint PaintFirst
IntercomDiscovery discovery-mutant-off-publishes SilentWhenIneligible
IntercomDiscovery discovery-mutant-headless-publishes SilentWhenIneligible
IntercomDiscovery discovery-mutant-no-lock-check NoDeadListed
IntercomDiscovery discovery-mutant-list-self OnlyEligible
IntercomDiscovery discovery-mutant-foreign-listed OnlyEligible
IntercomDiscovery discovery-mutant-loss-is-closure ClosedMeansClosed
IntercomDiscovery discovery-mutant-rewrite-gap OpenRecordStays
IntercomDiscovery discovery-mutant-no-cleanup StaleCleaned
IntercomDiscovery discovery-mutant-no-lock Complete
IntercomDiscovery discovery-mutant-keep-old ListedIsOpen
IntercomDiscovery discovery-mutant-save-on-paint NoSaveByDiscovery
IntercomDiscovery discovery-mutant-foreign-removed ScanRemovesOnlyDead
IntercomDiscovery discovery-simulate-ideal simulate $sim
IntercomDiscovery discovery-simulate-nonideal simulate $sim
IntercomDiscovery discovery-simulate-foreign simulate $sim
EOF
