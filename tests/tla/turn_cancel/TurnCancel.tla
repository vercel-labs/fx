----------------------------- MODULE TurnCancel -----------------------------
(***************************************************************************)
(* The whole cancel and stop flow of one agent's turns, with failed saves. *)
(* `design/DESIGN.md` gives the goal, the facts, and the two designs.      *)
(*                                                                         *)
(* One agent's worker runs turns one at a time: the parent's works' turns, *)
(* the person's own, and reports. The parent stops a work or closes the    *)
(* agent; the person presses Esc on the running turn or switches session.  *)
(* The worker takes and begins each turn, and the turn sends requests. The *)
(* session keeps log turns: a turn's first write opens one, its commit     *)
(* closes it, and the marker writes a cancel mark into it. Every write can *)
(* fail (out of memory, a full disk). fx can crash; the next launch        *)
(* resumes the open log turn unless a mark keeps its cancel. The screen    *)
(* says "Cancelling" at a cancel and "Cancelled" when it may.              *)
(*                                                                         *)
(* Design "a", owned log turns: every log turn has one owner turn; another *)
(* turn's write closes it and opens its own, never continues it; a cancel  *)
(* names its turn, lands in one locked step, and a kept cancel is a mark   *)
(* request for that turn, written only into that turn's own log turn.      *)
(* "Cancelled" shows once the turn can never resume: its end, its mark, or *)
(* the close of its log turn is on disk.                                   *)
(*                                                                         *)
(* Design "b", hand-over: as #5232 left it with its review's guards: a     *)
(* later turn whose writes match continues an open log turn and takes it   *)
(* over once the write landed, never a marked one, and the marker marks    *)
(* the open log turn only for its owner's cancel.                          *)
(*                                                                         *)
(* Each Bug value is one old behavior, from the review that found it. A    *)
(* config with that value must break the rule named for it in check.sh.   *)
(*                                                                         *)
(* A full disk (`design/SPACE.md`). With Full, the disk can fill at any    *)
(* step, and from then on it refuses every write that needs a new block.   *)
(* Space "today": a refused write marks the session failed (D40), so the  *)
(* cancel's mark never lands. Space "reserved": the log keeps a reserve   *)
(* of allocated blocks past its end; a write that cannot first extend the *)
(* reserve is refused before it touches the file, and the mark of the     *)
(* open log turn still lands, in the reserve.                             *)
(*                                                                         *)
(* #5620's deep review found three places where fx did not do what this    *)
(* model assumed, so the model now has them: the screen's notice writes   *)
(* "Cancelled" on rows (Settle, ext.on), a turn's reopening write is two  *)
(* steps with a cancel between them (RewriteBegin, RewriteLand), and side *)
(* writers put items into the open log turn (SideWrite).                  *)
(*                                                                         *)
(* #5962's deep review found that the screen can lose a notice: a press    *)
(* that cancelled no turn kept a notice for "no turn", and only one        *)
(* earlier notice could wait below a later turn. So the model keeps the    *)
(* screen's notices (Begins, EscNoTurn, ext.lost): NoticeKept says none   *)
(* is lost before it settles, and HeldNoticesSettle that each names a turn.*)
(*                                                                         *)
(* #6052's deep review found that an earlier turn's notice wrote           *)
(* "Cancelled" below the later turn and left its own line saying           *)
(* "Cancelling…". A notice on a line of its own now says it on that line,  *)
(* wherever later lines put it; a notice on tool rows still writes below   *)
(* (Esc's kind, NoticeLineSettles). That line stays pinned, which holds    *)
(* every later line out of scrollback, so the screen releases the pin once *)
(* the later turn that moved the notice below ended (Release,              *)
(* NoticePinBounded), and a released line is never rewritten               *)
(* (NoticeOnScreenLine): its notice writes below.                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Works,     \* the parent's works for the agent
  MaxTurns,  \* how many turns the worker is given at most
  Design,    \* "a" or "b"
  Faults,    \* whether a write can fail (out of memory, a full disk)
  Full,      \* whether the disk can fill and stay full
  Space,     \* "today", or "reserved": the log keeps a reserve for the mark
  Pins,      \* whether the model tracks each notice's kind and line pin (Release)
  Bug        \* "none", or one old behavior

Bugs == {"none",
  \* #4562's review
  "flag_cleared_at_begin",   \* a stop before the take sets the worker's flag, which the take clears
  "cancelled_when_done",     \* "Cancelled" once the worker is done, before the end is saved
  "notice_survives_switch",  \* a notice of the old session settles on the new session's screen
  \* #4863's review
  "failed_end_counts",       \* a failed or dropped save of the end counts as saved
  "retake_after_begin",      \* a stop before the take is applied again only after the turn began
  \* #4922's review
  "counted",                 \* a stop latches "the next turn" by a count of turns begun
  "unlabeled_mark",          \* one synced flag that each take clears
  \* #5089's review
  "untargeted_poll",         \* the slot's wait cancels whatever turn runs
  "split_stop",              \* the stop reads that its turn runs, then cancels after the lock
  "stale_label",             \* a continued log turn keeps naming the turn before
  \* #5232's review
  "continue_marked",         \* a later turn continues a log turn that carries a mark
  "mark_before_own_write",   \* the marker marks the open log turn for a turn that has not written yet
  "adopt_before_write",      \* the open log turn takes the later turn's name before its write landed
  \* found while building design a
  "final_kept_at_reopen",    \* a turn whose log turn a late commit closed stays final as it opens a new one
  \* design/SPACE.md, ways the reserve can go wrong
  "poison_on_refusal",       \* a write refused before it touched the file still marks the session failed
  "reserve_after_write",     \* a write lands in the reserve, and the new reserve after it is refused
  \* #5620's deep review
  "notice_final_first",      \* the notice asks "final?" before "a later turn began?", and writes on its rows
  "clear_final_after_write", \* a reopened turn stops being final only once its opening write landed
  "side_write_any_owner",    \* a side writer puts its turn's item into another turn's open log turn
  \* #5962's deep review
  "no_turn_notice",          \* a press that cancelled no turn keeps a notice, in a one-notice slot
  "one_closing_slot",        \* one earlier notice waits below a later turn; a second is lost
  \* #5918's deep review
  "mark_takes_records",      \* a live session's lone mark takes the compaction records that wait
  \* #6052's deep review
  "notice_below",            \* an earlier line notice writes below, and its own line stays "Cancelling"
  \* found while building its fix
  "pin_held",                \* a waiting notice's pin is never released
  "settle_released"}         \* a released line is rewritten in place

ASSUME /\ Design \in {"a", "b"} /\ Faults \in BOOLEAN /\ Bug \in Bugs
       /\ Full \in BOOLEAN /\ Space \in {"today", "reserved"} /\ Pins \in BOOLEAN

\* What a write can come to.
Outcomes == IF Faults THEN BOOLEAN ELSE {TRUE}

Ids == 1..MaxTurns
None == "none"

VARIABLES
  next, owner, sessOf,          \* fresh id; each turn's work (or None); its session
  phase, prompt, stopped, closed, pending,  \* the works' starts, and the parent's stops
  queue, running, flag,         \* the worker: queue, running turn, its cancel flag
  begun, latch, since, retake,  \* old designs' state (counted, retake_after_begin)
  set,                          \* the worker's stopped turns, for their take
  hit, stoppedAtEnd, sent,      \* stops that reached a turn; turns that ended stopped; a send after a stop
  wantStop, wantKept,           \* the turns a stop, close or Esc named; those whose cancel the log keeps
  markReq,                      \* design a: the turns whose mark is asked for
  intent, intentFor,            \* design b: the one intent flag, and the turn it was set for
  wrote,                        \* the running turn has tried its first write
  logOpen, logOwner, logHolds, logMarked,   \* the session's open log turn
  final,                        \* the turns that can never resume: their end, mark, or close is on disk
  marked, ack, flagAck,         \* turns a synced mark keeps; turns the screen was told were marked
  ended, saved,                 \* the turns that ended, and those whose end was reported saved
  owed,                         \* design a: ended turns whose end the loop saves later
  notice, shownOn, scr,         \* the screen's notices, where each showed "Cancelled", the session on screen
  crashed, resumed,
  disk,   \* full: it refuses new blocks; poisoned: D40 marked the session
          \* failed; reserve: the log's reserve is whole; triedFull: the
          \* turns whose mark the full disk refused; due: compaction records
          \* wait for the next write to take them
  ext     \* lastBegun: the turn that began last; on: where each "Cancelled" was
          \* written; opening, openingMark: a reopening write in flight, and
          \* whether it carries its turn's mark; lost: the turns whose notice
          \* the screen dropped while it said "Cancelling"; noTurnSlot,
          \* noTurnParked: no_turn_notice's notice of no turn, on the screen's
          \* slot or below a later turn; line: the notices on a line of their
          \* own; pin: those whose line is still pinned; after: the later turn
          \* whose begin moved each notice below it

core == <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
          running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
          sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
          logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
          saved, notice, shownOn, scr, crashed, resumed, owed>>

vars == <<core, disk, ext>>

TypeOK ==
  /\ next \in 1..(MaxTurns + 1)
  /\ owner \in [Ids -> Works \cup {None}]
  /\ running \in 0..MaxTurns
  /\ logOwner \in 0..MaxTurns
  /\ logHolds \subseteq Ids
  /\ notice \in [Ids -> {"none", "cancelling", "cancelled"}]
  /\ disk \in [full : BOOLEAN, poisoned : BOOLEAN, reserve : BOOLEAN, triedFull : SUBSET Ids,
              due : BOOLEAN]
  /\ ext \in [lastBegun : 0..MaxTurns, on : [Ids -> {"none", "own", "below", "later", "stuck", "rewrote"}],
             opening : 0..MaxTurns, openingMark : BOOLEAN, lost : SUBSET Ids,
             noTurnSlot : BOOLEAN, noTurnParked : BOOLEAN,
             line : SUBSET Ids, pin : SUBSET Ids, after : [Ids -> 0..MaxTurns]]

Init ==
  /\ next = 1 /\ owner = [t \in Ids |-> None] /\ sessOf = [t \in Ids |-> 0]
  /\ phase = [w \in Works |-> "idle"] /\ prompt = [w \in Works |-> 0]
  /\ stopped = [w \in Works |-> FALSE] /\ closed = FALSE
  /\ pending = [w \in Works |-> FALSE]
  /\ queue = <<>> /\ running = 0 /\ flag = FALSE
  /\ begun = 0 /\ latch = FALSE /\ since = [w \in Works |-> 0] /\ retake = 0
  /\ set = {} /\ hit = {} /\ stoppedAtEnd = {} /\ sent = FALSE
  /\ wantStop = {} /\ wantKept = {} /\ markReq = {}
  /\ intent = FALSE /\ intentFor = 0 /\ wrote = FALSE
  /\ logOpen = FALSE /\ logOwner = 0 /\ logHolds = {} /\ logMarked = FALSE
  /\ final = {} /\ marked = {} /\ ack = {} /\ flagAck = FALSE
  /\ ended = {} /\ saved = {}
  /\ notice = [t \in Ids |-> "none"] /\ shownOn = [t \in Ids |-> 0] /\ scr = 0
  /\ crashed = FALSE /\ resumed = {} /\ owed = {}
  /\ disk = [full |-> FALSE, poisoned |-> FALSE, reserve |-> FALSE, triedFull |-> {}, due |-> FALSE]
  /\ ext = [lastBegun |-> 0, on |-> [t \in Ids |-> "none"], opening |-> 0, openingMark |-> FALSE,
            lost |-> {}, noTurnSlot |-> FALSE, noTurnParked |-> FALSE,
            line |-> {}, pin |-> {}, after |-> [t \in Ids |-> 0]]

Fresh == next <= MaxTurns

\* A kept cancel of the running turn lands with the cancel, in one step:
\* design a asks the session for that turn's mark; design b sets the flag.
KeepRunning ==
  /\ markReq' = IF Design = "a" THEN markReq \cup {running} ELSE markReq
  /\ intent' = IF Design = "b" THEN TRUE ELSE intent
  /\ intentFor' = IF Design = "b" THEN running ELSE intentFor

\* The worker's cancel of the running turn, kept in its log.
CancelRunning ==
  /\ flag' = TRUE
  /\ hit' = hit \cup {running}
  /\ KeepRunning

(***************************************************************************)
(* A work's start, and other turns                                         *)
(***************************************************************************)

Begin(w) ==
  /\ phase[w] = "idle"
  /\ phase' = [phase EXCEPT ![w] = IF stopped[w] THEN "failed" ELSE "building"]
  /\ since' = [since EXCEPT ![w] = begun]
  /\ UNCHANGED <<next, owner, sessOf, prompt, stopped, closed, pending, queue, running,
                 flag, begun, latch, retake, set, hit, stoppedAtEnd, sent, wantStop,
                 wantKept, markReq, intent, intentFor, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

\* The start names the work's turn before the worker can take it; a stop
\* that came while it built stops that turn at its take.
Name(w) ==
  /\ phase[w] = "building" /\ Fresh
  /\ next' = next + 1
  /\ owner' = [owner EXCEPT ![next] = w]
  /\ sessOf' = [sessOf EXCEPT ![next] = scr]
  /\ prompt' = [prompt EXCEPT ![w] = next]
  /\ phase' = [phase EXCEPT ![w] = "named"]
  /\ set' = IF Bug /= "counted" /\ stopped[w] THEN set \cup {next} ELSE set
  /\ wantStop' = IF stopped[w] THEN wantStop \cup {next} ELSE wantStop
  /\ wantKept' = IF stopped[w] THEN wantKept \cup {next} ELSE wantKept
  /\ UNCHANGED <<stopped, closed, pending, queue, running, flag, begun, latch, since,
                 retake, hit, stoppedAtEnd, sent, markReq, intent, intentFor, wrote,
                 logOpen, logOwner, logHolds, logMarked, final, marked, ack, flagAck,
                 ended, saved, notice, shownOn, scr, crashed, resumed, owed>>

Enqueue(w) ==
  /\ phase[w] = "named" /\ ~closed
  /\ queue' = Append(queue, prompt[w])
  /\ phase' = [phase EXCEPT ![w] = "queued"]
  /\ UNCHANGED <<next, owner, sessOf, prompt, stopped, closed, pending, running, flag,
                 begun, latch, since, retake, set, hit, stoppedAtEnd, sent, wantStop,
                 wantKept, markReq, intent, intentFor, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

\* The start fails before the queue; the slot forgets the stop of its turn.
Fail(w) ==
  /\ phase[w] \in {"building", "named"}
  /\ phase' = [phase EXCEPT ![w] = "failed"]
  /\ set' = set \ {prompt[w]}
  /\ UNCHANGED <<next, owner, sessOf, prompt, stopped, closed, pending, queue, running,
                 flag, begun, latch, since, retake, hit, stoppedAtEnd, sent, wantStop,
                 wantKept, markReq, intent, intentFor, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

\* The person's own turn, or a report.
Other ==
  /\ Fresh /\ ~closed
  /\ next' = next + 1
  /\ sessOf' = [sessOf EXCEPT ![next] = scr]
  /\ queue' = Append(queue, next)
  /\ UNCHANGED <<owner, phase, prompt, stopped, closed, pending, running, flag, begun,
                 latch, since, retake, set, hit, stoppedAtEnd, sent, wantStop,
                 wantKept, markReq, intent, intentFor, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

(***************************************************************************)
(* The worker                                                              *)
(***************************************************************************)

\* The take begins the next turn, stopped when its stop came first.
\* flag_cleared_at_begin: the stop set the worker's flag, which the take
\* clears. retake_after_begin: the take clears it, and the stop is applied
\* again after the turn began (Reapply). counted: the stop latched by count.
Take ==
  /\ running = 0 /\ queue /= <<>>
  /\ LET t == Head(queue)
         stops == CASE Bug = "counted" -> latch
                    [] Bug \in {"flag_cleared_at_begin", "retake_after_begin"} -> FALSE
                    [] OTHER -> t \in set
     IN /\ running' = t
        /\ queue' = Tail(queue)
        /\ set' = set \ {t}
        /\ retake' = IF Bug = "retake_after_begin" /\ t \in set THEN t ELSE 0
        /\ latch' = FALSE
        /\ begun' = begun + 1
        /\ flag' = stops
        /\ hit' = IF stops THEN hit \cup {t} ELSE hit
        /\ markReq' = IF Design = "a" /\ stops THEN markReq \cup {t} ELSE markReq
        /\ intent' = IF Design = "b" THEN stops ELSE intent
        /\ intentFor' = IF Design = "b" THEN (IF stops THEN t ELSE 0) ELSE intentFor
        /\ flagAck' = FALSE
        /\ wrote' = FALSE
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, since,
                 stoppedAtEnd, sent, wantStop, wantKept, logOpen, logOwner, logHolds,
                 logMarked, final, marked, ack, ended, saved, notice, shownOn, scr,
                 crashed, resumed, owed>>

\* retake_after_begin: the stop reaches the turn that began without it.
Reapply ==
  /\ retake /= 0 /\ running = retake
  /\ retake' = 0
  /\ CancelRunning
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, begun, latch, since, set, stoppedAtEnd, sent, wantStop,
                 wantKept, wrote, logOpen, logOwner, logHolds, logMarked, final,
                 marked, ack, flagAck, ended, saved, notice, shownOn, scr, crashed,
                 resumed, owed>>

\* The running turn sends a model request unless its cancel flag is set.
Send ==
  /\ running /= 0 /\ ~flag
  /\ sent' = (sent \/ running \in wantStop)
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
                 saved, notice, shownOn, scr, crashed, resumed, owed>>

\* The running turn's first write reaches the session, and lands (ok) or
\* fails. Design a: a log turn another turn owns is closed in the same write,
\* which then opens this turn's own; a mark asked for this turn goes in with
\* it. Design b: a turn whose writes match (continues) takes over the open
\* log turn once the write landed, never a marked one.
FirstWrite(ok, continues) ==
  /\ running /= 0 /\ ~wrote
  /\ wrote' = TRUE
  /\ LET t == running
         other == logOpen /\ logOwner /= t
         takesOver == Design = "b" /\ other /\ continues
                      /\ (~logMarked \/ Bug = "continue_marked")
     IN IF ~ok
        THEN /\ logOwner' = IF Bug = "adopt_before_write" /\ takesOver THEN t ELSE logOwner
             /\ UNCHANGED <<logOpen, logHolds, logMarked, final, marked, ack>>
        ELSE IF takesOver
        THEN /\ logOwner' = IF Bug = "stale_label" THEN logOwner ELSE t
             /\ logHolds' = logHolds \cup {t}
             /\ UNCHANGED <<logOpen, logMarked, final, marked, ack>>
        ELSE IF logOpen /\ logOwner = t
        THEN UNCHANGED <<logOpen, logOwner, logHolds, logMarked, final, marked, ack>>
        ELSE /\ final' = (IF other THEN final \cup logHolds ELSE final)
                          \cup (IF Design = "a" /\ t \in markReq THEN {t} ELSE {})
             /\ logOpen' = TRUE
             /\ logOwner' = t
             /\ logHolds' = {t}
             /\ logMarked' = (Design = "a" /\ t \in markReq)
             /\ marked' = IF Design = "a" /\ t \in markReq THEN marked \cup {t} ELSE marked
             /\ ack' = IF Design = "a" /\ t \in markReq THEN ack \cup {t} ELSE ack
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, flagAck, ended,
                 saved, notice, shownOn, scr, crashed, resumed, owed>>

\* The running turn ends, and the loop saves its end (ok) or fails to. A
\* saved end closes the turn's own log turn, or writes the turn whole and
\* closes the other turn's log turn with it. A failed save leaves the log
\* as it was. failed_end_counts: the screen hears "saved" either way.
Finish(ok) ==
  /\ running /= 0 /\ wrote
  /\ LET t == running IN
     /\ ended' = ended \cup {t}
     /\ saved' = IF ok \/ Bug = "failed_end_counts" THEN saved \cup {t} ELSE saved
     /\ stoppedAtEnd' = IF owner[t] /= None /\ stopped[owner[t]] THEN stoppedAtEnd \cup {t} ELSE stoppedAtEnd
     /\ final' = IF ok THEN final \cup {t} \cup (IF logOpen THEN logHolds ELSE {}) ELSE final
     /\ logOpen' = IF ok THEN FALSE ELSE logOpen
     /\ running' = 0
     /\ flag' = FALSE
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 begun, latch, since, retake, set, hit, sent, wantStop, wantKept,
                 markReq, intent, intentFor, wrote, logOwner, logHolds, logMarked,
                 marked, ack, flagAck, notice, shownOn, scr, crashed, resumed, owed>>

\* Design a: the running turn ends, and the loop saves its end later, as a
\* commit gate that timed out lets the next turn begin first
\* (`WorkerRuntime.commit_gate_limit_ms`).
End ==
  /\ Design = "a" /\ running /= 0 /\ wrote
  /\ LET t == running IN
     /\ ended' = ended \cup {t}
     /\ owed' = owed \cup {t}
     /\ stoppedAtEnd' = IF owner[t] /= None /\ stopped[owner[t]] THEN stoppedAtEnd \cup {t} ELSE stoppedAtEnd
     /\ running' = 0
     /\ flag' = FALSE
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 begun, latch, since, retake, set, hit, sent, wantStop, wantKept,
                 markReq, intent, intentFor, wrote, logOpen, logOwner, logHolds,
                 logMarked, final, marked, ack, flagAck, saved, notice, shownOn, scr,
                 crashed, resumed>>

\* Design a: the loop saves turn t's owed end, which names t. It closes the
\* open log turn, whoever owns it, and writes t whole and closed; a failed
\* save leaves the log as it was.
Save(t, ok) ==
  /\ t \in owed
  /\ owed' = owed \ {t}
  /\ saved' = IF ok THEN saved \cup {t} ELSE saved
  /\ final' = IF ok THEN final \cup {t} \cup (IF logOpen THEN logHolds ELSE {}) ELSE final
  /\ logOpen' = IF ok THEN FALSE ELSE logOpen
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote,
                 logOwner, logHolds, logMarked, marked, ack, flagAck, ended, notice,
                 shownOn, scr, crashed, resumed>>

\* Design a: the running turn writes again after another turn's write closed
\* its log turn, and opens a new one, with its mark when one was asked for.
\* Unmarked, a launch can resume it again, so it is not final any more,
\* unless final_kept_at_reopen. The write is two steps, as in the code: the
\* opening batch reads whether the mark was asked for, then lands, and a
\* cancel can come between them. So the turn stops being final in the first
\* step, before the batch is written, unless clear_final_after_write; a
\* batch that carries the mark keeps it final, since neither its landing nor
\* its loss lets a launch resume the turn. The code clears the flag, then
\* reads the mark, then sets the flag again for a marked batch: a cancel in
\* between finds the turn not final, or its mark in the batch.
RewriteBegin ==
  /\ Design = "a" /\ running /= 0 /\ wrote /\ ~logOpen /\ ext.opening = 0
  /\ LET m == running \in markReq IN
     /\ ext' = [ext EXCEPT !.opening = running, !.openingMark = m]
     /\ final' = IF Bug \in {"clear_final_after_write", "final_kept_at_reopen"} \/ m THEN final
                 ELSE final \ {running}
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

RewriteLand(ok) ==
  /\ ext.opening /= 0 /\ running = ext.opening
  /\ LET t == ext.opening
         m == ext.openingMark
     IN IF ~ok
        THEN UNCHANGED <<logOpen, logOwner, logHolds, logMarked, final, marked, ack>>
        ELSE /\ logOpen' = TRUE
             /\ logOwner' = t
             /\ logHolds' = {t}
             /\ logMarked' = m
             /\ marked' = IF m THEN marked \cup {t} ELSE marked
             /\ ack' = IF m THEN ack \cup {t} ELSE ack
             /\ final' = IF m THEN final \cup {t}
                          ELSE IF Bug = "final_kept_at_reopen" THEN final
                          ELSE final \ {t}
  /\ ext' = [ext EXCEPT !.opening = 0, !.openingMark = FALSE]
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, ended,
                 saved, flagAck, notice, shownOn, scr, crashed, resumed, owed>>

\* A side writer of the running turn, such as its request's recovery record,
\* a bridge call, the yield marker, or a model recovery status, writes an item
\* into the open log turn. The owner gate lets it in only when the running
\* turn owns that log turn, where its content already is; side_write_any_owner
\* lets it into another turn's. A failed write (ok FALSE) leaves the log as it
\* was.
SideWrite(ok) ==
  /\ running /= 0 /\ logOpen /\ ext.opening = 0
  /\ logOwner = running \/ Bug = "side_write_any_owner"
  /\ logHolds' = IF ok THEN logHolds \cup {running} ELSE logHolds
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

(***************************************************************************)
(* Cancels                                                                 *)
(***************************************************************************)

\* The parent's stop of work w names the work's turn. counted and
\* split_stop are the old ways it found that turn.
Stop(w) ==
  /\ ~stopped[w]
  /\ stopped' = [stopped EXCEPT ![w] = TRUE]
  /\ LET named == phase[w] \in {"named", "queued"} /\ prompt[w] \notin ended
         t == prompt[w]
     IN /\ wantStop' = IF named THEN wantStop \cup {t} ELSE wantStop
        /\ wantKept' = IF named THEN wantKept \cup {t} ELSE wantKept
        /\ IF Bug = "counted"
             THEN /\ UNCHANGED pending
                  /\ IF phase[w] \in {"building", "named", "queued"}
                       THEN IF begun = since[w]
                              THEN /\ latch' = TRUE
                                   /\ UNCHANGED <<flag, hit, set, markReq, intent, intentFor>>
                              ELSE IF running /= 0
                                     THEN /\ CancelRunning
                                          /\ UNCHANGED <<latch, set>>
                                     ELSE UNCHANGED <<latch, flag, hit, set, markReq, intent, intentFor>>
                       ELSE UNCHANGED <<latch, flag, hit, set, markReq, intent, intentFor>>
           ELSE IF named /\ running = t
             THEN IF Bug = "split_stop"
                    THEN /\ pending' = [pending EXCEPT ![w] = TRUE]
                         /\ UNCHANGED <<latch, flag, hit, set, markReq, intent, intentFor>>
                    ELSE /\ CancelRunning
                         /\ UNCHANGED <<latch, set, pending>>
           ELSE IF named
             THEN /\ set' = set \cup {t}
                  /\ UNCHANGED <<latch, flag, hit, markReq, intent, intentFor, pending>>
           ELSE UNCHANGED <<latch, flag, hit, set, markReq, intent, intentFor, pending>>
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, closed, queue, running, begun,
                 since, retake, stoppedAtEnd, sent, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

\* split_stop: the stop that saw its turn run cancels the turn that runs now.
StopAct(w) ==
  /\ pending[w]
  /\ pending' = [pending EXCEPT ![w] = FALSE]
  /\ IF running /= 0 THEN CancelRunning ELSE UNCHANGED <<flag, hit, markReq, intent, intentFor>>
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, queue, running,
                 begun, latch, since, retake, set, stoppedAtEnd, sent, wantStop,
                 wantKept, wrote, logOpen, logOwner, logHolds, logMarked, final,
                 marked, ack, flagAck, ended, saved, notice, shownOn, scr, crashed,
                 resumed, owed>>

\* untargeted_poll: the slot's wait cancels whatever turn runs.
Poll(w) ==
  /\ Bug = "untargeted_poll"
  /\ stopped[w] /\ phase[w] \in {"named", "queued"} /\ prompt[w] \notin ended
  /\ running /= 0
  /\ flag' = TRUE /\ hit' = hit \cup {running}
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, begun, latch, since, retake, set, stoppedAtEnd, sent,
                 wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
                 saved, notice, shownOn, scr, crashed, resumed, owed>>

\* The parent closes the agent: every turn ends, what waits is dropped.
Close ==
  /\ ~closed
  /\ closed' = TRUE
  /\ stopped' = [w \in Works |-> TRUE]
  /\ queue' = <<>> /\ set' = {}
  /\ wantStop' = IF running /= 0 THEN wantStop \cup {running} ELSE wantStop
  /\ wantKept' = IF running /= 0 THEN wantKept \cup {running} ELSE wantKept
  /\ IF running /= 0 THEN CancelRunning ELSE UNCHANGED <<flag, hit, markReq, intent, intentFor>>
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, pending, running, begun, latch,
                 since, retake, stoppedAtEnd, sent, wrote, logOpen, logOwner,
                 logHolds, logMarked, final, marked, ack, flagAck, ended, saved,
                 notice, shownOn, scr, crashed, resumed, owed>>

\* The person's Esc names the running turn on the screen: "Cancelling".
Esc ==
  /\ running /= 0 /\ notice[running] = "none" /\ sessOf[running] = scr
  /\ notice' = [notice EXCEPT ![running] = "cancelling"]
  /\ flag' = TRUE
  /\ wantStop' = wantStop \cup {running}
  /\ wantKept' = wantKept \cup {running}
  /\ KeepRunning
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, begun, latch, since, retake, set, hit, stoppedAtEnd, sent,
                 wrote, logOpen, logOwner, logHolds, logMarked, final, marked, ack,
                 flagAck, ended, saved, shownOn, scr, crashed, resumed, owed>>

\* The person switches the screen to another session while no turn runs.
\* The old session's notices go with it, unless notice_survives_switch.
Switch ==
  /\ scr = 0 /\ running = 0
  /\ scr' = 1
  /\ notice' = IF Bug = "notice_survives_switch" THEN notice
               ELSE [t \in Ids |-> IF notice[t] = "cancelling" THEN "none" ELSE notice[t]]
  /\ ext' = [ext EXCEPT !.noTurnSlot = FALSE, !.noTurnParked = FALSE, !.pin = {}]
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
                 saved, shownOn, crashed, resumed, owed>>

(***************************************************************************)
(* The session's marker, the screen, and a crash                           *)
(***************************************************************************)

\* The marker writes and syncs the open log turn's mark, and the write can
\* fail. Design a: only for a mark asked for that log turn's owner. Design
\* b: by the intent flag, for the owner it was set for; #5089's marker,
\* stale_label, and mark_before_own_write mark by the flag alone. The
\* screen hears the log turn's owner.
MarkSync(ok) ==
  /\ logOpen /\ ~logMarked
  /\ IF Design = "a"
       THEN logOwner \in markReq
       ELSE intent /\ (logOwner = intentFor \/ Bug \in {"mark_before_own_write", "stale_label"})
  /\ IF ok
       THEN /\ logMarked' = TRUE
            /\ marked' = marked \cup logHolds
            /\ final' = final \cup logHolds
            /\ ack' = ack \cup {logOwner}
            /\ flagAck' = TRUE
       ELSE UNCHANGED <<logMarked, marked, final, ack, flagAck>>
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, ended, saved, notice, shownOn, scr, crashed,
                 resumed, owed>>

\* The screen says "Cancelled". Design: once the turn can never resume.
\* The old designs settled on what stood in for that.
Settle(t) ==
  /\ notice[t] = "cancelling" /\ t \notin ext.lost
  /\ CASE Bug = "cancelled_when_done" -> t \in ended
       [] Bug = "unlabeled_mark" -> t \in saved \/ flagAck
       [] Bug = "failed_end_counts" -> t \in saved \/ t \in ack
       [] Design = "b" -> t \in saved \/ t \in ack
       [] OTHER -> t \in final
  /\ notice' = [notice EXCEPT ![t] = "cancelled"]
  /\ shownOn' = [shownOn EXCEPT ![t] = scr]
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
                 saved, scr, crashed, resumed, owed>>

\* fx dies; the next launch resumes the open log turn unless it is marked.
Crash ==
  /\ crashed' = TRUE
  /\ resumed' = IF logOpen /\ ~logMarked THEN logHolds ELSE {}
  /\ UNCHANGED <<next, owner, sessOf, phase, prompt, stopped, closed, pending, queue,
                 running, flag, begun, latch, since, retake, set, hit, stoppedAtEnd,
                 sent, wantStop, wantKept, markReq, intent, intentFor, wrote, logOpen,
                 logOwner, logHolds, logMarked, final, marked, ack, flagAck, ended,
                 saved, notice, shownOn, scr, owed>>

(***************************************************************************)
(* The disk (design/SPACE.md)                                              *)
(***************************************************************************)

\* The disk fills, and stays full: the worst case, every new block refused.
DiskFills ==
  /\ Full /\ ~disk.full
  /\ disk' = [disk EXCEPT !.full = TRUE]
  /\ UNCHANGED core

\* A compaction puts its records, and they wait for the next write, which
\* lists them with a blob of their map (`Session.writeHeld`, D50). Only a
\* disk that can fill tells them apart.
RecordsPut ==
  /\ Full /\ ~disk.due
  /\ disk' = [disk EXCEPT !.due = TRUE]
  /\ UNCHANGED core

\* mark_takes_records: the mark of a session D40 did not fail takes the
\* records that wait, so it is not a lone mark, needs a new blob and block,
\* and the reserve never takes it. In the design the lone mark goes alone.
MarkCarries == Bug = "mark_takes_records" /\ disk.due /\ ~disk.poisoned

\* Whether a write other than the mark lands, when its fault outcome is ok.
\* On a full disk it needs a new block. reserve_after_write: it lands in
\* the reserve and asks for the next reserve only after.
Lands(ok) ==
  /\ ok /\ ~disk.poisoned
  /\ (~disk.full \/ (Bug = "reserve_after_write" /\ disk.reserve))

\* Whether the mark lands. On a full disk only a whole reserve takes it.
MarkLands(ok) ==
  /\ ok /\ ~disk.poisoned
  /\ (~disk.full \/ (Space = "reserved" /\ disk.reserve /\ ~MarkCarries))

\* A refused write marks the session failed: today, because the refused
\* write may have left torn bytes (D40). Reserved: the write was refused
\* before it touched the file, so the session stays able to write the mark.
Poisons(lands) ==
  disk.full /\ ~lands /\ (Space = "today" \/ Bug = "poison_on_refusal")

\* The disk after a write other than the mark. Reserved: a write that lands
\* first made sure of the reserve past its own end.
WriteDisk(ok) ==
  disk' = [disk EXCEPT
             !.poisoned = @ \/ Poisons(Lands(ok)),
             !.due = @ /\ ~Lands(ok),
             !.reserve = CASE Space /= "reserved" -> @
                           [] Lands(ok) /\ disk.full -> FALSE
                           [] Lands(ok) -> TRUE
                           [] OTHER -> @]

\* The disk after the mark's write. On a full disk a mark that lands used
\* the reserve; one the full disk refused names the turns it would keep.
MarkDisk(ok) ==
  disk' = [disk EXCEPT
             !.poisoned = @ \/ Poisons(MarkLands(ok)),
             !.due = @ /\ ~(MarkCarries /\ MarkLands(ok)),
             !.reserve = IF disk.full /\ MarkLands(ok) THEN FALSE ELSE @,
             !.triedFull = IF ok /\ disk.full /\ ~MarkLands(ok)
                           THEN @ \cup logHolds ELSE @]

\* Where the screen writes "Cancelled" for turn t: a notice on a line of
\* its own says it on that line, wherever later lines put it, while the
\* line is pinned; one on tool rows, or whose pin was released, says it on
\* t's rows while t is the turn that began last, and below a later turn's
\* lines once one began. notice_final_first: a turn final at the notice's
\* tick gets its rows rewritten, which are the later turn's when one began.
\* notice_below: a line notice also writes below once a later turn began,
\* and its own line keeps saying "Cancelling". settle_released: a released
\* line is rewritten in place.
\* Without Pins, the settle picks the notice's kind k, and a line's pin
\* holds until it settles; with Pins, Esc picked the kind (ext.line) and the
\* pin can be released first. The two are split because the pin's state
\* makes the model too large for three turns.
NoticeRows(t, k) ==
  LET line == IF Pins THEN t \in ext.line ELSE k = "line"
      pinned == ~Pins \/ t \in ext.pin
  IN IF ext.lastBegun \in {0, t} THEN "own"
     ELSE IF Bug = "notice_final_first" THEN "later"
     ELSE IF ~line THEN "below"
     ELSE IF Bug = "notice_below" THEN "stuck"
     ELSE IF pinned THEN "own"
     ELSE IF Bug = "settle_released" THEN "rewrote"
     ELSE "below"

\* The kinds the settle picks from, and those Esc picks from.
SettleKinds == IF Pins THEN {"line"} ELSE {"line", "rows"}
EscKinds == IF Pins THEN {"line", "rows"} ELSE {"rows"}

\* Esc's notice for the running turn, on a line of its own (pinned) or on
\* the turn's tool rows.
EscNotice(k) ==
  IF k = "line" THEN [ext EXCEPT !.line = @ \cup {running}, !.pin = @ \cup {running}]
  ELSE ext

\* The screen releases the pin of a waiting notice once the later turn that
\* moved it below ended; the line keeps saying "Cancelling". pin_held never
\* releases it.
Release ==
  /\ Bug /= "pin_held"
  /\ \E u \in ext.pin :
       /\ ext.after[u] /= 0 /\ ext.after[u] \in ended
       /\ ext' = [ext EXCEPT !.pin = @ \ {u}]
  /\ UNCHANGED <<core, disk>>

\* How many earlier notices the screen keeps below a later turn: one in
\* no_turn_notice and one_closing_slot, as many as there are turns in the
\* design (in fx, as many as the turn marks' ring holds).
Parks == IF Bug \in {"no_turn_notice", "one_closing_slot"} THEN 1 ELSE MaxTurns

\* The earlier notices below a later turn in e: every notice that still says
\* "Cancelling" of a turn before the one that began last, but those lost,
\* and the notice of no turn when it waits there.
ParkedCount(e) ==
  Cardinality({t \in Ids : notice[t] = "cancelling" /\ t /= e.lastBegun /\ t \notin e.lost})
  + (IF e.noTurnParked THEN 1 ELSE 0)

\* Turn t begins: the notice in the screen's slot, of the turn that began
\* before it or of no turn, moves below t's rows. With no room there, a
\* turn's notice is lost; a notice of no turn takes the place of one of no
\* turn, as a notice of the same turn does.
Begins(e, t) ==
  LET u == e.lastBegun
      full == ParkedCount(e) >= Parks
      real == u /= 0 /\ notice[u] = "cancelling" /\ u \notin e.lost
  IN [e EXCEPT !.lastBegun = t,
               !.noTurnSlot = FALSE,
               !.noTurnParked = @ \/ (e.noTurnSlot /\ ~full),
               !.lost = IF real /\ full THEN @ \cup {u} ELSE @,
               !.pin = IF real /\ full THEN @ \ {u} ELSE @,
               !.after = IF Pins /\ real /\ ~full THEN [@ EXCEPT ![u] = t] ELSE @]

\* The person presses Esc right after the turn that began last ended on its
\* own, while the screen still shows its rows: the press cancels no turn
\* (`tests/tla/cancel_notice/CancelNotice.tla` NoFalseCancel), so the screen
\* keeps no notice for it. no_turn_notice keeps one, for no turn, in its slot.
EscNoTurn ==
  /\ Bug = "no_turn_notice"
  /\ running = 0 /\ ext.lastBegun \in ended /\ notice[ext.lastBegun] = "none"
  /\ sessOf[ext.lastBegun] = scr /\ ~ext.noTurnSlot
  /\ ext' = [ext EXCEPT !.noTurnSlot = TRUE]
  /\ UNCHANGED <<core, disk>>

\* Steps of the session's writers and of the turn that writes: none runs while
\* the running turn's reopening write is in flight, which holds the session.
\* Every write but the mark lands only as Lands allows, and the mark as
\* MarkLands allows (design/SPACE.md).
SessionStep ==
  \/ Take /\ ext' = Begins(ext, running') /\ UNCHANGED disk
  \/ (Send \/ End) /\ UNCHANGED <<disk, ext>>
  \/ \E ok \in Outcomes, continues \in BOOLEAN :
       FirstWrite(Lands(ok), continues) /\ WriteDisk(ok) /\ UNCHANGED ext
  \/ \E ok \in Outcomes : Finish(Lands(ok)) /\ WriteDisk(ok) /\ UNCHANGED ext
  \/ \E ok \in Outcomes : MarkSync(MarkLands(ok)) /\ MarkDisk(ok) /\ UNCHANGED ext
  \/ \E t \in Ids, ok \in Outcomes : Save(t, Lands(ok)) /\ WriteDisk(ok) /\ UNCHANGED ext
  \/ RewriteBegin /\ UNCHANGED disk
  \/ \E ok \in Outcomes : SideWrite(Lands(ok)) /\ WriteDisk(ok) /\ UNCHANGED ext

Next ==
  /\ ~crashed
  /\ \/ Crash /\ UNCHANGED <<disk, ext>>
     \/ /\ UNCHANGED crashed
        /\ \/ /\ UNCHANGED <<disk, ext>>
              /\ \/ \E w \in Works : Begin(w) \/ Name(w) \/ Enqueue(w) \/ Fail(w)
                                     \/ Stop(w) \/ StopAct(w) \/ Poll(w)
                 \/ Other \/ Reapply \/ Close
           \/ \E k \in EscKinds : Esc /\ ext' = EscNotice(k) /\ UNCHANGED disk
           \/ Release
           \/ Switch /\ UNCHANGED disk
           \/ EscNoTurn
           \/ (DiskFills \/ RecordsPut) /\ UNCHANGED ext
           \/ ext.opening = 0 /\ SessionStep
           \/ \E ok \in Outcomes : RewriteLand(Lands(ok)) /\ WriteDisk(ok)
           \/ \E t \in Ids, k \in SettleKinds :
                Settle(t) /\ ext' = [ext EXCEPT !.on[t] = NoticeRows(t, k), !.pin = @ \ {t}]
                /\ UNCHANGED disk

Spec == Init /\ [][Next]_vars

\* The screen's tick comes round: a pin that can be released is.
FairSpec == Spec /\ WF_vars(Release)

(***************************************************************************)
(* The facts (DESIGN.md), as rules                                         *)
(***************************************************************************)

\* F1: a stop reaches only its work's turn; a close, every turn.
StopOnlyItsTurn == \A t \in hit : closed \/ (owner[t] /= None /\ stopped[owner[t]])

\* F1: a turn that ended while its work was stopped got the stop.
StopReachesItsTurn == \A t \in stoppedAtEnd : t \in hit

\* F2: a turn a cancel named sends no request after it.
NoSendAfterStop == ~sent

\* F3: a mark keeps only a cancel that was asked to be kept.
MarkOnlyCancelled == \A t \in marked : t \in wantKept

\* F3: the screen hears "marked" only for the turn whose cancel the mark keeps.
SyncedMarkNamesItsTurn == \A t \in ack : t \in wantKept /\ t \in marked

\* F4: "Cancelled" only for a turn that can never resume.
ShownCancelKept == \A t \in Ids : notice[t] = "cancelled" => t \in final

\* F4: "Cancelled" shows only on its own session's screen.
NoticeOnItsScreen == \A t \in Ids : notice[t] = "cancelled" => shownOn[t] = sessOf[t]

\* F5: after a crash, every turn in the open log turn that no cancel named
\* and that can still resume does resume: no mark of another turn drops it.
UncancelledResumes ==
  crashed => \A t \in logHolds : (logOpen /\ t \notin wantKept /\ t \notin final) => t \in resumed

\* F5: a turn the screen said "Cancelled" for never resumes.
CancelledNeverResumes == \A t \in resumed : notice[t] /= "cancelled"

\* F6 (SPACE.md): a cancel whose mark the marker tried to write once the
\* disk was full never resumes: the full disk does not lose it.
FullDiskCancelKept == \A t \in resumed : t \notin disk.triedFull

\* SPACE.md: an open log turn with no mark always has its whole reserve.
ReserveWhole == (logOpen /\ ~logMarked) => disk.reserve

\* F7: "Cancelled" never lands on a later turn's rows or lines.
NoticeOffLaterRows == \A t \in Ids : ext.on[t] /= "later"

\* F7: a notice on a line of its own says "Cancelled" on that line, so no
\* line keeps saying "Cancelling" once its turn's notice settled.
NoticeLineSettles == \A t \in Ids : ext.on[t] /= "stuck"

\* F7: "Cancelled" is never written on a line whose pin was released: the
\* line may be in scrollback already, where the screen cannot change it.
NoticeOnScreenLine == \A t \in Ids : ext.on[t] /= "rewrote"

\* F7: a pinned line holds every later line out of scrollback, so the pin of
\* a waiting notice is released once the later turn that moved it below
\* ended, also when its own turn never becomes final.
NoticePinBounded ==
  \A t \in Ids : (t \in ext.pin /\ ext.after[t] \in ended) ~> (t \notin ext.pin \/ crashed)

\* F7: the screen keeps every notice that says "Cancelling" until it settles,
\* below a later turn too, so each says "Cancelled" once its turn is final
\* (Settle is then enabled): none is lost, and a press that cancelled no
\* turn takes no notice's room.
NoticeKept == ext.lost = {}

\* F7: every notice the screen holds can settle: it names a turn, which can
\* be final. A notice of no turn never settles and keeps its room for ever.
HeldNoticesSettle == ~ext.noTurnSlot /\ ~ext.noTurnParked

=============================================================================
