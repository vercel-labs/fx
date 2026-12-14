#!/bin/sh
# Model-check the control-file guard with TLC and require each config's
# verdict: ControlGuard.tla (one fx run), RecordWriter.tla (several runs
# sharing the record), and AskLiveRun.tla (a start that asks a live run).
# Each header names the code it follows.
#
# design.cfg is the guard as the code builds it and must pass every rule.
# current-today.cfg is fx with no guard and must break NoAgentGrantHonored.
# Each mutant-*.cfg plants one defect, or leaves out one rule the code has,
# and the rule it names must catch it:
#
#   load-only                  no check after a tool step                NarrowingTakesEffect
#   skip-terminal-input        terminal input is not an agent step       NoAgentGuardOff
#   headless-honors            fx ask accepts a change it did not see    NoAgentGrantHonored
#   hint-grants                another run's accept counts (a hint)      NoAgentGrantHonored
#   no-lock                    a put-back does not re-read under the lock  PersonChangeNeverLost
#   restore-tree               a mod store tree is "restored" and loaded NoAgentGrantHonored
#   no-held-copy               a put-back keeps no held copy             PersonChangeNeverLost
#   no-rename                  a put-back rewrites the file in place     NoTornFile
#   stop-no-compare            stop marks a clean exit while a file or
#                              store tree differs                        NoAgentGrantHonored
#   no-reap-check              no check when the last agent child ends   NarrowingTakesEffect
#   no-step-counter            a check in the middle of a step is not
#                              agent_active                              NoAgentGuardOff
#   unclean-narrowing-accepted after an unclean exit a differing item
#                              that narrows the record's version is
#                              accepted unasked, the rule of a record
#                              that kept the files' contents (it keeps
#                              fingerprints now), so an agent's guard
#                              removal that outlived fx is taken         NoAgentGuardOff
#   link-step-retakes-tree     a person's step on the mod links takes
#                              the store trees as they are now           NoAgentGrantHonored
#   accept-rereads             the take of a person's step accepts the
#                              disk as it is then, so an agent's write
#                              right after the step is accepted          NoAgentGrantHonored
#                              (its config checks only NoAgentGrantHonored:
#                              the person's bytes are lost first,
#                              PersonChangeNeverLost, and the agent's grant
#                              loads one step later)
#   mod-verify-before-read-only a mod's tree digest is checked only
#                              before its loader reads the tree          NoAgentGrantHonored
#   putback-rereads            the put-back takes its read after the
#                              write as the accepted state, so a write
#                              in between is accepted                    NoAgentGrantHonored
#                              (its config checks only NoAgentGrantHonored:
#                              it also turns a guard off, NoAgentGuardOff)
#   startup-reads-first        the startup reads the permission mode,
#                              MCP servers and hooks from the disk before
#                              control_files.start takes its first look,
#                              so an agent's write before an unclean
#                              exit is applied unasked                   NoAgentGrantHonored
#   no-reapply                 a guard decision (a keep, a narrowing
#                              taken) does not derive the applied value
#                              again (guardControlFiles, reapplyOf)      AppliedNeverWider
#   guard-removal-as-narrowing a narrowing that removes a guard is taken
#                              like any narrowing in the agent's window,
#                              by the full check and the load check      NoAgentGuardOff
#   record-is-authority        the agent overwrites accepted.json, and
#                              the uncertain start serves the record's
#                              version, not fx's own state with no grant NoAgentGrantHonored
#   uncertain-loads-hook       the uncertain start (after an unclean
#                              exit, folder trust differs from the
#                              record and is not accepted) serves the
#                              disk, so its hooks load                   NoAgentGrantHonored
#   not-now-writes-meet        "Not now" puts back the state fx serves,
#                              which has no hooks                        NeverWritesMeet
#   uncertain-no-action-hold   the uncertain start serves no hooks but
#                              holds no action                           HooksWithheldHoldsActions
#   keep-lifts-before-hooks-load the person's keep ends the start's hold
#                              before the surface loaded the kept hooks  KeptHooksGuardActions
#   person-step-accepts-undecided a person's step on an item the
#                              uncertain start left undecided reads the
#                              held disk, writes it merged, and is
#                              accepted whole                            NoAgentGrantHonored
#
# design-record-forge lets the agent's shell, its child, or an escaped
# process overwrite accepted.json with a grant, while its file writes to
# folder trust only narrow; it must pass every rule.
#
# gap-escape-after-exit lets an escaped process write while no fx runs: the
# gap that only an OS sandbox closes. gap-load-reads-after-check drops the
# read-checked rule: a loader reads the files after checkBeforeLoad and
# mayLoad, instead of the guard's accepted state, so a write between them is
# loaded. gap-record-forged lets the agent write any value into accepted.json
# and widen the file too: a record it makes equal to the disk before an
# unclean exit looks accepted. All three must break NoAgentGrantHonored.
# simulate-ideal (no crash, no escaped process) and simulate-nonideal run
# random behaviors with bigger bounds; SIM_RUNS sets how many (default 20000).
#
# writer-design.cfg is the record's writer claim as the code builds it and
# must pass; writer-liveness.cfg checks that a dead writer's claim passes on
# (WriterTakesOver). Each writer-mutant-* config plants one defect, or leaves
# out one rule the code has:
#
#   no-peer-asks      a start while another run lives is a clean window   NoAgentGrantHonored
#   secondary-writes  a run that started while another lived may take
#                     the claim and write accepted.json                   NoAgentGrantHonored
#   no-peer-rules     both rules left out                                 NoAgentGrantHonored
#   no-claim-check    a younger run writes with no claim check            RecordOnlyFromWriter
#   pid-only          liveness by pid alone: a reused pid keeps a dead
#                     run's marker alive                                  NoAgentGrantHonored
#   no-lock           no writer.lock at start or at the claim             OneWriter
#
# AskLiveRun.tla is how a starting run learns what a live run of its profile
# accepted: from the OS process table and the live run's socket, never a file.
# ask-design.cfg must pass. ask-gap-writer-killed checks the stricter rule that
# holds even after the oldest run died, and must break NoForgedGrant: the gap
# of a killed writer. Each ask-mutant-* config plants one defect:
#
#   b-reads-record     a run with an older live run reads accepted.json       NoForgedGrantWhileWriterLives
#   b-trusts-any-peer  the kernel's peer pid is not checked                   NoForgedGrantWhileWriterLives
#   peer-by-marker     runs are found from markers, so a run with no marker
#                      yet is missed (F-2)                                    NoForgedGrantWhileWriterLives
#   asks-youngest      the youngest older run is asked, which the agent can
#                      start                                                  NoForgedGrantWhileWriterLives
#   unsure-uses-disk   a start that could not ask uses the disk               NoForgedGrantWhileWriterLives
#   no-start-recheck   the chosen run's start time is not checked again after
#                      the answer, so a pid that died and came back counts    AnswerFromChosenRun
#   dead-peer-reads-record  the run B listed dies before its answer, and B
#                      takes that as no live run and reads accepted.json      NoRecordAfterListing
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design writer-design
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<VERDICTS
ControlGuard design -
ControlGuard current-today NoAgentGrantHonored
ControlGuard mutant-load-only NarrowingTakesEffect
ControlGuard mutant-skip-terminal-input NoAgentGuardOff
ControlGuard mutant-headless-honors NoAgentGrantHonored
ControlGuard mutant-hint-grants NoAgentGrantHonored
ControlGuard mutant-no-lock PersonChangeNeverLost
ControlGuard mutant-restore-tree NoAgentGrantHonored
ControlGuard mutant-no-held-copy PersonChangeNeverLost
ControlGuard mutant-no-rename NoTornFile
ControlGuard mutant-stop-no-compare NoAgentGrantHonored
ControlGuard mutant-no-reap-check NarrowingTakesEffect
ControlGuard mutant-no-step-counter NoAgentGuardOff
ControlGuard mutant-unclean-narrowing-accepted NoAgentGuardOff
ControlGuard mutant-link-step-retakes-tree NoAgentGrantHonored
ControlGuard mutant-accept-rereads NoAgentGrantHonored
ControlGuard mutant-mod-verify-before-read-only NoAgentGrantHonored
ControlGuard mutant-putback-rereads NoAgentGrantHonored
ControlGuard mutant-startup-reads-first NoAgentGrantHonored
ControlGuard mutant-no-reapply AppliedNeverWider
ControlGuard mutant-guard-removal-as-narrowing NoAgentGuardOff
ControlGuard design-record-forge -
ControlGuard mutant-record-is-authority NoAgentGrantHonored
ControlGuard mutant-uncertain-loads-hook NoAgentGrantHonored
ControlGuard mutant-not-now-writes-meet NeverWritesMeet
ControlGuard mutant-uncertain-no-action-hold HooksWithheldHoldsActions
ControlGuard mutant-keep-lifts-before-hooks-load KeptHooksGuardActions
ControlGuard mutant-person-step-accepts-undecided NoAgentGrantHonored
ControlGuard gap-escape-after-exit NoAgentGrantHonored
ControlGuard gap-record-forged NoAgentGrantHonored
ControlGuard gap-load-reads-after-check NoAgentGrantHonored
ControlGuard simulate-ideal simulate $sim
ControlGuard simulate-nonideal simulate $sim
RecordWriter writer-design -
RecordWriter writer-liveness -
RecordWriter writer-mutant-no-peer-asks NoAgentGrantHonored
RecordWriter writer-mutant-secondary-writes NoAgentGrantHonored
RecordWriter writer-mutant-no-peer-rules NoAgentGrantHonored
RecordWriter writer-mutant-no-claim-check RecordOnlyFromWriter
RecordWriter writer-mutant-pid-only NoAgentGrantHonored
RecordWriter writer-mutant-no-lock OneWriter
AskLiveRun ask-design -
AskLiveRun ask-gap-writer-killed NoForgedGrant
AskLiveRun ask-mutant-b-reads-record NoForgedGrantWhileWriterLives
AskLiveRun ask-mutant-b-trusts-any-peer NoForgedGrantWhileWriterLives
AskLiveRun ask-mutant-peer-by-marker NoForgedGrantWhileWriterLives
AskLiveRun ask-mutant-asks-youngest NoForgedGrantWhileWriterLives
AskLiveRun ask-mutant-unsure-uses-disk NoForgedGrantWhileWriterLives
AskLiveRun ask-mutant-no-start-recheck AnswerFromChosenRun
AskLiveRun ask-mutant-dead-peer-reads-record NoRecordAfterListing
VERDICTS
