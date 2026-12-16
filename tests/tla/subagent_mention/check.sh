#!/bin/sh
# Model-check SubagentMention, the proposed @ list mentions of existing
# subagents in the composer's @ list, and require each config's verdict.
# Design B is landed (src/core/agent_mentions/); its driver is
# ../drivers/subagent_mention/walk.ts.
#
# design-a.cfg (a binding that rides with the prompt like a skill binding) and
# design-b.cfg (a reference resolved at turn start and at the steering join)
# must pass. current-name.cfg is fx today, where a typed name finds whoever holds
# it, and must break StableIdentity. design-a-steer.cfg shows design A holding
# a mentioned prompt back from a running turn. Each mutant-*.cfg plants one
# bug in design B that its rule must catch; mutant-restore-unbinds.cfg restores
# a prompt after a crash as plain text, which then finds whoever holds the name. The simulate-*.cfg configs run
# random behaviors without and with closes; SIM_RUNS sets how many.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<CHECKS
SubagentMention current-name StableIdentity
SubagentMention design-a -
SubagentMention design-b -
SubagentMention design-b-chart -
SubagentMention design-a-steer MentionKeepsSteering
SubagentMention mutant-resolve-at-submit HonestStatus
SubagentMention mutant-bind-by-name StableIdentity
SubagentMention mutant-resend DeliveredOnce
SubagentMention mutant-paste-binds OnlyPickerBinds
SubagentMention mutant-select-messages NoSideEffect
SubagentMention mutant-drop-unavailable TextPreserved
SubagentMention mutant-restore-unbinds StableIdentity
SubagentMention simulate-ideal simulate $sim
SubagentMention simulate-nonideal simulate $sim
SubagentMention simulate-ideal-a simulate $sim
SubagentMention simulate-nonideal-a simulate $sim
CHECKS
