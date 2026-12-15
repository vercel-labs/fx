#!/bin/sh
# Model-check who wrote each message of a session that receives Intercom
# messages from a linked peer (FXC-4541) with TLC, and require each config's
# expected verdict.
#
# design-b is the code and must pass: no reader, this fx or the last stable
# release, takes a peer's message for the user's words, saved as a turn's
# opener or as steering in a busy turn, after a compaction, a stop, and a
# reload (PeerNeverUser); the user's words stay the user's (UserStaysUser);
# this fx shows every peer message as the peer's, with the sender fx wrote
# (LabelSurvives); a peer record holds only the peer's explicit text
# (OnlyExplicit); and a launch never goes on with a turn a peer's message
# opened (ReplayStartsNoPeerWork).
#
#   current         fx today, the subagent message path         OnlyExplicit
#   current-label   the same, read as a subagent's message      LabelSurvives
#   design-a        a peer header of its own, which the last    PeerNeverUser
#                   stable release takes for the user's steering
#   design-a-rest   design a keeps every other rule             -
#
# Each witness-* shows that the state it names is reachable:
#
#   user-replay               a launch goes on with the person's  NoUserReplayWork
#                             stopped turn (D108)
#   steer-after-compaction    a busy peer message after a         NoPeerSteerAfterCompaction
#                             compaction
#
# Each mutant-* plants one defect in design b, and the rule it names must
# catch it:
#
#   decode-as-user     the author item peer reads as the user      PeerNeverUser
#   copy-typed         the record copies the sender's typing        OnlyExplicit
#   resume-peer-turn   a launch goes on with a stopped peer turn    ReplayStartsNoPeerWork
#   label-from-text    the sender comes from the peer's text        LabelSurvives
#   steer-envelope     a busy peer message joins as user steering   PeerNeverUser
#   compaction-bare    steering kept after a cut loses its frame    PeerNeverUser
#
# simulate-ideal (no stops or compactions) and simulate-nonideal run random
# walks; SIM_RUNS sets how many (default 20000).
#
# tests/tla/drivers/intercom/attribution.ts runs the built fx, and the last
# stable release when FX_TLA_OLD_BIN names it, along the model's behaviors.
#
# Needs Java 11+ and tla2tools.jar, as ../../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design-b mutant-copy-typed
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../../lib/tlc.sh
. ../../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
IntercomAttribution design-b -
IntercomAttribution current OnlyExplicit
IntercomAttribution current-label LabelSurvives
IntercomAttribution design-a PeerNeverUser
IntercomAttribution design-a-rest -
IntercomAttribution witness-user-replay NoUserReplayWork
IntercomAttribution witness-steer-after-compaction NoPeerSteerAfterCompaction
IntercomAttribution mutant-decode-as-user PeerNeverUser
IntercomAttribution mutant-copy-typed OnlyExplicit
IntercomAttribution mutant-resume-peer-turn ReplayStartsNoPeerWork
IntercomAttribution mutant-label-from-text LabelSurvives
IntercomAttribution mutant-steer-envelope PeerNeverUser
IntercomAttribution mutant-compaction-bare PeerNeverUser
IntercomAttribution simulate-ideal simulate $sim
IntercomAttribution simulate-nonideal simulate $sim
EOF
