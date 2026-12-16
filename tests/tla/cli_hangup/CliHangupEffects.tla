-------------------------- MODULE CliHangupEffects --------------------------
(***************************************************************************)
(* What a CLI command does after its terminal hung up: whether it still    *)
(* changes anything. `CliHangup.tla` checks how the command ends (exit 129 *)
(* with no message); this spec checks what it does before it ends.         *)
(*                                                                         *)
(* The command is an `fx mod` verb that changes mods                       *)
(* (`src/core/mods/verbs.zig`): `add --yes`, `update [NAME] --yes`, `rm`,  *)
(* `off`, or `on`, for one mod or, for `update`, a batch. Each mod is one  *)
(* effect: `commitInstall`, `commitUpdate`, or the remove or switch. A mod *)
(* whose change shows a preview ("confirm": every `add`, and an update     *)
(* that needs a confirmation) writes it to stderr first; one that does not *)
(* ("plain": a version-only update, `rm`, `off`, `on`) writes nothing      *)
(* before its effect. After the effect the result line goes to stdout.     *)
(* stdout and stderr are each the terminal, a file, or a closed            *)
(* descriptor, and the terminal can hang up at any step. Sign-in and the   *)
(* MCP verbs make design-a's check before a request, a browser, or a port; *)
(* this spec models the mod verbs, whose check differed.                   *)
(*                                                                         *)
(* fx learns of a hang-up in two ways:                                     *)
(*   - passively: a write to the terminal failed with a hang-up            *)
(*     (`Context.errHungUp`, `DepsWriter.hungUpProbe`);                    *)
(*   - actively: a poll of the descriptor shows the hang-up at once        *)
(*     (`terminal_hangup.terminalHungUp`, as                               *)
(*     `login_flow.failIfTerminalHungUp` does before a sign-in's first     *)
(*     request). A closed descriptor, a pipe, a file, or /dev/null never   *)
(*     counts.                                                             *)
(*                                                                         *)
(*   - `current`: a passive check before each effect.                      *)
(*   - `design-a`: an active check of stdout and stderr before each        *)
(*     effect. The code also checks before a preview, so a terminal that   *)
(*     hung up gets none; this spec does not model what is written.        *)
(*   - `design-b`: a status line written and flushed to stderr before each *)
(*     effect, then a passive check.                                       *)
(*                                                                         *)
(* A hang-up between the check and the effect is a race no check can      *)
(* close: that effect runs, and the next write or check ends the command.  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Design,   \* "current" | "design-a" | "design-b"
          Mutant,   \* "none" | "skip_plain" | "stdout_only" | "stderr_only" | "closed_counts"
          Class,    \* "all" | "ideal" | "nonideal"
          MaxMods   \* the largest batch

Kinds == {"confirm", "plain"}
Streams == {"term", "file", "closed"}

VARIABLES term,        \* "open" | "gone": the terminal
          startTerm,   \* the terminal when the command started; never changes
          out, err,    \* where stdout and stderr go
          n,           \* the mods in this batch
          kinds,       \* each mod's kind
          i,           \* the mod being handled
          pc,          \* "write" | "check" | "effect" | "result" | "exit" | "done"
          failedHup,   \* a write to the terminal failed with a hang-up
          goneAtCheck, \* the terminal fx writes to was gone at the last check
          stopped,     \* a check ended the command
          effects,     \* effects that ran
          badEffects,  \* effects that ran after a check while the terminal was gone
          skippedOpen, \* a check ended the command while no terminal of it was gone
          exitCode     \* "none" | "0" | "129"

vars == <<term, startTerm, out, err, n, kinds, i, pc, failedHup, goneAtCheck, stopped,
          effects, badEffects, skippedOpen, exitCode>>

TypeOK ==
  /\ term \in {"open", "gone"} /\ startTerm \in {"open", "gone"}
  /\ out \in Streams /\ err \in Streams
  /\ n \in 1..MaxMods
  /\ kinds \in [1..MaxMods -> Kinds]
  /\ i \in 1..MaxMods
  /\ pc \in {"write", "check", "effect", "result", "exit", "done"}
  /\ failedHup \in BOOLEAN /\ goneAtCheck \in BOOLEAN /\ stopped \in BOOLEAN
  /\ effects \in 0..MaxMods /\ badEffects \in 0..MaxMods
  /\ skippedOpen \in BOOLEAN
  /\ exitCode \in {"none", "0", "129"}

Init ==
  /\ term \in {"open", "gone"}   \* "gone": the terminal hung up before the command
  /\ startTerm = term
  /\ IF Class = "ideal"
       THEN out = "term" /\ err = "term"
       ELSE out \in Streams /\ err \in Streams
  /\ n \in 1..MaxMods
  /\ kinds \in [1..MaxMods -> Kinds]
  /\ i = 1
  /\ pc = "write"
  /\ failedHup = FALSE /\ goneAtCheck = FALSE /\ stopped = FALSE
  /\ effects = 0 /\ badEffects = 0
  /\ skippedOpen = FALSE
  /\ exitCode = "none"

Running == pc /= "done"

(* A write to stream `s` fails with a hang-up when `s` is the terminal and it is gone. *)
AfterWrite(s) == failedHup' = (failedHup \/ (s = "term" /\ term = "gone"))

(* Whether stream `s` is a terminal that hung up, as the active poll sees it. *)
PolledGone(s) ==
  \/ s = "term" /\ term = "gone"
  \/ Mutant = "closed_counts" /\ s = "closed"

ActiveGone ==
  CASE Mutant = "stdout_only" -> PolledGone(out)
    [] Mutant = "stderr_only" -> PolledGone(err)
    [] OTHER -> PolledGone(out) \/ PolledGone(err)

(* Whether the check before mod `i`'s effect ends the command. *)
CheckStops ==
  IF Design = "design-a" /\ ~(Mutant = "skip_plain" /\ kinds[i] = "plain")
    THEN failedHup \/ ActiveGone
    ELSE failedHup

TerminalHangUp ==
  /\ Running
  /\ term = "open"
  /\ term' = "gone"
  /\ UNCHANGED <<startTerm, out, err, n, kinds, i, pc, failedHup, goneAtCheck, stopped,
                 effects, badEffects, skippedOpen, exitCode>>

(* What mod `i` writes before its check: a confirming mod's preview, and in *)
(* `design-b` a status line for every mod, both to stderr.                  *)
WriteBefore ==
  /\ pc = "write"
  /\ IF kinds[i] = "confirm" \/ Design = "design-b"
       THEN AfterWrite(err)
       ELSE UNCHANGED failedHup
  /\ pc' = "check"
  /\ UNCHANGED <<startTerm, term, out, err, n, kinds, i, goneAtCheck, stopped, effects,
                 badEffects, skippedOpen, exitCode>>

Check ==
  /\ pc = "check"
  /\ LET gone == term = "gone" /\ (out = "term" \/ err = "term")
     IN /\ goneAtCheck' = gone
        /\ IF CheckStops
             THEN /\ stopped' = TRUE
                  /\ skippedOpen' = (skippedOpen \/ ~gone)
                  /\ pc' = "exit"
             ELSE /\ UNCHANGED <<stopped, skippedOpen>>
                  /\ pc' = "effect"
  /\ UNCHANGED <<startTerm, term, out, err, n, kinds, i, failedHup, effects, badEffects, exitCode>>

Effect ==
  /\ pc = "effect"
  /\ effects' = effects + 1
  /\ badEffects' = badEffects + (IF goneAtCheck THEN 1 ELSE 0)
  /\ pc' = "result"
  /\ UNCHANGED <<startTerm, term, out, err, n, kinds, i, failedHup, goneAtCheck, stopped,
                 skippedOpen, exitCode>>

Result ==
  /\ pc = "result"
  /\ AfterWrite(out)
  /\ IF i < n
       THEN i' = i + 1 /\ pc' = "write"
       ELSE UNCHANGED i /\ pc' = "exit"
  /\ UNCHANGED <<startTerm, term, out, err, n, kinds, goneAtCheck, stopped, effects,
                 badEffects, skippedOpen, exitCode>>

Exit ==
  /\ pc = "exit"
  /\ exitCode' = IF stopped \/ failedHup THEN "129" ELSE "0"
  /\ pc' = "done"
  /\ UNCHANGED <<startTerm, term, out, err, n, kinds, i, failedHup, goneAtCheck, stopped,
                 effects, badEffects, skippedOpen>>

Finished == pc = "done"

Next ==
  \/ TerminalHangUp
  \/ WriteBefore
  \/ Check
  \/ Effect
  \/ Result
  \/ Exit
  \/ (Finished /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars

FairSpec ==
  /\ Spec
  /\ WF_vars(WriteBefore) /\ WF_vars(Check) /\ WF_vars(Effect)
  /\ WF_vars(Result) /\ WF_vars(Exit)

(* An effect never runs when the terminal fx writes to had hung up before   *)
(* the check before it.                                                    *)
NoEffectAfterGone == badEffects = 0

(* A closed or redirected stream never ends the command: a check stops it  *)
(* only when a terminal it writes to hung up.                              *)
ClosedIsNotGone == ~skippedOpen

(* A command that a check ended, or whose write found the hang-up, exits 129. *)
StoppedIsQuiet ==
  (Finished /\ (stopped \/ failedHup)) => exitCode = "129"

Termination == <>Finished
=============================================================================
