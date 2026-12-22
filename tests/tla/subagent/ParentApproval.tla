------------------------------ MODULE ParentApproval --------------------------
(***************************************************************************)
(* A subagent's approval request goes to main, and main answers it.        *)
(*                                                                         *)
(* `Ask` is `requestChildPermission` in src/core/subagent/execution.zig:   *)
(* `registerApproval` puts the exact call in the approval registry         *)
(* (`registerTool` in approval_registry.zig). `PostNote` is                 *)
(* `noteChildApproval` in tool_host.zig, which posts the one note to main,  *)
(* and `MarkNoted` is the registry's `markNoted`, which runs only after the *)
(* post returned true. A post that fails refuses the request at once        *)
(* (`NoteFails`), so a subagent never waits on a note nobody got.          *)
(*                                                                         *)
(* `Block` is the loop in `awaitMailOrQuiet` waiting for something to      *)
(* change, and `Wake` is its `cancel_poll` re-check (or a nudge): only      *)
(* then does it look at `Fallback` again. `MarkNoted` wakes it, so a mark  *)
(* that lands after the loop looked is not lost.                            *)
(*                                                                         *)
(* `TakeMail` is main taking its mail in a turn: `awaitMailOrQuiet` and    *)
(* the fx ask loop in src/core/cli/cli_ask.zig. In that turn main may      *)
(* `approve` or `deny` (`answerApproval` in tool_host.zig) and then        *)
(* `EndTurn`. `approve` runs the subagent's exact call through main's own  *)
(* permission check (`checkNestedCall` in src/core/tooling/tool_runtime.zig *)
(* and `requestPermissionOutcome` in tool_admission.zig): "allow" resolves *)
(* the request allowed, "refuse" resolves it refused with the check's      *)
(* reason. `deny` always refuses. An answer for a request that is not      *)
(* registered finds nothing, which `lost` records.                         *)
(*                                                                         *)
(* `Fallback` is fx ask's refusal of every waiting request once main is    *)
(* idle with no mail, the loop is not blocked, and every waiting request   *)
(* is noted ("your parent ended its turn without answering").              *)
(* `StopBegin` and `StopEnd` are main's stop of a waiting subagent, a tool  *)
(* call in its turn (`stopChild` in tool_host.zig): it cancels the          *)
(* subagent's turn, then refuses the request it waits on. `Resume` runs an  *)
(* allowed action and withholds a refused one, and a subagent whose turn    *)
(* was cancelled saves the call as cancelled, with no result.              *)
(*                                                                         *)
(* The rules are that an action runs only when main's own check allowed    *)
(* it (RULES.md R4.3), that main's approve always finds the request its    *)
(* note named, and that the fallback refuses only requests main had a turn *)
(* to answer, and that a subagent main stopped saves its call as          *)
(* cancelled (`StopSavesCancelled`). TLC reports a waiting request that    *)
(* nothing can answer as a deadlock, since every behavior otherwise ends   *)
(* with every subagent resumed or stopped (`Finished`).                    *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Kids,    \* subagents whose tool calls need approval
  Bug,     \* "none" is the design; the others are fx before it or planted
  Surface  \* "ask" (fx ask fallback) or "acp" (ask the ACP client)

Bugs == {"none",
         "today",               \* fx before this change: no note and no approve
         "final_answer",        \* approve resolves allowed without main's check
         "note_first",          \* the note is posted before the request is registered
         "early_stall",         \* the fallback counts a request that is not yet noted
         "no_fallback",         \* no fallback at all
         "note_lost",           \* a failed note leaves the request registered
         "no_nudge",            \* the mark does not wake the blocked loop
         "acp_no_ask",          \* ACP ignores unanswered approvals and keeps waiting
         "refuse_first",        \* fx before this change: a stop refuses before it cancels
         "reload_cancel_first"} \* ACP reload cancels and denies pending approvals before interrupting them

ASSUME Bug \in Bugs
ASSUME Surface \in {"ask", "acp"}

VARIABLES
  kid,             \* each: "working", "waiting", "ran", "refused", "stopped"
  req,             \* registry binding: "none", "registered", "noted", "allowed", "refused"
  policy,          \* main's own check for each call: "allow" or "refuse"
  mail,            \* notes posted and not yet taken by main
  seen,            \* notes main's turns took
  main,            \* "idle" or "turn"
  authorized,      \* kids whose action main's check allowed
  fallbackRefused, \* kids the fallback refused
  lost,            \* kids whose approve found no request while they waited
  posted,          \* notes posted whose request is not yet marked noted
  blocked,         \* the loop waits with nothing to fall back on
  wake,            \* a mark (or a nudge) asks the loop to look again
  clientAsked,     \* kids whose unanswered request ACP sent to the client
  cancelled,       \* whether the ACP prompt received session/cancel or reload cancel
  reloaded,        \* whether ACP received session/load while approvals waited
  reloadWaiting,   \* kids waiting on an approval when session/load began
  stopping         \* each: "no", or main's stop of it: "cancelled" (the design's
                   \* first step), "refused" (refuse_first's first step), "done"

vars == <<kid, req, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting, stopping>>

\* Whether main's stop has cancelled the subagent's turn.
TurnCancelled(k) == stopping[k] \in {"cancelled", "done"}

\* The stop's refusal of the request `k` waits on: one main or the fallback
\* already answered keeps its answer.
StopRefusal(k) == [req EXCEPT ![k] = IF @ \in {"allowed", "refused"} THEN @ ELSE "refused"]

\* The two states of a registered request `answerApproval` and the fallback
\* act on; "allowed" and "refused" are resolved and wait for `Resume`.
Requested(k) == req[k] \in {"registered", "noted"}

Init ==
  /\ kid = [k \in Kids |-> "working"]
  /\ req = [k \in Kids |-> "none"]
  /\ policy \in [Kids -> {"allow", "refuse"}]
  /\ mail = {}
  /\ seen = {}
  /\ main = "idle"
  /\ authorized = {}
  /\ fallbackRefused = {}
  /\ lost = {}
  /\ posted = {}
  /\ blocked = FALSE
  /\ wake = FALSE
  /\ clientAsked = {}
  /\ cancelled = FALSE
  /\ reloaded = FALSE
  /\ reloadWaiting = {}
  /\ stopping = [k \in Kids |-> "no"]

\* `requestChildPermission`: the subagent's call needs approval. The design
\* registers the exact call, then notes it (`PostNote`). Before this change
\* (`today`) it registers and nothing tells main. `note_first` posts the
\* note first and registers after (`LateRegister`). `note_lost` has the one
\* note attempt of the request failed: it is the same registration with no
\* note, and `PostNote` and `NoteFails` are off, since fx posts once.
Ask(k) ==
  /\ ~cancelled
  /\ kid[k] = "working"
  /\ kid' = [kid EXCEPT ![k] = "waiting"]
  /\ IF Bug = "today" THEN
       /\ req' = [req EXCEPT ![k] = "registered"]
       /\ mail' = mail
       /\ posted' = posted
       /\ blocked' = blocked
     ELSE IF Bug = "note_first" THEN
       /\ req' = req
       /\ mail' = mail \cup {k}
       /\ posted' = posted \cup {k}
       /\ blocked' = FALSE
     ELSE
       /\ req[k] = "none"
       /\ req' = [req EXCEPT ![k] = "registered"]
       /\ mail' = mail
       /\ posted' = posted
       /\ blocked' = blocked
  /\ UNCHANGED <<stopping, policy, seen, main, authorized, fallbackRefused, lost, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* `noteChildApproval`: one note to main, posted after the request exists. A
\* stop drops a note that has not gone out, so none goes out after it.
PostNote(k) ==
  /\ Bug \notin {"today", "note_first", "note_lost"}
  /\ kid[k] = "waiting"
  /\ stopping[k] = "no"
  /\ req[k] = "registered"
  /\ k \notin posted
  /\ posted' = posted \cup {k}
  /\ mail' = mail \cup {k}
  /\ blocked' = FALSE
  /\ UNCHANGED <<stopping, kid, req, policy, seen, main, authorized, fallbackRefused, lost, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* `markNoted`: the note went out, so the request counts as noted. The design
\* wakes the loop here, so a mark that lands after `Block` is not lost.
MarkNoted(k) ==
  /\ Bug \notin {"today", "note_first", "note_lost"}
  /\ kid[k] = "waiting"
  /\ req[k] = "registered"
  /\ k \in posted
  /\ req' = [req EXCEPT ![k] = "noted"]
  /\ posted' = posted \ {k}
  /\ IF Bug = "no_nudge" THEN wake' = wake ELSE wake' = TRUE
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, fallbackRefused, lost, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Planted `note_first`: the registration that came after the note.
LateRegister(k) ==
  /\ Bug = "note_first"
  /\ kid[k] = "waiting"
  /\ req[k] = "none"
  /\ k \in posted
  /\ req' = [req EXCEPT ![k] = "noted"]
  /\ posted' = posted \ {k}
  /\ wake' = TRUE
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, fallbackRefused, lost, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* The note's post fails. The design refuses the request at once, so the
\* subagent never waits on a note nobody got. `note_lost` leaves it
\* registered and waiting, which `Ask` models above. A refusal changes which
\* requests wait, so a blocked loop must look again.
NoteFails(k) ==
  /\ Bug \notin {"today", "note_first", "note_lost"}
  /\ kid[k] = "waiting"
  /\ req[k] = "registered"
  /\ k \notin posted
  /\ req' = [req EXCEPT ![k] = "refused"]
  /\ wake' = TRUE
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Main takes the notes waiting as mail in its turn.
TakeMail ==
  /\ ~cancelled
  /\ main = "idle"
  /\ mail # {}
  /\ main' = "turn"
  /\ seen' = seen \cup mail
  /\ mail' = {}
  /\ UNCHANGED <<stopping, kid, req, policy, authorized, fallbackRefused, lost, posted, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* What `answerApproval` with `approve` does to the request: main's own check
\* decides, except that `final_answer` resolves it allowed without the
\* check. A request that is not registered while its subagent waits is one
\* main's answer cannot find.
ApproveResolves(k) ==
  \/ /\ Requested(k)
     /\ IF Bug = "final_answer" \/ policy[k] = "allow"
           THEN /\ req' = [req EXCEPT ![k] = "allowed"]
                /\ authorized' = IF Bug = "final_answer" THEN authorized ELSE authorized \cup {k}
           ELSE /\ req' = [req EXCEPT ![k] = "refused"]
                /\ authorized' = authorized
     /\ posted' = posted \ {k}
     /\ lost' = lost
  \/ /\ req[k] = "none"
     /\ kid[k] = "waiting"
     /\ lost' = lost \cup {k}
     /\ req' = req
     /\ posted' = posted
     /\ authorized' = authorized

Approve(k) ==
  /\ Bug # "today"
  /\ main = "turn"
  /\ k \in seen
  /\ ApproveResolves(k)
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, fallbackRefused, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* `answerApproval` with `deny`: refused, always.
Deny(k) ==
  /\ Bug # "today"
  /\ main = "turn"
  /\ k \in seen
  /\ Requested(k)
  /\ req' = [req EXCEPT ![k] = "refused"]
  /\ posted' = posted \ {k}
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, fallbackRefused, lost, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Main ends its turn, never in the middle of a stop, which is one of its
\* tool calls.
EndTurn ==
  /\ main = "turn"
  /\ \A k \in Kids : stopping[k] \in {"no", "done"}
  /\ main' = "idle"
  /\ UNCHANGED <<stopping, kid, req, policy, mail, seen, authorized, fallbackRefused, lost, posted, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Whether fx ask's fallback has something it may refuse right now.
CanFallback ==
  LET W == {k \in Kids : kid[k] = "waiting" /\ Requested(k)} IN
  Surface = "ask" /\ Bug \notin {"today", "no_fallback"} /\ W # {} /\
    (IF Bug = "early_stall" THEN TRUE ELSE \A k \in W : req[k] = "noted")

\* Whether ACP has unanswered noted approvals to send to the client.
CanAskClient ==
  LET W == {k \in Kids : kid[k] = "waiting" /\ Requested(k)} IN
  Surface = "acp" /\ Bug \notin {"today", "acp_no_ask"} /\ ~cancelled /\ W # {} /\
    \A k \in W : req[k] = "noted"

CanUnanswered == CanFallback \/ CanAskClient

\* fx ask's fallback: main is idle with no mail, the loop is checking rather
\* than waiting, and every waiting request is noted. Every one is refused.
Fallback ==
  /\ main = "idle"
  /\ mail = {}
  /\ ~blocked
  /\ CanFallback
  /\ LET W == {k \in Kids : kid[k] = "waiting" /\ Requested(k)} IN
       /\ req' = [k \in Kids |-> IF k \in W THEN "refused" ELSE req[k]]
       /\ fallbackRefused' = fallbackRefused \cup W
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, lost, posted, blocked, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* ACP asks the client directly when main's turn left noted approvals
\* unanswered (`askUnansweredApprovals` in tool_host.zig).
AskClient(k) ==
  /\ main = "idle"
  /\ mail = {}
  /\ ~blocked
  /\ CanAskClient
  /\ kid[k] = "waiting"
  /\ Requested(k)
  /\ clientAsked' = clientAsked \cup {k}
  /\ ApproveResolves(k)
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, fallbackRefused, blocked, wake, cancelled, reloaded, reloadWaiting>>

\* ACP receives `session/cancel` while waiting on approvals.
CancelPrompt ==
  /\ Surface = "acp"
  /\ ~cancelled
  /\ \E k \in Kids : Requested(k)
  /\ cancelled' = TRUE
  /\ req' = [k \in Kids |-> IF Requested(k) THEN "refused" ELSE req[k]]
  /\ wake' = TRUE
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, blocked, clientAsked, reloaded, reloadWaiting>>

\* ACP `reloadActiveSession` (`session/load` or `session/resume` on the active
\* session) cancels and reaps the active prompt before interrupting waiting
\* subagents. Under `Bug = "reload_cancel_first"`, cancelling the prompt denies
\* pending approvals before `ReloadInterrupt` runs, so a child can wake with a
\* refusal instead of stopping. Under the design (`beginInterruptingApprovalWaits`),
\* `askUnansweredApprovals` and `answerApproval` leave waiting approvals
\* unresolved so `ReloadInterrupt` stops every waiting child.
ReloadCancel ==
  /\ Surface = "acp"
  /\ ~cancelled
  /\ ~reloaded
  /\ \A k \in Kids : stopping[k] \in {"no", "done"}
  /\ \E k \in Kids : kid[k] = "waiting" /\ req[k] = "noted"
  /\ cancelled' = TRUE
  /\ reloaded' = TRUE
  /\ reloadWaiting' = {k \in Kids : kid[k] = "waiting" /\ req[k] = "noted"}
  /\ main' = "idle"
  /\ wake' = TRUE
  /\ IF Bug = "reload_cancel_first"
       THEN req' = [k \in Kids |-> IF req[k] = "noted" THEN "refused" ELSE req[k]]
       ELSE req' = req
  /\ UNCHANGED <<stopping, kid, policy, mail, seen, authorized, fallbackRefused, lost, posted, blocked, clientAsked>>

\* Second step of `reloadActiveSession`: `interruptApprovalWaits` stops every
\* child still waiting on an approval (`worker.permissionWaiting()`) so its
\* turn ends interrupted (`stopped`) instead of resuming with a denial.
ReloadInterrupt ==
  /\ reloaded
  /\ \E k \in Kids : kid[k] = "waiting" /\ Requested(k) /\ stopping[k] # "done"
  /\ LET W == {k \in Kids : kid[k] = "waiting" /\ Requested(k)} IN
       /\ stopping' = [k \in Kids |-> IF k \in W THEN "done" ELSE stopping[k]]
       /\ req' = [k \in Kids |-> IF k \in W THEN "refused" ELSE req[k]]
       /\ mail' = mail \ W
       /\ posted' = posted \ W
       /\ wake' = TRUE
  /\ UNCHANGED <<kid, policy, seen, main, authorized, fallbackRefused, lost, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* `awaitMailOrQuiet` stops checking and waits: main idle, no mail, and no
\* unanswered handler may run. Only a wake or new mail clears this.
Block ==
  /\ main = "idle"
  /\ mail = {}
  /\ ~blocked
  /\ ~CanUnanswered
  /\ ~cancelled
  /\ blocked' = TRUE
  /\ UNCHANGED <<stopping, kid, req, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, wake, clientAsked, cancelled, reloaded, reloadWaiting>>

\* The loop looks again: a mark woke it, or its `cancel_poll` re-check came.
Wake ==
  /\ blocked
  /\ wake
  /\ blocked' = FALSE
  /\ wake' = FALSE
  /\ UNCHANGED <<stopping, kid, req, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, clientAsked, cancelled, reloaded, reloadWaiting>>

\* The subagent resumes: an allowed action runs; a refused one does not. A
\* resume changes which requests wait, so a blocked loop must look again.
\* A subagent whose turn main's stop cancelled reads the cancel first, whatever
\* the answer: the agent loop saves the call as cancelled, with no result, and
\* nothing runs (`src/core/agent/runtime/orchestrator.zig`).
Resume(k) ==
  /\ kid[k] = "waiting"
  /\ req[k] \in {"allowed", "refused"}
  /\ kid' = [kid EXCEPT ![k] = IF TurnCancelled(k) THEN "stopped"
                               ELSE IF req[k] = "allowed" THEN "ran" ELSE "refused"]
  /\ req' = [req EXCEPT ![k] = "none"]
  /\ wake' = TRUE
  /\ UNCHANGED <<stopping, policy, mail, seen, main, authorized, fallbackRefused, lost, posted, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Main's stop of a waiting subagent, a tool call in its turn, in two steps
\* (`stopChild` in tool_host.zig). The design's first step is `Owner.stop`,
\* in the stop's admission section: it cancels the subagent's turn and drops
\* any note still waiting. A cancel does not end the wait, so the subagent
\* still waits. `refuse_first` is fx before this change, which refused the
\* request first: a subagent that read the refusal before the cancel saved the
\* call as refused.
StopBegin(k) ==
  /\ main = "turn"
  /\ kid[k] = "waiting"
  /\ stopping[k] = "no"
  /\ IF Bug = "refuse_first"
       THEN /\ stopping' = [stopping EXCEPT ![k] = "refused"]
            /\ req' = StopRefusal(k)
            /\ wake' = TRUE
            /\ UNCHANGED <<mail, posted>>
       ELSE /\ stopping' = [stopping EXCEPT ![k] = "cancelled"]
            /\ mail' = mail \ {k}
            /\ posted' = posted \ {k}
            /\ UNCHANGED <<req, wake>>
  /\ UNCHANGED <<kid, policy, seen, main, authorized, fallbackRefused, lost, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* The stop's second step. The design's is `refuseChild`, after the stop left
\* its admission section: it refuses the request the subagent waits on, which
\* wakes it to a turn already cancelled. `refuse_first` cancels here.
StopEnd(k) ==
  /\ stopping[k] \in {"cancelled", "refused"}
  /\ stopping' = [stopping EXCEPT ![k] = "done"]
  /\ IF stopping[k] = "refused"
       THEN /\ mail' = mail \ {k}
            /\ posted' = posted \ {k}
            /\ UNCHANGED <<req, wake>>
       ELSE /\ req' = StopRefusal(k)
            /\ wake' = TRUE
            /\ UNCHANGED <<mail, posted>>
  /\ UNCHANGED <<kid, policy, seen, main, authorized, fallbackRefused, lost, blocked, clientAsked, cancelled, reloaded, reloadWaiting>>

\* Every subagent is done and main has no mail, or an ACP prompt was
\* cancelled after refusing its waiting requests, or an ACP reload stopped
\* every waiting subagent: the behavior is over.
Finished ==
  /\ \/ /\ cancelled
        /\ ~reloaded
        /\ \A k \in Kids : ~Requested(k)
     \/ /\ reloaded
        /\ \A k \in Kids : ~Requested(k)
        /\ \A k \in reloadWaiting : kid[k] = "stopped"
     \/ /\ main = "idle"
        /\ mail = {}
        /\ \A k \in Kids : kid[k] \in {"ran", "refused", "stopped"}
  /\ UNCHANGED vars

Next ==
  \/ \E k \in Kids : Ask(k) \/ PostNote(k) \/ MarkNoted(k) \/ LateRegister(k)
                     \/ NoteFails(k) \/ Approve(k) \/ Deny(k) \/ AskClient(k)
                     \/ Resume(k) \/ StopBegin(k) \/ StopEnd(k)
  \/ TakeMail
  \/ EndTurn
  \/ Fallback
  \/ CancelPrompt
  \/ ReloadCancel
  \/ ReloadInterrupt
  \/ Block
  \/ Wake
  \/ Finished

Spec == Init /\ [][Next]_vars

FairSpec ==
  /\ Spec
  /\ WF_vars(TakeMail)
  /\ WF_vars(EndTurn)
  /\ WF_vars(Fallback)
  /\ WF_vars(ReloadInterrupt)
  /\ WF_vars(Wake)
  /\ \A k \in Kids :
       /\ WF_vars(PostNote(k))
       /\ WF_vars(MarkNoted(k))
       /\ WF_vars(NoteFails(k))
       /\ WF_vars(AskClient(k))
       /\ WF_vars(Resume(k))
       /\ WF_vars(StopEnd(k))

TypeOK ==
  /\ kid \in [Kids -> {"working", "waiting", "ran", "refused", "stopped"}]
  /\ req \in [Kids -> {"none", "registered", "noted", "allowed", "refused"}]
  /\ policy \in [Kids -> {"allow", "refuse"}]
  /\ mail \subseteq Kids
  /\ seen \subseteq Kids
  /\ main \in {"idle", "turn"}
  /\ authorized \subseteq Kids
  /\ fallbackRefused \subseteq Kids
  /\ lost \subseteq Kids
  /\ posted \subseteq Kids
  /\ blocked \in BOOLEAN
  /\ wake \in BOOLEAN
  /\ clientAsked \subseteq Kids
  /\ cancelled \in BOOLEAN
  /\ reloaded \in BOOLEAN
  /\ reloadWaiting \subseteq Kids
  /\ stopping \in [Kids -> {"no", "cancelled", "refused", "done"}]

\* An action runs only when main's own check allowed it (RULES.md R4.3).
Authority == \A k \in Kids : kid[k] = "ran" => k \in authorized

\* A subagent main stopped ends its turn as a cancel does (RULES.md R2.4): its
\* call never runs and is never saved as refused.
StopSavesCancelled == \A k \in Kids : stopping[k] # "no" => kid[k] \notin {"ran", "refused"}

\* A subagent waiting on an approval when ACP reloads ends interrupted
\* (`stopped`), never waking with a denial (`refused`) or running (`ran`).
ReloadStopsWaiting == reloaded => \A k \in reloadWaiting : kid[k] \notin {"ran", "refused"}

\* Main's approve always finds the request its note named.
NoLostApprove == lost = {}

\* The fallback refuses only what main had a turn to answer.
FallbackOnlyAfterSeen == fallbackRefused \subseteq seen

\* Once a subagent asks for approval, the prompt resolves it (via parent,
\* AskClient, or cancel) instead of hanging.
PromptEnds ==
  \A k \in Kids : [](Requested(k) => <>(~Requested(k) /\ (cancelled \/ kid[k] \in {"ran", "refused", "stopped"})))

=============================================================================
