------------------------------ MODULE TurnStop ------------------------------
(***************************************************************************)
(* Every cancel of a subagent's turns, on the child's own agent, whose one *)
(* worker runs the parent's works' turns among other turns: the person's   *)
(* own, and its own child's reports. And what the child's screen says, and *)
(* what its log keeps, for each cancel.                                    *)
(*                                                                         *)
(* The facts that must hold for the person:                                *)
(*                                                                         *)
(*  1. A parent's stop names one work, and reaches that work's own turn    *)
(*     and no other: while it runs, or from its take when it has not       *)
(*     begun, through a start that fails at any step (StopOnlyItsTurn,     *)
(*     StopReachesItsTurn).                                                *)
(*  2. The person's Esc names the turn on the screen, and only that turn.  *)
(*  3. A close names the child: every turn of it ends.                     *)
(*  4. "Cancelled" shows only for a turn whose own end is saved, or whose  *)
(*     own cancel mark is synced (ShownCancelKept), and the synced mark    *)
(*     names the turn whose cancel it keeps (SyncedMarkNamesItsTurn).      *)
(*  5. A failed commit leaves the turn open in the log, so a restart can   *)
(*     still resume it or its mark can still keep its cancel. The next     *)
(*     turn continues it when its writes match, as a crashed turn's        *)
(*     continuation is continued, and the log turn then belongs to that    *)
(*     turn, so its mark names it (MatchingTurnContinues).                 *)
(*  6. A restart resumes only a turn whose cancel no mark keeps, so a turn *)
(*     the screen said "Cancelled" for never resumes (CancelledNeverResumes)*)
(*                                                                         *)
(* One owner holds each piece of state. The worker (WorkerRuntime, under   *)
(* worker_mutex) holds which turn runs, the cancel flags, the durable      *)
(* intent, and the stopped turns: a cancel names a turn and lands in one   *)
(* locked step (`cancelRunningTurn`, `stopTurn`). The session holds the    *)
(* log turn and the host turn that writes it now                           *)
(* (`Session.watchCancelSynced`, `adoptOpenTurnLocked`).                   *)
(*                                                                         *)
(* Actors: a work's start (`startPost` in app_agents_runtime.zig,          *)
(* `hostedTurnBegins` and `hostedPromptNamed` in managed_owner.zig), the   *)
(* parent's stop and close (`stopHostedTurn`, `stopTurnWorkLocked` in      *)
(* tool_host.zig), the slot's wait for the run (`waitForCompletion`), the  *)
(* person's Esc (input_interrupt_runtime.zig), the worker's take and end,  *)
(* the loop's commit, the session's cancel marker, the screen's notice     *)
(* (`finishCancelNotice`), and a crash.                                    *)
(*                                                                         *)
(* Bugs, each a config of fx before its fix that the checker must catch:   *)
(*   counted         fx in #4922: a stop latched "the next turn" by a      *)
(*                   count of prompt turns begun.                          *)
(*   unlabeled_mark  fx in #4922: one synced flag that each take cleared.  *)
(*   untargeted_poll fx in #5089: the slot's wait cancelled whatever turn  *)
(*                   ran while the work's stop flag was set.               *)
(*   split_stop      fx in #5089: the stop read that its turn ran, let go  *)
(*                   of the worker's lock, then cancelled the turn that    *)
(*                   ran by then and set the durable intent unlocked.      *)
(*   stale_label     fx in #5089: a failed commit left the log turn open,  *)
(*                   and the next turn with the same prompt continued it,  *)
(*                   so its mark named the turn before.                    *)
(*   supersede_earlier_host  the first fix of stale_label in #5232: a     *)
(*                   later host turn superseded the open log turn even     *)
(*                   when its writes matched, so a crashed turn's          *)
(*                   continuation was dropped and written again.           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Works,     \* the parent's works for the child
  MaxTurns,  \* how many turns the child's worker is given at most
  Bug        \* "none" is the design

Bugs == {"none", "counted", "unlabeled_mark", "untargeted_poll", "split_stop",
         "stale_label", "supersede_earlier_host"}
ASSUME Bug \in Bugs

Ids == 1..MaxTurns
None == "none"

VARIABLES
  next,         \* the next fresh turn id
  owner,        \* each turn's work, or None for the person's or a report's
  queue,        \* the worker's queue of turn ids
  running,      \* the running turn, 0 for none
  begun,        \* how many prompt turns the worker began (counted only)
  latch,        \* the next turn begins stopped (counted only)
  since,        \* each work's count when its start began (counted only)
  phase,        \* each work's start: "idle", "building", "named", "queued", "failed"
  prompt,       \* each work's prompt turn, 0 before it is named
  stopped,      \* each work the parent stopped
  pending,      \* a stop that saw its turn run and has not acted (split_stop only)
  closed,       \* the parent closed the child
  set,          \* the worker's stopped turns
  hit,          \* the turns a stop or close reached: at the take or running
  stoppedAtEnd, \* the turns that ended while their work was stopped
  ended,        \* the turns that ended
  saved,        \* the ended turns whose end the loop saved
  intent,       \* the worker's durable cancel intent
  intentFor,    \* the turn the intent was set for (ghost), 0 for none
  logOpen,      \* the session has a log turn open
  logHost,      \* the host turn the open log turn belongs to
  logHolds,     \* the host turns whose writes the open log turn holds
  logMarked,    \* the open log turn has its cancel mark
  marked,       \* the host turns whose writes a synced cancel mark keeps
  markedFor,    \* the turn whose intent the last synced mark kept (ghost)
  synced,       \* what the worker holds of the synced mark: a turn id, 0 for none
  flag,         \* the one synced flag (unlabeled_mark only)
  notice,       \* each turn's cancel notice: "none", "cancelling", "cancelled"
  crashed,      \* fx died
  resumed,      \* the host turns the next launch resumes
  lostMatch     \* a log turn whose next writes matched was superseded

vars == <<next, owner, queue, running, begun, latch, since, phase, prompt,
          stopped, pending, closed, set, hit, stoppedAtEnd, ended, saved,
          intent, intentFor, logOpen, logHost, logHolds, logMarked, marked,
          markedFor, synced, flag, notice, crashed, resumed, lostMatch>>

worker == <<queue, running, begun, latch, set, hit, intent, intentFor>>
log == <<logOpen, logHost, logHolds, logMarked>>
mark == <<marked, markedFor, synced, flag>>
works == <<next, owner, since, phase, prompt, stopped, pending, closed>>
ends == <<stoppedAtEnd, ended, saved, lostMatch>>

TypeOK ==
  /\ next \in 1..(MaxTurns + 1)
  /\ owner \in [Ids -> Works \cup {None}]
  /\ running \in 0..MaxTurns
  /\ phase \in [Works -> {"idle", "building", "named", "queued", "failed"}]
  /\ prompt \in [Works -> 0..MaxTurns]
  /\ stopped \in [Works -> BOOLEAN]
  /\ pending \in [Works -> BOOLEAN]
  /\ set \subseteq Ids
  /\ hit \subseteq Ids
  /\ intent \in BOOLEAN
  /\ intentFor \in 0..MaxTurns
  /\ logHost \in 0..MaxTurns
  /\ logHolds \subseteq Ids
  /\ synced \in 0..MaxTurns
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
  /\ pending = [w \in Works |-> FALSE]
  /\ closed = FALSE
  /\ set = {}
  /\ hit = {}
  /\ stoppedAtEnd = {}
  /\ ended = {}
  /\ saved = {}
  /\ intent = FALSE
  /\ intentFor = 0
  /\ logOpen = FALSE
  /\ logHost = 0
  /\ logHolds = {}
  /\ logMarked = FALSE
  /\ marked = {}
  /\ markedFor = 0
  /\ synced = 0
  /\ flag = FALSE
  /\ notice = [t \in Ids |-> "none"]
  /\ crashed = FALSE
  /\ resumed = {}
  /\ lostMatch = FALSE

Fresh == next <= MaxTurns

\* A cancel of the running turn, kept in its log (D108).
CancelRunning ==
  /\ hit' = hit \cup {running}
  /\ intent' = TRUE
  /\ intentFor' = running

(***************************************************************************)
(* A work's start                                                          *)
(***************************************************************************)

\* The slot lets the start begin unless a stop came first.
Begin(w) ==
  /\ phase[w] = "idle"
  /\ phase' = [phase EXCEPT ![w] = IF stopped[w] THEN "failed" ELSE "building"]
  /\ since' = [since EXCEPT ![w] = begun]
  /\ UNCHANGED <<next, owner, prompt, stopped, pending, closed>>
  /\ UNCHANGED <<worker, log, mark, ends, notice, resumed>>

\* The start builds the work's prompt, which names its turn before the worker
\* can take it; a stop that came while it built stops that turn.
Name(w) ==
  /\ phase[w] = "building"
  /\ Fresh
  /\ next' = next + 1
  /\ owner' = [owner EXCEPT ![next] = w]
  /\ prompt' = [prompt EXCEPT ![w] = next]
  /\ phase' = [phase EXCEPT ![w] = "named"]
  /\ set' = IF Bug /= "counted" /\ stopped[w] THEN set \cup {next} ELSE set
  /\ UNCHANGED <<since, stopped, pending, closed, queue, running, begun, latch,
                 hit, intent, intentFor>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

Enqueue(w) ==
  /\ phase[w] = "named"
  /\ ~closed
  /\ queue' = Append(queue, prompt[w])
  /\ phase' = [phase EXCEPT ![w] = "queued"]
  /\ UNCHANGED <<next, owner, since, prompt, stopped, pending, closed, running,
                 begun, latch, set, hit, intent, intentFor>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* The start fails before its prompt is queued, and the slot detaches: a
\* stop of the turn no take will read is forgotten (`detachWorker`).
Fail(w) ==
  /\ phase[w] \in {"building", "named"}
  /\ phase' = [phase EXCEPT ![w] = "failed"]
  /\ set' = set \ {prompt[w]}
  /\ UNCHANGED <<next, owner, since, prompt, stopped, pending, closed, queue,
                 running, begun, latch, hit, intent, intentFor>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* A turn no work owns: the person's own, or a report from the child's own
\* child.
Other ==
  /\ Fresh
  /\ ~closed
  /\ next' = next + 1
  /\ queue' = Append(queue, next)
  /\ UNCHANGED <<owner, since, phase, prompt, stopped, pending, closed, running,
                 begun, latch, set, hit, intent, intentFor>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

(***************************************************************************)
(* The worker                                                              *)
(***************************************************************************)

\* The worker takes the next turn, which begins stopped when its stop came
\* first, and its first write reaches the session's log turn. A log turn a
\* failed commit left open is continued when the turn's writes match it
\* (`continues`), and then belongs to this turn; otherwise it is superseded
\* and the turn opens its own. stale_label: the continued log turn keeps
\* naming the turn before. supersede_earlier_host: it is superseded even
\* when the writes match.
Take(continues) ==
  /\ running = 0
  /\ queue /= <<>>
  /\ LET t == Head(queue)
         stops == IF Bug = "counted" THEN latch ELSE t \in set
         keeps == logOpen /\ continues /\ Bug /= "supersede_earlier_host"
     IN /\ running' = t
        /\ queue' = Tail(queue)
        /\ set' = set \ {t}
        /\ latch' = FALSE
        /\ begun' = begun + 1
        /\ hit' = IF stops THEN hit \cup {t} ELSE hit
        /\ intent' = stops
        /\ intentFor' = IF stops THEN t ELSE 0
        /\ flag' = FALSE
        /\ logOpen' = TRUE
        /\ logHost' = IF keeps /\ Bug = "stale_label" THEN logHost ELSE t
        /\ logHolds' = IF keeps THEN logHolds \cup {t} ELSE {t}
        /\ logMarked' = IF keeps THEN logMarked ELSE FALSE
        /\ lostMatch' = (lostMatch \/ (logOpen /\ continues /\ ~keeps))
  /\ UNCHANGED <<works, marked, markedFor, synced, stoppedAtEnd, ended, saved, notice, resumed>>

\* The running turn ends, and the loop saves its end, which closes the log
\* turn, or fails to, which leaves it open.
Finish(save) ==
  /\ running /= 0
  /\ ended' = ended \cup {running}
  /\ saved' = IF save THEN saved \cup {running} ELSE saved
  /\ stoppedAtEnd' = IF owner[running] /= None /\ stopped[owner[running]]
                       THEN stoppedAtEnd \cup {running} ELSE stoppedAtEnd
  /\ logOpen' = IF save THEN FALSE ELSE logOpen
  /\ running' = 0
  /\ UNCHANGED <<works, queue, begun, latch, set, hit, intent, intentFor>>
  /\ UNCHANGED <<logHost, logHolds, logMarked, mark, notice, resumed, lostMatch>>

(***************************************************************************)
(* Cancels                                                                 *)
(***************************************************************************)

\* The parent's stop of work w. The design is one locked step: it cancels
\* the work's turn while it runs, or makes it begin stopped. split_stop:
\* the stop only reads that its turn runs, and acts later (StopAct).
Stop(w) ==
  /\ ~stopped[w]
  /\ stopped' = [stopped EXCEPT ![w] = TRUE]
  /\ IF Bug = "counted"
       THEN /\ UNCHANGED pending
            /\ IF phase[w] \in {"building", "named", "queued"}
                 THEN IF begun = since[w]
                        THEN /\ latch' = TRUE
                             /\ UNCHANGED <<hit, set, intent, intentFor>>
                        ELSE IF running /= 0
                               THEN /\ CancelRunning
                                    /\ UNCHANGED <<latch, set>>
                               ELSE UNCHANGED <<latch, hit, set, intent, intentFor>>
                 ELSE UNCHANGED <<latch, hit, set, intent, intentFor>>
       ELSE IF phase[w] \in {"named", "queued"} /\ prompt[w] \notin ended
              THEN IF running = prompt[w]
                     THEN IF Bug = "split_stop"
                            THEN /\ pending' = [pending EXCEPT ![w] = TRUE]
                                 /\ UNCHANGED <<latch, hit, set, intent, intentFor>>
                            ELSE /\ CancelRunning
                                 /\ UNCHANGED <<latch, set, pending>>
                     ELSE /\ set' = set \cup {prompt[w]}
                          /\ UNCHANGED <<latch, hit, intent, intentFor, pending>>
              ELSE UNCHANGED <<latch, hit, set, intent, intentFor, pending>>
  /\ UNCHANGED <<next, owner, since, phase, prompt, closed, queue, running, begun>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* split_stop: the stop that saw its turn run cancels the turn that runs now,
\* and sets the durable intent with no lock (`noteDurableCancel`).
StopAct(w) ==
  /\ pending[w]
  /\ pending' = [pending EXCEPT ![w] = FALSE]
  /\ IF running /= 0
       THEN CancelRunning
       ELSE /\ intent' = TRUE
            /\ intentFor' = prompt[w]
            /\ UNCHANGED hit
  /\ UNCHANGED <<next, owner, since, phase, prompt, stopped, closed, queue,
                 running, begun, latch, set>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* untargeted_poll: the slot's wait for the run, every 50 ms while the
\* work's stop flag is set and the run has not settled, cancels whatever
\* turn runs (`waitForCompletion`). The design has no such poll: the stop
\* itself reaches the work's turn.
Poll(w) ==
  /\ Bug = "untargeted_poll"
  /\ stopped[w]
  /\ phase[w] \in {"named", "queued"}
  /\ prompt[w] \notin ended
  /\ running /= 0
  /\ hit' = hit \cup {running}
  /\ UNCHANGED <<works, queue, running, begun, latch, set, intent, intentFor>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* The parent closes the child: every turn of it ends, and what waits is
\* dropped.
Close ==
  /\ ~closed
  /\ closed' = TRUE
  /\ stopped' = [w \in Works |-> TRUE]
  /\ queue' = <<>>
  /\ set' = {}
  /\ IF running /= 0 THEN CancelRunning ELSE UNCHANGED <<hit, intent, intentFor>>
  /\ UNCHANGED <<next, owner, since, phase, prompt, pending, running, begun, latch>>
  /\ UNCHANGED <<log, mark, ends, notice, resumed>>

\* The person's Esc on the child's screen names the turn it shows, which
\* runs, and says "Cancelling".
Esc ==
  /\ running /= 0
  /\ notice[running] = "none"
  /\ notice' = [notice EXCEPT ![running] = "cancelling"]
  /\ intent' = TRUE
  /\ intentFor' = running
  /\ UNCHANGED <<works, queue, running, begun, latch, set, hit>>
  /\ UNCHANGED <<log, mark, ends, resumed>>

(***************************************************************************)
(* The mark, the notice, and a crash                                       *)
(***************************************************************************)

\* The session's marker writes and syncs the open log turn's cancel mark,
\* named by the host turn that log turn belongs to.
MarkSync ==
  /\ intent
  /\ logOpen
  /\ ~logMarked
  /\ logMarked' = TRUE
  /\ marked' = marked \cup logHolds
  /\ markedFor' = intentFor
  /\ synced' = logHost
  /\ flag' = TRUE
  /\ UNCHANGED <<works, worker, logOpen, logHost, logHolds, ends, notice, resumed>>

\* The loop says "Cancelled" once the turn's end is saved or its own mark
\* is synced.
Settle(t) ==
  /\ notice[t] = "cancelling"
  /\ t \in saved \/ (IF Bug = "unlabeled_mark" THEN flag ELSE synced = t)
  /\ notice' = [notice EXCEPT ![t] = "cancelled"]
  /\ UNCHANGED <<works, worker, log, mark, ends, resumed>>

\* fx dies. The next launch resumes the open log turn unless its mark keeps
\* its cancel.
Crash ==
  /\ crashed' = TRUE
  /\ resumed' = IF logOpen /\ ~logMarked THEN logHolds ELSE {}
  /\ UNCHANGED <<works, worker, log, mark, ends, notice>>

Next ==
  /\ ~crashed
  /\ \/ Crash
     \/ /\ UNCHANGED crashed
        /\ \/ \E w \in Works : Begin(w) \/ Name(w) \/ Enqueue(w) \/ Fail(w) \/ Stop(w)
                               \/ StopAct(w) \/ Poll(w)
           \/ Other \/ Close \/ Esc \/ MarkSync
           \/ \E continues \in BOOLEAN : Take(continues)
           \/ \E save \in BOOLEAN : Finish(save)
           \/ \E t \in Ids : Settle(t)

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Properties                                                              *)
(***************************************************************************)

\* Fact 1, 3: a stop reaches only its own work's turn; a close, the child's.
StopOnlyItsTurn ==
  \A t \in hit : closed \/ (owner[t] /= None /\ stopped[owner[t]])

\* Fact 1: a turn that ended while its work was stopped got the stop.
StopReachesItsTurn ==
  \A t \in stoppedAtEnd : t \in hit

\* Fact 4: "Cancelled" only for a turn whose cancel is kept
\* (`tests/tla/recovery/Resume.tla` ShownCancelKept).
ShownCancelKept ==
  \A t \in Ids : notice[t] = "cancelled" => t \in saved \cup marked

\* Fact 4: the synced mark names the turn whose cancel it keeps.
SyncedMarkNamesItsTurn ==
  synced /= 0 => synced = markedFor

\* Fact 5: a log turn whose next writes match is continued, never dropped.
MatchingTurnContinues == ~lostMatch

\* Fact 6: a turn the screen said "Cancelled" for never resumes.
CancelledNeverResumes ==
  \A t \in resumed : notice[t] /= "cancelled"

=============================================================================
