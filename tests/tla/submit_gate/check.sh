#!/bin/sh
# Model-check SubmitGate, what Enter does while a prompt waits to start, and
# require each config's expected verdict.
#
# design.cfg must pass. The current-*.cfg configs show fx before the changes:
# current-local.cfg a local command held back by a waiting prompt,
# current-pending.cfg a second pending prompt from a command that sends one,
# current-drop.cfg a session change that drops a prompt the worker does not
# have yet with no notice, and current-prompt-kept.cfg an Enter on a prompt
# that does nothing while another waits. Each mutant-*.cfg plants one bug in
# the design that its rule must catch: the held prompts sent after the
# turn-start hold is let go, or before the pending prompt, are out of order;
# held prompts dropped on Ctrl+C are lost; a list with no cap passes it; a
# close that frees the waiting prompts with no notice drops them silently;
# a held prompt that takes the place of one whose sign-in the person
# cancelled asks for that sign-in again; and a session switch whose notice
# counts the agent's dropped prompts but not its hidden subagent's drops
# those silently. Three close mutants let the closed agent's worker begin its
# queued prompt before the close counts it: one only cancels the turn, one
# joins the subagents' threads before it stops the worker, and one cancels the
# turn and sets the stop in two steps. A fourth stops and joins its subagents one
# at a time, so a subagent's worker begins its queued prompt during an earlier
# subagent's join. A session switch mutant waits for the agent's turn to end
# without holding its subagents, so a subagent's worker begins its queued
# prompt during that wait, and a second never lets them go when the switch is
# cancelled, which breaks both NoHoldOutsideStop and, under FairSpec, the
# promise that a held prompt still starts (HeldPromptStarts).
# design-held-starts.cfg checks that promise under FairSpec. current-foreign-credential.cfg shows fx before the change
# queuing a prompt with the credential another agent's check chose while it
# was hidden. Three mutants send a prompt with such a credential: one never
# clears a passed check, one clears it only in a hidden tick and not at the
# switch, and one is fx before the clear-first fix, which also clears it only
# after the return of a prompt that waits for a hook check.
#
# SubmitRecord models the session log's record of each prompt the person
# sends, through the gate, the worker, and a crash (FXC-4084).
# record-design.cfg must pass. record-current.cfg is fx before the change: the
# gate's prompts have no record while they wait, so a crash loses them. Each
# record-mutant-*.cfg plants one bug: the worker records a handed-over prompt
# again, a Ctrl+C or a drop leaves its record open so a resume gives back a
# prompt that left, a Ctrl+C withdraws the promoted prompt's record, and a
# resume sends the prompts it gave back on its own. record-design-fresh starts
# in a session with no folder yet, whose workspace draft keeps the prompts sent
# before the first turn (FXC-2841); three more planted bugs clear that draft at
# Enter (fx before FXC-2841), keep it after the session has its folder, or keep
# a prompt a Ctrl+C took away. Every run ends once its prompts and crashes are
# used up, so these configs pass -deadlock.
#
# The E2E tests "/trace runs while a prompt waits for a skill refresh that mod
# pin locks hold back", "/new while a prompt waits for a skill refresh says
# the prompt was not sent", "a prompt sent while another waits for a skill
# refresh shows as queued and reaches the model after it", "a prompt that
# waits for a skill refresh reaches the model while another instance is on
# screen", "Ctrl+C on a prompt that waits for a skill refresh lets the prompt
# held behind it go", and "/close on an instance whose prompts wait for a skill
# refresh says on the instance left that they were not sent" in
# tests/e2e/mods.test.ts run the real binary through the adopted phase.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<CHECKS
SubmitGate design -
SubmitGate design-held-starts -
SubmitGate current-local LocalCommandRuns
SubmitGate current-pending OnePending
SubmitGate mutant-gate-skips-queued LocalCommandRuns
SubmitGate mutant-install-asserts OnePending
SubmitGate current-drop NoSilentDrop
SubmitGate mutant-drop-silently NoSilentDrop
SubmitGate current-prompt-kept PromptKept
SubmitGate mutant-flush-after-release InOrder
SubmitGate mutant-flush-before-finalize InOrder
SubmitGate mutant-drop-held-on-cancel PromptKept
SubmitGate mutant-no-cap HeldCapped
SubmitGate mutant-close-silently NoSilentDrop
SubmitGate mutant-promote-on-sign-in-cancel NoWaitOnCancelledSignIn
SubmitGate mutant-switch-misses-child-prompts NoSilentDrop
SubmitGate mutant-misses-queued-prompts NoSilentDrop
SubmitGate mutant-close-cancels-only NoSilentDrop
SubmitGate mutant-join-before-stop NoSilentDrop
SubmitGate mutant-cancel-then-stop NoSilentDrop
SubmitGate mutant-join-before-stop-all NoSilentDrop
SubmitGate mutant-switch-waits-before-hold NoSilentDrop
SubmitGate mutant-switch-never-releases NoHoldOutsideStop
SubmitGate mutant-switch-never-releases-starts temporal
SubmitGate current-foreign-credential NoForeignCredential
SubmitGate mutant-no-clear NoForeignCredential
SubmitGate mutant-clear-after-hook-return NoForeignCredential
SubmitGate mutant-clear-only-on-tick NoForeignCredential
SubmitGate mutant-configured-holds-on-screen NoForeignCredential
SubmitRecord record-design - -deadlock
SubmitRecord record-current KeptAcrossCrash -deadlock
SubmitRecord record-mutant-record-twice OneRecord -deadlock
SubmitRecord record-mutant-keep-on-cancel LeftNeverRestored -deadlock
SubmitRecord record-mutant-keep-on-drop LeftNeverRestored -deadlock
SubmitRecord record-mutant-withdraw-promoted KeptAcrossCrash -deadlock
SubmitRecord record-mutant-auto-send-restored NoAutoSend -deadlock
SubmitRecord record-design-fresh - -deadlock
SubmitRecord record-mutant-drop-draft-at-enter KeptAcrossCrash -deadlock
SubmitRecord record-mutant-keep-draft-after-folder DraftOnlyBeforeFolder -deadlock
SubmitRecord record-mutant-keep-draft-on-cancel LeftNeverRestored -deadlock
CHECKS
