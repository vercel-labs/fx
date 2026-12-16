---------------------------- MODULE SessionHold ----------------------------
(***************************************************************************)
(* How one session's own writes meet the closer's marks, in               *)
(* `src/core/session/session_adapter.zig`. HeadlessClose.tla takes each    *)
(* of these as one step; this model splits them into the steps the code    *)
(* takes, so their order counts.                                           *)
(*                                                                         *)
(* The closer says its marks began (`close_latch.beginMarks`), then scans  *)
(* the sessions with an open turn (`closeOpenTurns`) and marks each one    *)
(* whose write lock it gets in time (`Session.markClosing`): it writes a   *)
(* close mark into the turn and leaves the turn open for the next launch.  *)
(* It skips a session whose lock stays busy past its wait. Once the marks  *)
(* began, no session writes the end of a turn that did not complete, but   *)
(* an end that came first stands.                                          *)
(*                                                                         *)
(* The session does one of two things, which Path names:                   *)
(* - "close": `Session.close` with its turn open. It writes its own close  *)
(*   mark, leaves the closer's list, reads whether the marks began, and    *)
(*   then holds until fx ends or lets its handle end the turn as closed.   *)
(* - "write": an end of a turn that is not open yet and has a piece that   *)
(*   needs a blob (`Session.writePieces`). Under its write lock it decides *)
(*   once (`Session.admit`), then writes the turn's start, which publishes *)
(*   the turn and puts it in the closer's list, then the blob, then the    *)
(*   end. A refused write holds its writer (`holdIfRefused`).              *)
(*                                                                         *)
(* Bug plants one defect:                                                  *)
(* - "read_before_leave": the close reads the marks before it leaves the   *)
(*   closer's list, as fx did before this change.                          *)
(* - "leave_before_mark": the close leaves the list before its own mark.   *)
(* - "start_before_admit": the write puts the turn's start and the blob    *)
(*   before it decides, as fx did before this change.                      *)
(* - "admit_each_batch": the write decides again before its last batch.    *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Path,  \* "close" or "write"
    Bug    \* "none", or the name of one planted defect

Bugs == {"none", "read_before_leave", "leave_before_mark",
         "start_before_admit", "admit_each_batch"}

ASSUME /\ Path \in {"close", "write"}
       /\ Bug \in Bugs

VARIABLES
    began,    \* the closer said its marks began
    scanned,  \* the closer scanned its list
    marked,   \* the scan marked this session: the closer wrote its close
              \* mark into the turn and counts the turn as left open
    listed,   \* the session is in the closer's list: its turn is open
    ownMark,  \* the session's close wrote its own close mark
    locked,   \* the session holds its write lock
    step,     \* how many of the session's steps ran
    held,     \* the session holds until fx ends
    decided,  \* "no", "admitted", or "refused"
    started,  \* the log holds the turn's start
    blob,     \* the session's blobs hold the piece's blob
    ended,    \* the log holds the turn's end, a turn that did not complete
    endLate   \* that end landed on a turn the closer had marked

vars == <<began, scanned, marked, listed, ownMark, locked, step, held,
          decided, started, blob, ended, endLate>>

\* The session's steps, in the order the code takes them.
Steps ==
    IF Path = "close" THEN
        CASE Bug = "read_before_leave" -> <<"read", "mark", "leave", "end">>
          [] Bug = "leave_before_mark" -> <<"leave", "read", "mark", "end">>
          [] OTHER -> <<"mark", "leave", "read", "end">>
    ELSE
        CASE Bug = "start_before_admit" -> <<"lock", "start", "blob", "admit", "end", "unlock">>
          [] Bug = "admit_each_batch" -> <<"lock", "admit", "start", "blob", "admit", "end", "unlock">>
          [] OTHER -> <<"lock", "admit", "start", "blob", "end", "unlock">>

TypeOK ==
    /\ began \in BOOLEAN
    /\ scanned \in BOOLEAN
    /\ marked \in BOOLEAN
    /\ listed \in BOOLEAN
    /\ ownMark \in BOOLEAN
    /\ locked \in BOOLEAN
    /\ step \in 0..Len(Steps)
    /\ held \in BOOLEAN
    /\ decided \in {"no", "admitted", "refused"}
    /\ started \in BOOLEAN
    /\ blob \in BOOLEAN
    /\ ended \in BOOLEAN
    /\ endLate \in BOOLEAN

Init ==
    /\ began = FALSE
    /\ scanned = FALSE
    /\ marked = FALSE
    \* A close starts with its turn open; a write's turn is not open yet.
    /\ listed = (Path = "close")
    /\ ownMark = FALSE
    /\ locked = FALSE
    /\ step = 0
    /\ held = FALSE
    /\ decided = "no"
    /\ started = FALSE
    /\ blob = FALSE
    /\ ended = FALSE
    /\ endLate = FALSE

-----------------------------------------------------------------------------
(* The closer.                                                             *)

\* `close_latch.beginMarks`: from here on every session refuses the end of
\* a turn that did not complete, also one the scan skips.
Begin ==
    /\ ~began
    /\ began' = TRUE
    /\ UNCHANGED <<scanned, marked, listed, ownMark, locked, step, held,
                   decided, started, blob, ended, endLate>>

\* `closeOpenTurns`: marks the session when it is in the list and its write
\* lock is free; a session busy past the wait is skipped.
Scan ==
    /\ began
    /\ ~scanned
    /\ scanned' = TRUE
    /\ marked' = (listed /\ ~locked)
    /\ UNCHANGED <<began, listed, ownMark, locked, step, held, decided,
                   started, blob, ended, endLate>>

-----------------------------------------------------------------------------
(* The session.                                                            *)

Next1 == step + 1

\* The end of the turn lands in the log, and the turn leaves the list.
WriteEnd ==
    /\ ended' = TRUE
    /\ endLate' = marked
    /\ listed' = FALSE

SessionStep ==
    /\ ~held
    /\ step < Len(Steps)
    /\ LET s == Steps[Next1] IN
       CASE s = "mark" ->
                /\ ownMark' = TRUE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, locked, held,
                               decided, started, blob, ended, endLate>>
         [] s = "leave" ->
                /\ listed' = FALSE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, ownMark, locked, held,
                               decided, started, blob, ended, endLate>>
         [] s = "read" ->
                /\ held' = began
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, ownMark, locked,
                               decided, started, blob, ended, endLate>>
         [] s = "end" ->
                /\ WriteEnd
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, ownMark, locked, held,
                               decided, started, blob>>
         [] s = "lock" ->
                /\ locked' = TRUE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, ownMark, held,
                               decided, started, blob, ended, endLate>>
         [] s = "admit" ->
                \* A refused write leaves its lock and holds.
                /\ decided' = IF began THEN "refused" ELSE "admitted"
                /\ held' = began
                /\ locked' = (locked /\ ~began)
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, ownMark,
                               started, blob, ended, endLate>>
         [] s = "start" ->
                /\ started' = TRUE
                /\ listed' = TRUE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, ownMark, locked, held,
                               decided, blob, ended, endLate>>
         [] s = "blob" ->
                /\ blob' = TRUE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, ownMark, locked,
                               held, decided, started, ended, endLate>>
         [] s = "unlock" ->
                /\ locked' = FALSE
                /\ step' = Next1
                /\ UNCHANGED <<began, scanned, marked, listed, ownMark, held,
                               decided, started, blob, ended, endLate>>

\* The session is done or holds, and the closer scanned: fx ends.
Finished ==
    /\ held \/ step = Len(Steps)
    /\ scanned
    /\ UNCHANGED vars

Next == Begin \/ Scan \/ SessionStep \/ Finished

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

\* No end of a turn that did not complete lands on a turn the closer marked
\* and counts as left open for the next launch. An end the session decided
\* on before the marks began, after it left the list, stands as an early one.
NoEndAfterMark ==
    ~endLate

\* A close that holds leaves its turn with a close mark, its own or the
\* closer's, so the next launch counts no crash.
HeldIsMarked ==
    (Path = "close" /\ held) => (ownMark \/ marked)

\* A write the close refused leaves the log and the blobs as they were.
RefusedWritesNothing ==
    decided = "refused" => (~started /\ ~blob /\ ~ended)
=============================================================================
