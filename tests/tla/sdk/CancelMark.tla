------------------------------ MODULE CancelMark ------------------------------
(***************************************************************************)
(* One libfx turn whose host keeps a journal, across processes: once fx    *)
(* says the turn is cancelled, or the cancel is on record, no start after  *)
(* that sends a model request for it, whatever ends the process (D108).    *)
(*                                                                         *)
(* The core sends journal events to the host, which stores them one at a  *)
(* time and in order (engine.js appends, each naming the cursor before    *)
(* it). Events: "p" a turn's progress, "y" a yield, "m" the cancel's mark *)
(* (`turn_cancelling`), "e" the turn's end. A crash loses the events not  *)
(* yet stored. A snapshot stands for the stored events through `at`, and  *)
(* a load folds the snapshot and the stored events after it.              *)
(*                                                                         *)
(* A cancel reaches the running core (`HearCancel`, ACP `session/cancel`). *)
(* The core sends the mark at once, while a progress is on record, and    *)
(* never waits for it: after a cancel it refuses every request to the     *)
(* host. The turn then ends (`CancelEnd`), or yields first when the yield *)
(* raced the cancel. A cancel can also come after the core stopped the    *)
(* turn at its yield (`LateCancel`): the core is idle and writes nothing, *)
(* so the engine ends the turn with a cancelled resume (`EndYielded`).    *)
(* The engine says "cancelled" (`SayCancelled`) only for a turn that      *)
(* ended, once every event it sent is stored (engine.js                   *)
(* `journalSettled`), so the mark is stored first. A snapshot is refused  *)
(* while the mark stands (libfx `Journal.yieldedQuiet`), since it has no  *)
(* place for it.                                                          *)
(*                                                                         *)
(* With Durable, the person's cancel is first stored in the session's log *)
(* (`DurableCancel`, durable.js `cancel`); the worker then hands it to the *)
(* core. A new worker that finds it (`cancelOpen`) resumes the turn with  *)
(* the cancel (`harness.resume({ cancelled: true })`), and the core ends  *)
(* it with no model request, as it ends a turn whose mark it folded.      *)
(*                                                                         *)
(* No driver walks this model. Each action and planted bug maps to a test *)
(* of the code that fails without the rule:                               *)
(*   HearCancel: libfx_journal.zig "a journal noteCancelling appends one  *)
(*     barrier turn_cancelling event, only while a progress stands"       *)
(*   Store, SayCancelled (ResultSkipsSettle): test-journal.mjs "a turn's  *)
(*     result says cancelled only once its cancel is stored, ahead of its *)
(*     end on the native core"                                            *)
(*   Snapshot (SnapshotDropsMark): libfx_journal.zig "a journal refuses a *)
(*     snapshot of a turn that yielded after its cancel"                  *)
(*   Crash, the fold: journal.zig "a journal's cancel mark stands until   *)
(*     the turn ends", libfx_journal.zig "a journal open reports a turn   *)
(*     its host cancelled as cancelled and still open"                    *)
(*   Resume (ResumeIgnoresMark, NoMark): test-journal.mjs "a process that *)
(*     dies after a turn's cancel never continues the turn", and "a new   *)
(*     prompt after a turn's cancel and a crash ends that turn as         *)
(*     cancelled"                                                         *)
(*   LateCancel, EndYielded (SayAtYield): test-journal.mjs "a cancel that *)
(*     comes after the turn yielded ends the turn before the result says  *)
(*     cancelled"                                                         *)
(*   Resume with Durable (ResumeThenCancel): test-durable-core.mjs "a     *)
(*     cancel the log holds for the open turn ends it at its resume", and *)
(*     test-journal.mjs "a resume of a turn whose cancel only the host    *)
(*     holds ends it cancelled with no model request"                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Durable,            \* the turn runs in a durable session (durable.js)
    MaxSends,           \* bound on model requests
    MaxCrashes,         \* bound on process deaths
    NoMark,             \* planted: the core writes no journal mark (fx before D108)
    ResumeIgnoresMark,  \* planted: a resume continues a turn whose mark it folded
    ResumeThenCancel,   \* planted: a worker that finds the log's cancel resumes
                        \* the turn and only then cancels it (durable.js before)
    SnapshotDropsMark,  \* planted: a snapshot is taken while the mark stands
    ResultSkipsSettle,  \* planted: the result says cancelled before the turn's
                        \* events are stored
    SayAtYield          \* planted: the result says cancelled for a turn the core
                        \* kept open at its yield (engine.js before)

ASSUME Durable \in BOOLEAN
ASSUME MaxSends \in Nat /\ MaxCrashes \in Nat
ASSUME NoMark \in BOOLEAN /\ ResumeIgnoresMark \in BOOLEAN /\ ResumeThenCancel \in BOOLEAN
ASSUME SnapshotDropsMark \in BOOLEAN /\ ResultSkipsSettle \in BOOLEAN /\ SayAtYield \in BOOLEAN

Events == {"p", "y", "m", "e"}

VARIABLES
    phase,       \* the live process's turn: "idle", "running", "yielded",
                 \* "ended", or "opened" (a new process, before its resume)
    heard,       \* the live core has the cancel
    marked,      \* the live journal holds the mark (`Journal.cancel_marked`)
    pending,     \* events sent and not yet stored, in order
    stored,      \* events the host stored, in order
    snap,        \* the snapshot: [on, at]
    worldCancel, \* With Durable: the session's log holds the cancel
    recorded,    \* the cancel is on record: its mark stored, or the log's cancel
    said,        \* fx said the turn is cancelled
    late,        \* the running turn is a start that came once the cancel was
                 \* on record or said
    sends,       \* model requests sent
    sentAfter,   \* model requests sent once fx said cancelled, or by a late start
    crashes,     \* process deaths
    yields,      \* yields
    act          \* the step that led here

vars == <<phase, heard, marked, pending, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields, act>>

TypeOK ==
    /\ phase \in {"idle", "running", "yielded", "ended", "opened"}
    /\ heard \in BOOLEAN /\ marked \in BOOLEAN
    /\ pending \in Seq(Events) /\ stored \in Seq(Events)
    /\ snap \in [on: BOOLEAN, at: Nat]
    /\ worldCancel \in BOOLEAN /\ recorded \in BOOLEAN /\ said \in BOOLEAN /\ late \in BOOLEAN
    /\ sends \in 0..MaxSends /\ sentAfter \in Nat
    /\ crashes \in 0..MaxCrashes /\ yields \in 0..1

Has(seq, e) == \E i \in 1..Len(seq): seq[i] = e

\* What a load folds: the stored events after the snapshot.
Folded == IF snap.on THEN SubSeq(stored, snap.at + 1, Len(stored)) ELSE stored
Ended == Has(stored, "e")
OpenOnRecord == ~Ended /\ (snap.on \/ Has(stored, "p"))
MarkedOnRecord == OpenOnRecord /\ Has(Folded, "m")

Send(e) == pending' = Append(pending, e)

Init ==
    /\ phase = "idle"
    /\ heard = FALSE /\ marked = FALSE
    /\ pending = <<>> /\ stored = <<>>
    /\ snap = [on |-> FALSE, at |-> 0]
    /\ worldCancel = FALSE /\ recorded = FALSE /\ said = FALSE /\ late = FALSE
    /\ sends = 0 /\ sentAfter = 0 /\ crashes = 0 /\ yields = 0
    /\ act = "init"

\* The turn starts: its first progress goes to the host.
Start ==
    /\ phase = "idle"
    /\ phase' = "running"
    /\ Send("p")
    /\ act' = "start"
    /\ UNCHANGED <<heard, marked, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* A model request, after the progress that saves the turn so far. A core
\* that has the cancel sends none.
ModelRequest ==
    /\ phase = "running" /\ ~heard
    /\ sends < MaxSends
    /\ sends' = sends + 1
    /\ sentAfter' = IF said \/ late THEN sentAfter + 1 ELSE sentAfter
    /\ Send("p")
    /\ act' = "model_request"
    /\ UNCHANGED <<phase, heard, marked, stored, snap, worldCancel, recorded, said, late, crashes, yields>>

\* The person's cancel is stored in the session's log before cancel()
\* returns.
DurableCancel ==
    /\ Durable /\ ~worldCancel
    /\ phase # "idle" /\ ~Ended
    /\ worldCancel' = TRUE
    /\ recorded' = TRUE
    /\ act' = "durable_cancel"
    /\ UNCHANGED <<phase, heard, marked, pending, stored, snap, said, late, sends, sentAfter, crashes, yields>>

\* The running core gets the cancel, and sends the mark at once.
HearCancel ==
    /\ phase = "running" /\ ~heard
    /\ ~Durable \/ worldCancel
    /\ heard' = TRUE
    /\ IF ~NoMark /\ ~marked
       THEN Send("m") /\ marked' = TRUE
       ELSE UNCHANGED <<pending, marked>>
    /\ act' = "hear_cancel"
    /\ UNCHANGED <<phase, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* The turn ends, after the mark.
CancelEnd ==
    /\ phase = "running" /\ heard
    /\ phase' = "ended"
    /\ marked' = FALSE
    /\ Send("e")
    /\ act' = "cancel_end"
    /\ UNCHANGED <<heard, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* The turn stops at its time, before its next model request; it may have
\* the cancel already, when the yield raced it.
Yield ==
    /\ phase = "running" /\ yields = 0
    /\ phase' = "yielded"
    /\ yields' = 1
    /\ Send("y")
    /\ act' = "yield"
    /\ UNCHANGED <<heard, marked, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes>>

\* The host stores the next event.
Store ==
    /\ pending # <<>>
    /\ stored' = Append(stored, Head(pending))
    /\ pending' = Tail(pending)
    /\ recorded' = (recorded \/ Head(pending) = "m")
    /\ act' = "store"
    /\ UNCHANGED <<phase, heard, marked, snap, worldCancel, said, late, sends, sentAfter, crashes, yields>>

\* The cancel comes after the core stopped the turn at its yield: the core is
\* idle, so nothing is written.
LateCancel ==
    /\ phase = "yielded" /\ ~heard
    /\ heard' = TRUE
    /\ act' = "late_cancel"
    /\ UNCHANGED <<phase, marked, pending, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* The engine ends a cancelled turn the core kept open at its yield, with a
\* resume that asks the model nothing.
EndYielded ==
    /\ phase = "yielded" /\ heard /\ ~SayAtYield
    /\ phase' = "ended"
    /\ marked' = FALSE
    /\ Send("e")
    /\ act' = "end_yielded"
    /\ UNCHANGED <<heard, stored, snap, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* The engine says the turn is cancelled, once it ended and every event it
\* sent is stored.
SayCancelled ==
    /\ ~said /\ heard
    /\ phase = "ended" \/ (SayAtYield /\ phase = "yielded")
    /\ pending = <<>> \/ ResultSkipsSettle
    /\ said' = TRUE
    /\ act' = "say_cancelled"
    /\ UNCHANGED <<phase, heard, marked, pending, stored, snap, worldCancel, recorded, late, sends, sentAfter, crashes, yields>>

\* A snapshot of a turn that yielded with nothing waiting, once its events
\* are stored. The load from it starts after `at`.
Snapshot ==
    /\ phase = "yielded" /\ pending = <<>> /\ ~snap.on
    /\ ~marked \/ SnapshotDropsMark
    /\ snap' = [on |-> TRUE, at |-> Len(stored)]
    /\ act' = "snapshot"
    /\ UNCHANGED <<phase, heard, marked, pending, stored, worldCancel, recorded, said, late, sends, sentAfter, crashes, yields>>

\* The process dies; a new one opens the session from what the host stored.
Crash ==
    /\ phase # "idle" /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ pending' = <<>>
    /\ phase' = "opened"
    /\ heard' = FALSE
    \* `journal.open` folds the mark into the pending resume.
    /\ marked' = MarkedOnRecord
    /\ act' = "crash"
    /\ UNCHANGED <<stored, snap, worldCancel, recorded, said, late, sends, sentAfter, yields>>

\* The new process resumes the open turn: a cancel on record, its folded
\* mark or the log's cancel, ends it with no model request.
Resume ==
    /\ phase = "opened" /\ OpenOnRecord
    /\ IF (marked /\ ~ResumeIgnoresMark) \/ (Durable /\ worldCancel /\ ~ResumeThenCancel)
       THEN /\ phase' = "ended" /\ heard' = TRUE /\ marked' = FALSE
            /\ Send("e")
       ELSE /\ phase' = "running" /\ heard' = FALSE
            /\ UNCHANGED <<marked, pending>>
    /\ late' = (recorded \/ said)
    /\ act' = "resume"
    /\ UNCHANGED <<stored, snap, worldCancel, recorded, said, sends, sentAfter, crashes, yields>>

Next ==
    \/ Start \/ ModelRequest \/ DurableCancel \/ HearCancel \/ CancelEnd
    \/ Yield \/ LateCancel \/ EndYielded \/ Store \/ SayCancelled
    \/ Snapshot \/ Crash \/ Resume

Spec == Init /\ [][Next]_vars

(***************************************************************************)
(* Once fx said the turn is cancelled, no model request for it goes out,   *)
(* and no start after the cancel was on record sends one.                  *)
(***************************************************************************)
CancelledTurnNeverSent == sentAfter = 0

(***************************************************************************)
(* fx says "cancelled" only once the cancel is on record, or the turn's    *)
(* end is stored.                                                          *)
(***************************************************************************)
SaidAfterMark == said => (recorded \/ Ended)
=============================================================================
