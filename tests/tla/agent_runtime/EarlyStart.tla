---------------------------- MODULE EarlyStart ----------------------------
(* Tool calls that start while the model still writes its reply.            *)
(*                                                                          *)
(* Note: this model specifies the dev-only early-start design; the code is  *)
(* not landed yet (see tests/tla/AGENTS.md).                                *)
(*                                                                          *)
(* The model is the worst case: it asks for a call again whenever its next  *)
(* request shows no trace of it, or shows it as "not run". When a call is   *)
(* shown as interrupted, a second run is the model's own choice, so it is   *)
(* left out here.                                                           *)
EXTENDS Naturals, FiniteSets, Sequences

CONSTANTS
  Calls,        \* the calls the task needs, 1..N
  Par,          \* the calls that may run beside each other
  Asks,         \* the calls that need the person's yes before they start
  Long,         \* the calls that can go to the background and answer with a handle
  Models,       \* 1..M, tried in order after refusals
  Hooks,        \* BOOLEAN: when TRUE, user hooks are configured so early start is skipped
  Early,        \* "no": after the reply. "block": when the call is complete. "next": when the next block begins
  OnBreak,      \* "final": a reply with a claimed call is never sent again ("carry" pairs this with Unstarted = "leave" and AfterCut = "leave"). "resend": it is
  OnSwitch,     \* "keep": the next model gets the calls and results. "drop": it does not (Claude Code)
  Unstarted,    \* a complete call that never started: "say" it did not run, or "leave" it out of the history
  AfterCut,     \* complete calls that did not start before a cut: "run" them, or "leave" them for the next request
  Bugs,         \* planted mistakes
  MaxCuts, MaxRefusals, MaxCrashes, MaxEscs, MaxCompacts, MaxPicks, MaxSaveFails, MaxRejects

AllBugs == {
  "break_checks_running_only", "start_before_save", "esc_drops_siblings",
  "says_not_run", "resume_reruns", "pick_drops_step", "summary_forgets",
  "compact_while_running", "start_after_stop", "late_answer_starts",
  "reject_drops", "intent_wins", "exit_skips_gate", "limit_drops_last",
  "refusals_forgotten", "skips_ineligible", "ignores_blocked",
  "early_asks", "hooks_starts_early"
}

ASSUME Hooks \in BOOLEAN
ASSUME Early \in {"no", "block", "next"}
ASSUME OnBreak \in {"final", "resend"}
ASSUME OnSwitch \in {"keep", "drop"}
ASSUME Unstarted \in {"say", "leave"}
ASSUME AfterCut \in {"run", "leave"}
ASSUME Bugs \subseteq AllBugs

VARIABLES
  phase,        \* "ask" "stream" "settle" "written" "down" "done" "refused"
  yes,          \* the calls the person allowed
  seal,         \* how the reply ended: "open" "finish" "cut" "refused" "esc"
  reply,        \* the complete calls of this reply, in order
  next,         \* another block began after the last complete call
  blocked,      \* latched TRUE once an ineligible call stops early start in this attempt
  st,           \* "none" "ready" "claimed" "saved" "running" "ended" "stopped" "handle"
  disk,         \* "none" "intent" "result"
  hist,         \* what the next request says: "none" "done" "interrupted" "notrun" "handle"
  runs, whole,  \* how often the command really started, and whether it reached its end
  model, tries, \* the model that answers, and its refusals in this turn
  cuts, refusals, crashes, escs, compacts, picks, saveFails, rejects

vars == <<yes, phase, seal, reply, next, blocked, st, disk, hist, runs, whole, model, tries, cuts, refusals, crashes, escs, compacts, picks, saveFails, rejects>>
counters == <<cuts, refusals, crashes, escs, compacts, picks, saveFails, rejects, yes>>

InReply(c) == \E i \in 1..Len(reply) : reply[i] = c
Pos(c) == CHOOSE i \in 1..Len(reply) : reply[i] = c
Wanted == {c \in Calls : hist[c] \in {"none", "notrun"}}
Touched == {c \in Calls : st[c] \in {"claimed", "saved", "running", "ended", "stopped", "handle"}}
\* The race: the reader of the stream sees a cut while another thread is between the claim and the start.
Committed == IF "break_checks_running_only" \in Bugs THEN {c \in Calls : st[c] \in {"running", "ended"}} # {} ELSE Touched # {}

Init ==
  /\ phase = "ask" /\ seal = "open" /\ reply = <<>> /\ next = FALSE /\ blocked = FALSE
  /\ st = [c \in Calls |-> "none"] /\ disk = [c \in Calls |-> "none"] /\ hist = [c \in Calls |-> "none"]
  /\ runs = [c \in Calls |-> 0] /\ whole = [c \in Calls |-> FALSE]
  /\ model = 1 /\ tries = 0
  /\ cuts = 0 /\ refusals = 0 /\ crashes = 0 /\ escs = 0 /\ compacts = 0 /\ picks = 0 /\ saveFails = 0 /\ rejects = 0 /\ yes = {}

Fresh == /\ seal' = "open" /\ reply' = <<>> /\ next' = FALSE /\ blocked' = FALSE /\ st' = [c \in Calls |-> "none"]

Send ==
  /\ phase = "ask"
  /\ phase' = IF Wanted = {} THEN "done" ELSE "stream"
  /\ Fresh /\ yes' = {} /\ UNCHANGED <<disk, hist, runs, whole, model, tries, cuts, refusals, crashes, escs, compacts, picks, saveFails, rejects>>

CallComplete(c) ==
  /\ phase = "stream" /\ c \in Wanted /\ ~InReply(c)
  /\ reply' = Append(reply, c) /\ st' = [st EXCEPT ![c] = "ready"] /\ next' = FALSE
  /\ UNCHANGED <<phase, seal, blocked, disk, hist, runs, whole, model, tries, counters>>

BlockBegins ==
  /\ phase = "stream" /\ reply # <<>> /\ ~next /\ next' = TRUE
  /\ UNCHANGED <<phase, seal, reply, blocked, st, disk, hist, runs, whole, model, tries, counters>>

TurnCame(c) == \A i \in 1..(Pos(c) - 1) :
  \/ st[reply[i]] \in {"ended", "handle"}
  \/ c \in Par /\ reply[i] \in Par /\ st[reply[i]] = "running"
  \/ "skips_ineligible" \in Bugs /\ phase = "stream" /\ reply[i] \in Asks
  \/ "ignores_blocked" \in Bugs /\ phase = "stream" /\ blocked /\ reply[i] \in Asks

MayStart(c) ==
  \/ phase = "settle" /\ (seal = "finish" \/ (seal = "cut" /\ AfterCut = "run") \/ "start_after_stop" \in Bugs)
  \/ /\ phase = "stream"
     /\ (~Hooks \/ "hooks_starts_early" \in Bugs)
     /\ (Early = "block" \/ (Early = "next" /\ (Pos(c) < Len(reply) \/ next)))

\* During settle (or under planted bugs), the person answers a prompt.
Answer(c) ==
  /\ InReply(c) /\ c \in Asks /\ c \notin yes
  /\ (phase = "settle" \/ "late_answer_starts" \in Bugs \/ "early_asks" \in Bugs)
  /\ yes' = yes \cup {c}
  /\ IF "late_answer_starts" \in Bugs /\ seal \in {"refused", "esc"} /\ st[c] = "ready"
     THEN st' = [st EXCEPT ![c] = "claimed"] ELSE UNCHANGED st
  /\ UNCHANGED <<phase, seal, reply, next, blocked, disk, hist, runs, whole, model, tries, cuts, refusals, crashes, escs, compacts, picks, saveFails, rejects>>

Claim(c) ==
  /\ InReply(c) /\ st[c] = "ready" /\ MayStart(c) /\ TurnCame(c)
  /\ (phase = "stream" /\ "ignores_blocked" \notin Bugs) => ~blocked
  /\ IF phase = "stream" /\ c \in Asks /\ "early_asks" \notin Bugs
       THEN blocked' = TRUE /\ UNCHANGED st
       ELSE /\ (c \in Asks => c \in yes)
            /\ st' = [st EXCEPT ![c] = "claimed"]
            /\ UNCHANGED blocked
  /\ UNCHANGED <<phase, seal, reply, next, disk, hist, runs, whole, model, tries, counters>>

\* The intent goes to disk before the command starts. A failed write gives the claim back: nothing ran.
SaveIntent(c) ==
  /\ st[c] = "claimed" /\ phase \in {"stream", "settle"}
  /\ \/ /\ disk' = [disk EXCEPT ![c] = IF "start_before_save" \in Bugs THEN "none" ELSE "intent"]
        /\ st' = [st EXCEPT ![c] = "saved"] /\ UNCHANGED saveFails
     \/ /\ saveFails < MaxSaveFails /\ saveFails' = saveFails + 1 /\ st' = [st EXCEPT ![c] = "ready"] /\ UNCHANGED disk
  /\ UNCHANGED <<phase, seal, reply, next, blocked, hist, runs, whole, model, tries, cuts, refusals, crashes, escs, compacts, picks, rejects, yes>>

Start(c) ==
  /\ st[c] = "saved" /\ phase \in {"stream", "settle"}
  /\ st' = [st EXCEPT ![c] = "running"] /\ runs' = [runs EXCEPT ![c] = @ + 1]
  /\ UNCHANGED <<phase, seal, reply, next, blocked, disk, hist, whole, model, tries, counters>>

End(c) ==
  /\ st[c] = "running" /\ phase \in {"stream", "settle"}
  /\ st' = [st EXCEPT ![c] = "ended"] /\ whole' = [whole EXCEPT ![c] = TRUE]
  /\ UNCHANGED <<phase, seal, reply, next, blocked, disk, hist, runs, model, tries, counters>>

\* A long command answers with a handle and runs on.
Background(c) ==
  /\ st[c] = "running" /\ c \in Long /\ phase \in {"stream", "settle"} /\ st' = [st EXCEPT ![c] = "handle"]
  /\ UNCHANGED <<phase, seal, reply, next, blocked, disk, hist, runs, whole, model, tries, counters>>

SaveResult(c) ==
  /\ st[c] = "ended" /\ disk[c] = "intent" /\ phase \in {"stream", "settle"}
  /\ disk' = [disk EXCEPT ![c] = "result"]
  /\ UNCHANGED <<phase, seal, reply, next, blocked, st, hist, runs, whole, model, tries, counters>>

Finish ==
  /\ phase = "stream" /\ reply # <<>> /\ phase' = "settle" /\ seal' = "finish"
  /\ UNCHANGED <<reply, next, blocked, st, disk, hist, runs, whole, model, tries, counters>>

\* The reply is thrown away and the same request goes out again. Anything it started is stopped.
Drop ==
  /\ phase' = "ask" /\ Fresh /\ disk' = [c \in Calls |-> "none"] /\ UNCHANGED <<hist, whole>>
  \* With the bug, the thread that claimed a call does not hear of the cut, and starts it.
  /\ runs' = [c \in Calls |-> IF "break_checks_running_only" \in Bugs /\ st[c] \in {"claimed", "saved"} THEN runs[c] + 1 ELSE runs[c]]

\* A cut, an overload, a stall, or an output limit.
Cut ==
  /\ phase = "stream" /\ cuts < MaxCuts /\ cuts' = cuts + 1
  /\ IF Committed /\ OnBreak = "final"
     THEN phase' = "settle" /\ seal' = "cut" /\ UNCHANGED <<reply, next, blocked, st, disk, hist, runs, whole>>
     ELSE Drop
  /\ UNCHANGED <<model, tries, refusals, crashes, escs, compacts, picks, saveFails, rejects, yes>>

\* fx itself refuses a complete reply: the wrong language, a loop, a copied turn, a broken later call.
Reject ==
  /\ phase = "settle" /\ seal = "finish" /\ (Early = "no" => Touched = {}) /\ rejects < MaxRejects /\ rejects' = rejects + 1
  /\ IF Committed /\ OnBreak = "final" /\ "reject_drops" \notin Bugs
     THEN seal' = "cut" /\ UNCHANGED <<phase, reply, next, blocked, st, disk, hist, runs, whole>>
     ELSE Drop
  /\ UNCHANGED <<model, tries, cuts, refusals, crashes, escs, compacts, picks, saveFails, yes>>

\* The first refusal asks the same model again, the next one moves on.
NextModel == IF tries = 0 THEN model ELSE model + 1
Refuse ==
  /\ phase = "stream" /\ refusals < MaxRefusals /\ refusals' = refusals + 1
  /\ tries' = IF "refusals_forgotten" \in Bugs /\ Committed THEN 0 ELSE IF NextModel \notin Models THEN 2 ELSE 1
  /\ model' = IF NextModel \in Models THEN NextModel ELSE model
  /\ LET last == NextModel \notin Models
         keeps == Committed /\ OnBreak = "final" /\ (NextModel = model \/ OnSwitch = "keep")
     IN IF keeps THEN phase' = "settle" /\ seal' = "refused" /\ UNCHANGED <<reply, next, blocked, st, disk, hist, runs, whole>>
        ELSE IF last THEN phase' = "refused" /\ UNCHANGED <<seal, reply, next, blocked, st, disk, hist, runs, whole>>
        ELSE Drop
  /\ UNCHANGED <<cuts, crashes, escs, compacts, picks, saveFails, rejects, yes>>

\* Esc stops what runs. The person then says "go on".
Esc ==
  /\ phase \in {"stream", "settle"} /\ seal # "esc" /\ escs < MaxEscs /\ escs' = escs + 1
  /\ phase' = "settle" /\ seal' = "esc"
  /\ st' = [c \in Calls |-> CASE st[c] = "running" -> "stopped" [] st[c] \in {"claimed", "saved"} -> "ready" [] OTHER -> st[c]]
  /\ UNCHANGED <<reply, next, blocked, disk, hist, runs, whole, model, tries, cuts, refusals, crashes, compacts, picks, saveFails, rejects, yes>>

Says(c) == CASE st[c] = "ended" -> "done" [] st[c] = "stopped" -> "interrupted" [] st[c] = "handle" -> "handle" [] OTHER -> IF Unstarted = "say" THEN "notrun" ELSE hist[c]
FirstOpen == {c \in Calls : InReply(c) /\ st[c] # "ended" /\ \A i \in 1..(Pos(c) - 1) : st[reply[i]] = "ended"}
\* Every call of the reply gets one outcome, in one write.
Settle ==
  /\ phase = "settle"
  /\ \A c \in Calls : st[c] \notin {"claimed", "saved", "running"}
  /\ (seal = "finish" \/ (seal = "cut" /\ AfterCut = "run")) => \A c \in Calls : InReply(c) => st[c] \in {"ended", "handle"}
  /\ hist' = [c \in Calls |->
       IF ~InReply(c) THEN hist[c]
       ELSE IF "esc_drops_siblings" \in Bugs /\ seal = "esc" /\ c \notin FirstOpen /\ (FirstOpen = {} \/ Pos(c) > Pos(CHOOSE f \in FirstOpen : TRUE)) THEN hist[c]
       ELSE IF "limit_drops_last" \in Bugs /\ seal = "cut" /\ Pos(c) = Len(reply) THEN hist[c]
       ELSE IF "exit_skips_gate" \in Bugs /\ seal = "esc" /\ st[c] \in {"ended", "stopped"} THEN hist[c]
       ELSE IF "says_not_run" \in Bugs /\ st[c] = "stopped" THEN "notrun"
       ELSE Says(c)]
  /\ phase' = "written"
  /\ UNCHANGED <<seal, reply, next, blocked, st, disk, runs, whole, model, tries, counters>>

\* The history is on disk. The notes about running calls go away in a later write.
Clear ==
  /\ phase = "written" /\ disk' = [c \in Calls |-> "none"]
  /\ phase' = (IF tries = 2 THEN "refused" ELSE "ask") /\ Fresh
  /\ UNCHANGED <<hist, runs, whole, model, tries, counters>>

\* kill -9 or a power cut: memory and running commands are gone, the disk stays.
Crash ==
  /\ phase \in {"stream", "settle", "written", "ask"} /\ crashes < MaxCrashes /\ crashes' = crashes + 1
  /\ phase' = "down" /\ st' = [c \in Calls |-> "none"]
  /\ UNCHANGED <<seal, reply, next, blocked, disk, hist, runs, whole, model, tries, cuts, refusals, escs, compacts, picks, saveFails, rejects, yes>>

Resume ==
  /\ phase = "down" /\ phase' = "ask" /\ Fresh
  /\ hist' = [c \in Calls |-> CASE hist[c] \in {"done", "handle", "interrupted"} /\ "intent_wins" \notin Bugs -> hist[c]
                                [] disk[c] = "result" -> "done"
                                [] disk[c] = "intent" -> IF "resume_reruns" \in Bugs THEN hist[c] ELSE "interrupted"
                                [] OTHER -> hist[c]]
  /\ disk' = [c \in Calls |-> "none"] /\ tries' = 0
  /\ UNCHANGED <<runs, whole, model, counters>>

\* The person picks another model or provider, between two requests.
Pick ==
  /\ phase = "ask" /\ picks < MaxPicks /\ picks' = picks + 1 /\ model' \in Models /\ tries' = 0
  /\ hist' = IF "pick_drops_step" \in Bugs THEN [c \in Calls |-> "none"] ELSE hist
  /\ UNCHANGED <<phase, seal, reply, next, blocked, st, disk, runs, whole, cuts, refusals, crashes, escs, compacts, saveFails, rejects, yes>>

\* A summary replaces old steps. It must still say what ran.
Compact ==
  /\ phase = "ask" \/ ("compact_while_running" \in Bugs /\ phase = "settle")
  /\ compacts < MaxCompacts /\ compacts' = compacts + 1
  /\ IF phase = "settle" THEN Drop ELSE /\ hist' = IF "summary_forgets" \in Bugs THEN [c \in Calls |-> "none"] ELSE hist
                                        /\ UNCHANGED <<phase, seal, reply, next, blocked, st, disk, runs, whole>>
  /\ UNCHANGED <<model, tries, cuts, refusals, crashes, escs, picks, saveFails, rejects, yes>>

Ended == phase \in {"done", "refused"} /\ UNCHANGED vars

Next == \/ Send \/ Reject \/ Clear \/ BlockBegins \/ Finish \/ Cut \/ Refuse \/ Esc \/ Settle \/ Crash \/ Resume \/ Pick \/ Compact \/ Ended
        \/ \E c \in Calls : CallComplete(c) \/ Answer(c) \/ Background(c) \/ Claim(c) \/ SaveIntent(c) \/ Start(c) \/ End(c) \/ SaveResult(c)
Fair == /\ WF_vars(Send) /\ WF_vars(Finish) /\ WF_vars(Settle) /\ WF_vars(Resume) /\ WF_vars(Clear)
        /\ \A c \in Calls : WF_vars(Answer(c)) /\ WF_vars(CallComplete(c)) /\ WF_vars(Claim(c)) /\ WF_vars(SaveIntent(c)) /\ WF_vars(Start(c)) /\ WF_vars(End(c))
Spec == Init /\ [][Next]_vars /\ Fair

---------------------------------------------------------------------------
TypeOK == /\ phase \in {"ask", "stream", "settle", "written", "down", "done", "refused"}
          /\ yes \subseteq Asks
          /\ seal \in {"open", "finish", "cut", "refused", "esc"}
          /\ reply \in Seq(Calls)
          /\ next \in BOOLEAN
          /\ blocked \in BOOLEAN
          /\ st \in [Calls -> {"none", "ready", "claimed", "saved", "running", "ended", "stopped", "handle"}]
          /\ disk \in [Calls -> {"none", "intent", "result"}]
          /\ hist \in [Calls -> {"none", "done", "interrupted", "notrun", "handle"}]
          /\ runs \in [Calls -> Nat]
          /\ whole \in [Calls -> BOOLEAN]
          /\ model \in Models
          /\ tries \in 0..2
          /\ cuts \in 0..MaxCuts
          /\ refusals \in 0..MaxRefusals
          /\ crashes \in 0..MaxCrashes
          /\ escs \in 0..MaxEscs
          /\ compacts \in 0..MaxCompacts
          /\ picks \in 0..MaxPicks
          /\ saveFails \in 0..MaxSaveFails
          /\ rejects \in 0..MaxRejects
StartedAtMostOnce == \A c \in Calls : runs[c] <= 1
\* Every request, and the end of the turn, says exactly one true thing about each call that started.
OneOutcome == phase \in {"ask", "done", "refused"} => \A c \in Calls : runs[c] > 0 => hist[c] \in {"done", "interrupted", "handle"}
TrueOutcome == phase \in {"ask", "done", "refused"} => \A c \in Calls : (hist[c] = "done" => whole[c]) /\ (hist[c] = "notrun" => runs[c] = 0)
\* Without a crash, a call that reached its end is never told as interrupted.
NoNeedlessDoubt == crashes = 0 => \A c \in Calls : hist[c] = "interrupted" => ~whole[c]
SavedFirst == \A c \in Calls : st[c] = "running" => disk[c] # "none"
InOrder == \A c, d \in Calls : (st[c] = "running" /\ st[d] = "running" /\ c # d) => {c, d} \subseteq Par
\* Touched calls always form a contiguous prefix of the reply.
StartedIsPrefix == \A i \in 2..Len(reply) : reply[i] \in Touched => reply[i - 1] \in Touched
\* No permission prompt or review runs while the reply is still streaming.
NoPromptOrReviewEarly == phase = "stream" => (Touched \cap Asks = {} /\ yes = {})
\* When user hooks are configured, no call is claimed while streaming.
HooksSkipEarly == (Hooks /\ phase = "stream") => Touched = {}
\* What the history says about a finished call never changes back.
DoneStep == \A c \in Calls : hist[c] = "done" => hist'[c] = "done"
DoneStays == [][DoneStep]_vars
StopStep == (seal \in {"refused", "esc"}) => (\A c \in Calls : (st[c] = "ready") => (st[c]' # "claimed"))
StopsStarting == [][StopStep]_vars
Ends == <>(phase \in {"done", "refused"})
RefusalsEnd == refusals <= (picks + 1) * Cardinality(Models) + 2 * crashes + 1
=============================================================================
