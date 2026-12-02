---------------------------- MODULE Lifecycle ----------------------------
(***************************************************************************)
(* A new session holds settings in memory. The first turn or loop arm      *)
(* stages line 1 and, for a loop arm, the snapshot in .tmp/{id}. fx syncs    *)
(* those files, renames the folder, syncs the parent, then acknowledges.    *)
(* An fx crash stops that sequence. Power loss may undo an unsynced rename. *)
(* Design: system-design.md D2 and "Durable State And Schema" (publish).    *)
(***************************************************************************)
EXTENDS Naturals

CONSTANT Ids

\* Two slots suffice to check skipping a reservation and dispatching again.
\* `skipped` records the last slot lost to a crash for the replay check only.
MaxSlot == 2
Live == {"ready", "queued", "turn", "down", "recover"}
NoLoop == [arm |-> FALSE, saved |-> FALSE, slot |-> 1,
           reserved |-> FALSE, live |-> "ready", skipped |-> 0]

Steps == {"idle", "mem", "tmpdir", "written", "synced", "renamed", "done", "dead"}

VARIABLES
    step,    \* [Ids -> Steps]: how far the initial publish has got
    where,   \* [Ids -> {"none", "tmp", "visible"}]: the folder on disk
    line1,   \* [Ids -> {"none", "cached", "durable"}]: line 1 on disk
    acked,   \* [Ids -> BOOLEAN]: the caller was told the save succeeded

    loop     \* durable snapshot and volatile scheduler state, per session

vars == <<step, where, line1, acked, loop>>

TypeOK ==
    /\ step \in [Ids -> Steps]
    /\ where \in [Ids -> {"none", "tmp", "visible"}]
    /\ line1 \in [Ids -> {"none", "cached", "durable"}]
    /\ acked \in [Ids -> BOOLEAN]
    /\ loop \in [Ids -> [arm : BOOLEAN, saved : BOOLEAN, slot : 1..(MaxSlot + 1),
                        reserved : BOOLEAN, live : Live, skipped : 0..MaxSlot]]

Init ==
    /\ step = [s \in Ids |-> "idle"]
    /\ where = [s \in Ids |-> "none"]
    /\ line1 = [s \in Ids |-> "none"]
    /\ acked = [s \in Ids |-> FALSE]
    /\ loop = [s \in Ids |-> NoLoop]

Advance(s, from, to) ==
    /\ step[s] = from
    /\ step' = [step EXCEPT ![s] = to]

Open(s, arm) ==
    /\ Advance(s, "idle", "mem")
    /\ loop' = [loop EXCEPT ![s].arm = arm]
    /\ UNCHANGED <<where, line1, acked>>

OpenNew(s) == Open(s, FALSE)

MkTmp(s) ==
    /\ Advance(s, "mem", "tmpdir")
    /\ where' = [where EXCEPT ![s] = "tmp"]
    /\ UNCHANGED <<line1, acked, loop>>

WriteLine1(s) ==
    /\ Advance(s, "tmpdir", "written")
    /\ line1' = [line1 EXCEPT ![s] = "cached"]
    /\ UNCHANGED <<where, acked, loop>>

FsyncLog(s) ==
    /\ Advance(s, "written", "synced")
    /\ line1' = [line1 EXCEPT ![s] = "durable"]
    /\ loop' = [loop EXCEPT ![s].saved = loop[s].arm]
    /\ UNCHANGED <<where, acked>>

Rename(s) ==
    /\ Advance(s, "synced", "renamed")
    /\ where' = [where EXCEPT ![s] = "visible"]
    /\ UNCHANGED <<line1, acked, loop>>

\* fsync of sessions/v2/ makes the rename durable before either save returns.
FsyncDirAndAck(s) ==
    /\ Advance(s, "renamed", "done")
    /\ acked' = [acked EXCEPT ![s] = TRUE]
    /\ UNCHANGED <<where, line1, loop>>

LoopReady(s) == acked[s] /\ loop[s].saved /\ loop[s].live = "ready"
                /\ loop[s].slot <= MaxSlot

Reserve(s) ==
    /\ LoopReady(s)
    /\ ~loop[s].reserved
    /\ loop' = [loop EXCEPT ![s].reserved = TRUE]
    /\ UNCHANGED <<step, where, line1, acked>>

Dispatch(s) ==
    /\ LoopReady(s)
    /\ loop[s].reserved
    /\ loop' = [loop EXCEPT ![s].live = "queued"]
    /\ UNCHANGED <<step, where, line1, acked>>

StartTurn(s) ==
    /\ loop[s].live = "queued"
    /\ loop' = [loop EXCEPT ![s].live = "turn"]
    /\ UNCHANGED <<step, where, line1, acked>>

NextSlot(l) == [l EXCEPT !.slot = @ + 1, !.reserved = FALSE, !.live = "ready"]

FinishTurn(s) ==
    /\ loop[s].live = "turn"
    /\ loop' = [loop EXCEPT ![s] = NextSlot(@)]
    /\ UNCHANGED <<step, where, line1, acked>>

\* The queue is volatile. An open turn instead goes through ordinary recovery.
CrashLoop(l) ==
    [l EXCEPT !.live = CASE @ = "turn" -> "recover"
                        [] @ \in {"ready", "queued"} -> "down"
                        [] OTHER -> @,
              !.skipped = IF l.reserved THEN l.slot ELSE @]

\* This transition runs only once ordinary recovery clears, if it was needed.
ResumeLoop(s) ==
    /\ loop[s].live \in {"down", "recover"}
    /\ loop' = [loop EXCEPT ![s] = IF @.reserved THEN NextSlot(@)
                                   ELSE [@ EXCEPT !.live = "ready"]]
    /\ UNCHANGED <<step, where, line1, acked>>

ProcessCrash ==
    /\ \E s \in Ids : step[s] \notin {"idle", "done", "dead"} \/ loop[s].saved
    /\ step' = [s \in Ids |-> IF step[s] \in {"idle", "done"} THEN step[s] ELSE "dead"]
    /\ loop' = [s \in Ids |-> IF acked[s] /\ loop[s].saved THEN CrashLoop(loop[s]) ELSE loop[s]]
    /\ UNCHANGED <<where, line1, acked>>

\* Machine crash (the PowerLoss action): like an fx crash, and unsynced directory changes and unsynced
\* line 1 bytes may also be lost. An unsynced rename may be undone, and when
\* the mkdir of .tmp/{id} was never synced either, the folder may be gone
\* from both places. Unsynced line 1 bytes may vanish or survive; after the
\* reboot, whatever survived is durable.
PowerLoss ==
    \E lose \in [Ids -> BOOLEAN], gone \in [Ids -> BOOLEAN], keep \in [Ids -> BOOLEAN] :
        LET w == [s \in Ids |->
                    CASE where[s] = "visible" /\ ~acked[s] /\ lose[s] -> IF gone[s] THEN "none" ELSE "tmp"
                      [] where[s] = "tmp" /\ step[s] # "done" /\ lose[s] -> "none"
                      [] OTHER -> where[s]]
        IN /\ where' = w
           /\ line1' = [s \in Ids |->
                          CASE w[s] = "none"                  -> "none"
                            [] line1[s] = "cached" /\ keep[s] -> "durable"
                            [] line1[s] = "cached"            -> "none"
                            [] OTHER                          -> line1[s]]
           /\ step' = [s \in Ids |->
                          IF step[s] \in {"idle", "done"} THEN step[s] ELSE "dead"]
           /\ loop' = [s \in Ids |-> CASE w[s] = "none" -> [loop[s] EXCEPT !.saved = FALSE]
                                          [] acked[s] /\ loop[s].saved -> CrashLoop(loop[s])
                                          [] OTHER -> loop[s]]
           /\ UNCHANGED acked

\* rebuild(): remove a leftover .tmp folder of a publish that died.
Sweep(s) ==
    /\ step[s] = "dead"
    /\ where[s] = "tmp"
    /\ where' = [where EXCEPT ![s] = "none"]
    /\ line1' = [line1 EXCEPT ![s] = "none"]
    /\ loop' = [loop EXCEPT ![s].saved = FALSE]
    /\ UNCHANGED <<step, acked>>

Next ==
    \/ \E s \in Ids :
          \/ OpenNew(s)
          \/ Open(s, TRUE)
          \/ MkTmp(s)
          \/ WriteLine1(s)
          \/ FsyncLog(s)
          \/ Rename(s)
          \/ FsyncDirAndAck(s)
          \/ Sweep(s)
          \/ Reserve(s)
          \/ Dispatch(s)
          \/ StartTurn(s)
          \/ FinishTurn(s)
          \/ ResumeLoop(s)
    \/ ProcessCrash
    \/ PowerLoss

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

\* A visible session always has a durable first line.
VisibleHasLine1 == \A s \in Ids : where[s] = "visible" => line1[s] = "durable"

\* An acknowledged initial publication stays visible, even after a machine crash.
AckedIsVisible == \A s \in Ids : acked[s] => where[s] = "visible"

\* open(.new) and settings held before publication never create anything on disk.
NothingBeforePublish ==
    \A s \in Ids : step[s] \in {"idle", "mem"} => where[s] = "none"

VisibleLoopHasSnapshot ==
    \A s \in Ids : where[s] = "visible" /\ loop[s].arm => loop[s].saved

DispatchedHasReservation ==
    \A s \in Ids : loop[s].live \in {"queued", "turn"} => loop[s].reserved

NoReplayedLoopSlot ==
    \A s \in Ids : loop[s].live \in {"queued", "turn"} => loop[s].slot > loop[s].skipped
=============================================================================
