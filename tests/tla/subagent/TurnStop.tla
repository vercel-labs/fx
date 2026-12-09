------------------------------ MODULE TurnStop ------------------------------
(***************************************************************************)
(* A parent's stop of a subagent's work, and the "Cancelled" its screen    *)
(* says, on the child's own agent, whose one worker runs that work's turn  *)
(* among other turns: the person's own, and its own child's reports.       *)
(*                                                                         *)
(* A work's start (`startPost` in src/core/app/app_agents_runtime.zig)     *)
(* asks its slot whether it may begin (`hostedTurnBegins` in               *)
(* src/core/subagent/managed_owner.zig), builds the work's prompt, which   *)
(* names its turn before the worker can take it (`App.snapshotPrompt`,     *)
(* `hostedPromptNamed`), and queues it. The start can fail at any step     *)
(* before the queue. A stop of the work (`stopHostedTurn`) stops that      *)
(* turn and no other: it cancels the turn while it runs, and otherwise     *)
(* puts the turn's id in the worker's set of stopped turns                 *)
(* (`WorkerRuntime.stopTurnById`), which the take of that turn reads and   *)
(* empties (`beginPromptTurnCancelsLocked`). A stop before the prompt is   *)
(* named reaches no turn: the begin refuses, or the naming applies it.     *)
(*                                                                         *)
(* A cancel's notice says "Cancelling" until the turn's own end is saved   *)
(* or the turn's own cancel mark is synced, then "Cancelled"               *)
(* (`finishCancelNotice` in src/core/app/app_worker_runtime.zig). The      *)
(* session names the mark by the turn whose first write opened the log     *)
(* turn it marks (`Session.watchCancelSynced`), so a later turn's mark     *)
(* never settles an earlier turn's notice.                                 *)
(*                                                                         *)
(* Planted bugs:                                                           *)
(*   counted         fx in #4922: a stop compares the prompt turns begun   *)
(*                   with the count when the start began, and stops "the   *)
(*                   next turn" while they are equal. A start that fails   *)
(*                   leaves that latch for the next turn, and a turn       *)
(*                   queued ahead of the work's makes the stop cancel it.  *)
(*   unlabeled_mark  fx in #4922: the synced mark is one flag that each    *)
(*                   take clears, so a later turn's mark settles an        *)
(*                   earlier turn whose end failed to save.                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Works,     \* the parent's works for the child
  MaxTurns,  \* how many turns the child's worker is given at most
  Bug        \* "none" is the design

Bugs == {"none", "counted", "unlabeled_mark"}
ASSUME Bug \in Bugs

Ids == 1..MaxTurns
None == "none"

VARIABLES
  next,       \* the next fresh turn id
  owner,      \* each turn's work, or None for the person's or a report's
  queue,      \* the worker's queue of turn ids
  running,    \* the running turn, 0 for none
  begun,      \* how many prompt turns the worker began (counted only)
  latch,      \* the next turn begins stopped (counted only)
  since,      \* each work's count when its start began (counted only)
  phase,      \* each work's start: "idle", "building", "named", "queued", "failed"
  prompt,     \* each work's prompt turn, 0 before it is named
  stopped,    \* each work the parent stopped
  set,        \* the worker's stopped turns
  hit,        \* the turns a work's stop reached: at the take or running
  stoppedAtEnd, \* the turns that ended while their work was stopped
  ended,      \* the turns that ended
  saved,      \* the ended turns whose end the loop saved
  marked,     \* the turns whose cancel mark is synced
  synced,     \* what the worker holds of the synced mark: a turn id, 0 for none
  flag,       \* the one synced flag (unlabeled_mark only)
  notice      \* each turn's cancel notice: "none", "cancelling", "cancelled"

vars == <<next, owner, queue, running, begun, latch, since, phase, prompt,
          stopped, set, hit, stoppedAtEnd, ended, saved, marked, synced, flag,
          notice>>

TypeOK ==
  /\ next \in 1..(MaxTurns + 1)
  /\ owner \in [Ids -> Works \cup {None}]
  /\ running \in 0..MaxTurns
  /\ phase \in [Works -> {"idle", "building", "named", "queued", "failed"}]
  /\ prompt \in [Works -> 0..MaxTurns]
  /\ stopped \in [Works -> BOOLEAN]
  /\ set \subseteq Ids
  /\ hit \subseteq Ids
  /\ notice \in [Ids -> {"none", "cancelling", "cancelled"}]

Init ==
  /\ next = 1
  /\ owner = [t \in Ids |-> None]
  /\ queue = <<>>
  /\ running = 0
  /\ begun = 0
  /\ latch = FALSE
  /\ since = [w \in Works |-> 0]
  /\ phase = [w \in Works |-> "idle"]
  /\ prompt = [w \in Works |-> 0]
  /\ stopped = [w \in Works |-> FALSE]
  /\ set = {}
  /\ hit = {}
  /\ stoppedAtEnd = {}
  /\ ended = {}
  /\ saved = {}
  /\ marked = {}
  /\ synced = 0
  /\ flag = FALSE
  /\ notice = [t \in Ids |-> "none"]

Fresh == next <= MaxTurns

\* The slot lets the start begin unless a stop came first.
Begin(w) ==
  /\ phase[w] = "idle"
  /\ phase' = [phase EXCEPT ![w] = IF stopped[w] THEN "failed" ELSE "building"]
  /\ since' = [since EXCEPT ![w] = begun]
  /\ UNCHANGED <<next, owner, queue, running, begun, latch, prompt, stopped,
                 set, hit, stoppedAtEnd, ended, saved, marked, synced, flag,
                 notice>>

\* The start builds the work's prompt, which names its turn; a stop that
\* came while it built stops that turn.
Name(w) ==
  /\ phase[w] = "building"
  /\ Fresh
  /\ next' = next + 1
  /\ owner' = [owner EXCEPT ![next] = w]
  /\ prompt' = [prompt EXCEPT ![w] = next]
  /\ phase' = [phase EXCEPT ![w] = "named"]
  /\ set' = IF Bug /= "counted" /\ stopped[w] THEN set \cup {next} ELSE set
  /\ UNCHANGED <<queue, running, begun, latch, since, stopped, hit,
                 stoppedAtEnd, ended, saved, marked, synced, flag, notice>>

Enqueue(w) ==
  /\ phase[w] = "named"
  /\ queue' = Append(queue, prompt[w])
  /\ phase' = [phase EXCEPT ![w] = "queued"]
  /\ UNCHANGED <<next, owner, running, begun, latch, since, prompt, stopped,
                 set, hit, stoppedAtEnd, ended, saved, marked, synced, flag,
                 notice>>

\* The start fails before its prompt is queued, and the slot detaches: a
\* stop of the turn no take will read is forgotten (`detachWorker`).
Fail(w) ==
  /\ phase[w] \in {"building", "named"}
  /\ phase' = [phase EXCEPT ![w] = "failed"]
  /\ set' = set \ {prompt[w]}
  /\ UNCHANGED <<next, owner, queue, running, begun, latch, since, prompt,
                 stopped, hit, stoppedAtEnd, ended, saved, marked, synced,
                 flag, notice>>

\* A turn no work owns: the person's own, or a report from the child's own
\* child.
Other ==
  /\ Fresh
  /\ next' = next + 1
  /\ queue' = Append(queue, next)
  /\ UNCHANGED <<owner, running, begun, latch, since, phase, prompt, stopped,
                 set, hit, stoppedAtEnd, ended, saved, marked, synced, flag,
                 notice>>

Take ==
  /\ running = 0
  /\ queue /= <<>>
  /\ LET t == Head(queue)
         stops == IF Bug = "counted" THEN latch ELSE t \in set
     IN /\ running' = t
        /\ queue' = Tail(queue)
        /\ set' = set \ {t}
        /\ latch' = FALSE
        /\ begun' = begun + 1
        /\ hit' = IF stops THEN hit \cup {t} ELSE hit
        /\ flag' = FALSE
  /\ UNCHANGED <<next, owner, since, phase, prompt, stopped, stoppedAtEnd,
                 ended, saved, marked, synced, notice>>

\* The parent's stop of work w.
Stop(w) ==
  /\ ~stopped[w]
  /\ stopped' = [stopped EXCEPT ![w] = TRUE]
  /\ IF Bug = "counted"
       THEN IF phase[w] \in {"building", "named", "queued"}
              THEN IF begun = since[w]
                     THEN /\ latch' = TRUE
                          /\ UNCHANGED <<hit, set>>
                     ELSE /\ hit' = IF running /= 0 THEN hit \cup {running} ELSE hit
                          /\ UNCHANGED <<latch, set>>
              ELSE UNCHANGED <<latch, hit, set>>
       ELSE IF phase[w] \in {"named", "queued"}
              THEN IF running = prompt[w]
                     THEN /\ hit' = hit \cup {running}
                          /\ UNCHANGED <<latch, set>>
                     ELSE /\ set' = set \cup {prompt[w]}
                          /\ UNCHANGED <<latch, hit>>
              ELSE UNCHANGED <<latch, hit, set>>
  /\ UNCHANGED <<next, owner, queue, running, begun, since, phase, prompt,
                 stoppedAtEnd, ended, saved, marked, synced, flag, notice>>

\* The person cancels the running turn on the child's screen: "Cancelling".
PersonCancel ==
  /\ running /= 0
  /\ notice[running] = "none"
  /\ notice' = [notice EXCEPT ![running] = "cancelling"]
  /\ UNCHANGED <<next, owner, queue, running, begun, latch, since, phase,
                 prompt, stopped, set, hit, stoppedAtEnd, ended, saved, marked,
                 synced, flag>>

\* The session syncs the running turn's cancel mark, named by that turn.
MarkSync ==
  /\ running /= 0
  /\ notice[running] = "cancelling"
  /\ running \notin marked
  /\ marked' = marked \cup {running}
  /\ synced' = running
  /\ flag' = TRUE
  /\ UNCHANGED <<next, owner, queue, running, begun, latch, since, phase,
                 prompt, stopped, set, hit, stoppedAtEnd, ended, saved, notice>>

\* The running turn ends, and the loop saves its end or fails to.
Finish(save) ==
  /\ running /= 0
  /\ ended' = ended \cup {running}
  /\ saved' = IF save THEN saved \cup {running} ELSE saved
  /\ stoppedAtEnd' = IF owner[running] /= None /\ stopped[owner[running]]
                       THEN stoppedAtEnd \cup {running} ELSE stoppedAtEnd
  /\ running' = 0
  /\ UNCHANGED <<next, owner, queue, begun, latch, since, phase, prompt,
                 stopped, set, hit, marked, synced, flag, notice>>

\* The loop says "Cancelled" once the turn's end is saved or its own mark
\* is synced.
Settle(t) ==
  /\ notice[t] = "cancelling"
  /\ t \in saved \/ (IF Bug = "unlabeled_mark" THEN flag ELSE synced = t)
  /\ notice' = [notice EXCEPT ![t] = "cancelled"]
  /\ UNCHANGED <<next, owner, queue, running, begun, latch, since, phase,
                 prompt, stopped, set, hit, stoppedAtEnd, ended, saved, marked,
                 synced, flag>>

Next ==
  \/ \E w \in Works : Begin(w) \/ Name(w) \/ Enqueue(w) \/ Fail(w) \/ Stop(w)
  \/ Other \/ Take \/ PersonCancel \/ MarkSync
  \/ \E save \in BOOLEAN : Finish(save)
  \/ \E t \in Ids : Settle(t)

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)

\* A work's stop reaches only that work's own turn: never the person's, a
\* report's, or another work's.
StopOnlyItsTurn ==
  \A t \in hit : owner[t] /= None /\ stopped[owner[t]]

\* A turn that ended while its work was stopped got the stop, at its take
\* or while it ran.
StopReachesItsTurn ==
  \A t \in stoppedAtEnd : t \in hit

\* "Cancelled" shows only for a turn whose cancel is kept: its own end
\* saved, or its own mark synced (`tests/tla/recovery/Resume.tla`
\* ShownCancelKept).
ShownCancelKept ==
  \A t \in Ids : notice[t] = "cancelled" => t \in saved \cup marked

=============================================================================
