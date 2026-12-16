---------------------------- MODULE FailureStreak ----------------------------
(***************************************************************************)
(* The repeated shell failure guard of one agent turn: ShellExecution-     *)
(* FailureRetryState in src/core/agent/runtime/tool_admission.zig, driven  *)
(* once per model step by processQueuedPromptLoop in                      *)
(* src/core/agent/runtime/orchestrator.zig.                                *)
(*                                                                         *)
(* In each step the model runs some shell commands and may write or edit a *)
(* file. A command can be written in more than one spelling, such as its   *)
(* fields in another order, and every spelling asks for the same command.  *)
(* A command either fails or not, and a write either succeeds, fails, or   *)
(* isn't attempted. After the step the guard lets the model continue or    *)
(* ends the turn.                                                          *)
(*                                                                         *)
(* The promise, stated over the history of commands alone:                 *)
(*   EditedRetryContinues  a step that changed a file never ends the turn, *)
(*                         so a rerun after an edit reaches the model.     *)
(*   StopsOnlyAfterLimit   the turn ends only once some command has failed *)
(*                         Limit steps in a row with no file change.       *)
(*   BlindLoopBounded      no command fails Limit steps in a row with no   *)
(*                         file change, in any spellings, without the turn *)
(*                         ending right then.                              *)
(*                                                                         *)
(* The constants choose the design: GuardLimit is the streak the guard     *)
(* stops at, Resets says which writes restart a streak ("ok" for a         *)
(* successful one, "any" for any attempt, "none" for never), and Identity  *)
(* says what the guard counts a streak for: "parsed" for the command, or   *)
(* "bytes" for each spelling of it. fx before this model                   *)
(* (failure-streak-current.cfg) used GuardLimit 2 and "none", and fx       *)
(* before its streaks read parsed arguments (failure-streak-key-order-     *)
(* current.cfg) used "bytes".                                              *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
  Cmds,        \* distinct shell commands
  Spellings,   \* the ways one command can be written
  Identity,    \* "parsed" or "bytes"
  Limit,       \* the promised number of unchanged failures in a row
  GuardLimit,  \* the streak at which the guard ends the turn
  Resets,      \* "ok", "any", or "none"
  MaxSteps     \* bound on model steps per turn

Writes == {"none", "ok", "failed"}

(* A call is a command in one spelling. *)
Calls == Cmds \X Spellings

Keys == IF Identity = "parsed" THEN Cmds ELSE Calls

Key(call) == IF Identity = "parsed" THEN call[1] ELSE call

CmdsOf(calls) == {call[1] : call \in calls}

VARIABLES
  streak,  \* [Keys -> Nat]: consecutive unchanged failing steps per key
  hist,    \* <<[fail |-> SUBSET Calls, write |-> Writes], ...>>
  ended    \* whether the guard ended the turn

vars == <<streak, hist, ended>>

TypeOK ==
  /\ streak \in [Keys -> Nat]
  /\ hist \in Seq([fail : SUBSET Calls, write : Writes])
  /\ ended \in BOOLEAN

RestartsStreak(w) ==
  CASE Resets = "ok" -> w = "ok"
    [] Resets = "any" -> w # "none"
    [] OTHER -> FALSE

Init ==
  /\ streak = [k \in Keys |-> 0]
  /\ hist = << >>
  /\ ended = FALSE

(* One model step: the calls in `fail` failed and `write` is the step's    *)
(* file change. A key that didn't fail this step, by passing or by not     *)
(* running, starts over at zero.                                           *)
Step(fail, write) ==
  /\ ~ended
  /\ Len(hist) < MaxSteps
  /\ LET failed == {Key(call) : call \in fail} IN
       streak' = [k \in Keys |->
         IF k \notin failed THEN 0
         ELSE IF RestartsStreak(write) THEN 1
         ELSE streak[k] + 1]
  /\ ended' = \E call \in fail : streak'[Key(call)] >= GuardLimit
  /\ hist' = Append(hist, [fail |-> fail, write |-> write])

Next == \E fail \in SUBSET Calls, write \in Writes : Step(fail, write)

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
(* The promise, over hist. Run(c, i, k): command c failed, in any          *)
(* spelling, in each of the k steps ending at step i, and none of those    *)
(* steps after the first changed a file. The first may: it is the first    *)
(* run after the change.                                                   *)

Run(c, i, k) ==
  /\ k <= i
  /\ \A j \in (i - k + 1)..i : c \in CmdsOf(hist[j].fail)
  /\ \A j \in (i - k + 2)..i : hist[j].write # "ok"

EditedRetryContinues ==
  ended => hist[Len(hist)].write # "ok"

StopsOnlyAfterLimit ==
  ended => \E c \in Cmds : Run(c, Len(hist), Limit)

BlindLoopBounded ==
  \A i \in 1..Len(hist), c \in Cmds :
    Run(c, i, Limit) => (ended /\ i = Len(hist))
=============================================================================
