--------------------------- MODULE StorageSocket ---------------------------
(***************************************************************************)
(* What the session manager's format half asks of its storage.             *)
(*                                                                         *)
(* The files of src/libfx/session_manager/ reach storage only through the  *)
(* socket in storage_socket.zig, which the host fills. This model states   *)
(* the rules each host must keep. fx's host, the file system in            *)
(* src/core/session_storage/storage.zig, keeps every rule: it is the       *)
(* Bug = "none" config. tests/tla/drivers/session_manager/                 *)
(* storage-socket.test.ts runs the real format code over that host and     *)
(* over it with each planted defect below, and checks these rules on the   *)
(* real files.                                                             *)
(*                                                                         *)
(* What the format half asks of storage:                                   *)
(*   - length and readAt see every byte written to the file, synced or     *)
(*     not (log.zig `Log.open`; catalog.zig `append` reads the index's     *)
(*     length, and index appends are never synced);                        *)
(*   - writeAt places bytes at an offset the caller names: the log writes  *)
(*     at its own `end` (log.zig `Log.append`), the index at its last      *)
(*     line's end, so a host write that always appends does not fit;       *)
(*   - writeAt has handed the bytes to the system when it returns, so      *)
(*     they outlive the process (a crash of fx keeps the page cache);      *)
(*   - setLength cuts the file (log.zig `Log.open` cuts a torn tail;       *)
(*     catalog.zig `append` cuts before it writes);                        *)
(*   - sync returns only when every byte written before the call is        *)
(*     durable (log.zig `Log.sync`; session.zig `syncThrough`);            *)
(*   - rename replaces the target whole, and syncDir makes the new name    *)
(*     durable (catalog.zig `writeFresh`; session.zig blob writes and      *)
(*     `stage`);                                                           *)
(*   - tryLock, and lock, which waits a budget for it, are exclusive       *)
(*     across processes, and the system releases a lock when its process   *)
(*     dies (session_storage/storage.zig `tryLock`; session.zig            *)
(*     `acquireLock`).                                                     *)
(*                                                                         *)
(* The order rules the code relies on, one invariant each:                 *)
(*   AckedSurvive        a record is durable before it is reported, and a  *)
(*                       reported index replace survives a machine crash   *)
(*                       (session.zig `appendReport` syncs before it       *)
(*                       returns; catalog.zig `writeFresh` reports after   *)
(*                       syncDir).                                         *)
(*   RenameWhole         a reader of the index name sees the old file or   *)
(*                       the new one whole, never a part (catalog.zig      *)
(*                       `writeFresh`: write tmp, sync, rename, syncDir).  *)
(*   LockHeldAcrossWrite a process writes and syncs only while it alone    *)
(*                       holds the lock (session.zig `openResume` takes    *)
(*                       the lock before `Log.open`; `close` syncs, then   *)
(*                       releases).                                        *)
(*   OpenIsClean         after a writable open the file ends where the     *)
(*                       writer will write, and every line in it is whole  *)
(*                       (log.zig `Log.open`).                             *)
(*   NoLossWithoutCrash  with no machine crash, a line whose write         *)
(*                       finished is never lost, synced or not.            *)
(*                                                                         *)
(* Bug plants one host defect per rule; check.sh requires TLC to report    *)
(* the rule it names, and the config ending in -others, which checks       *)
(* every other rule, to pass:                                              *)
(*   sync_acks_early     the log's sync returns before the bytes are       *)
(*                       durable                     -> AckedSurvive       *)
(*   rename_not_atomic   rename copies, so the name shows a partial file   *)
(*                       for a while                 -> RenameWhole        *)
(*   unlock_before_sync  the lock is released with lines still unsynced    *)
(*                                                   -> LockHeldAcrossWrite*)
(*   cut_is_noop         setLength leaves the torn tail in the file        *)
(*                                                   -> OpenIsClean        *)
(*   write_buffered      writeAt keeps bytes in a process buffer, so a     *)
(*                       crash of the process loses them                   *)
(*                                                   -> NoLossWithoutCrash *)
(*                                                                         *)
(* Lines are whole units, as in SessionLog.tla: one slot per line, and a   *)
(* torn line is a slot whose bytes did not all land. A machine crash keeps *)
(* only synced bytes (D3: plain fsync, so an OS crash, not a drive cache   *)
(* that loses synced data). SessionLog.tla checks one log's torn tails in  *)
(* more detail, WriterLock.tla the lock's takeover, Lifecycle.tla and      *)
(* Catalog.tla the publish and the index; this model checks only what      *)
(* each asks of the storage under it.                                      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Procs,              \* fx processes that share one session log
    MaxLines,           \* lines written in all
    MaxMachineCrashes,
    Bug

Bugs == {"none", "sync_acks_early", "rename_not_atomic",
         "unlock_before_sync", "cut_is_noop", "write_buffered"}

ASSUME Bug \in Bugs
ASSUME MaxLines \in Nat /\ MaxLines > 0
ASSUME MaxMachineCrashes \in Nat

VARIABLES
    vol,         \* the log as a reader sees it: written bytes, synced or not
    dur,         \* the log as it survives a machine crash
    nextId,      \* the id of the next line written
    holders,     \* processes that hold the log's lock
    ph,          \* each process: "out", "locked", "open", or "draining"
    cur,         \* the line a process is writing, 0 for none
    at,          \* where a process writes next: the log's `end`
    fresh,       \* opened, and nothing written since
    pend,        \* lines a process wrote and has not reported yet
    completed,   \* lines whose write finished
    reported,    \* lines reported durable to the caller
    crashes,     \* machine crashes so far
    tmpVol,      \* the index's tmp file: "none", "partial", or "v1"
    tmpDur,      \* the tmp file as it survives a machine crash
    idxPtr,      \* what the index name points at: "old", "copying", "new"
    idxPtrDur,   \* the same, as it survives a machine crash
    ix,          \* the index rewriter's step
    idxReported  \* the rewrite was reported done

logVars == <<vol, dur, nextId, holders, ph, cur, at, fresh, pend,
             completed, reported>>
idxVars == <<tmpVol, tmpDur, idxPtr, idxPtrDur, ix, idxReported>>
vars == <<logVars, idxVars, crashes>>

Ids == 1..MaxLines
Line == [id : Ids, whole : BOOLEAN]
IdxSteps == {"idle", "writing", "written", "synced", "copying", "renamed",
             "dirsynced", "done", "dead"}

WholeIn(s) == {s[i].id : i \in {j \in 1..Len(s) : s[j].whole}}
AllWhole(s) == \A i \in 1..Len(s) : s[i].whole
\* A positional write of one line: it replaces the slot or extends the file.
WriteSlot(s, i, r) == IF i <= Len(s) THEN [s EXCEPT ![i] = r] ELSE Append(s, r)
\* The file without its torn tail: what inspectTail's good_end keeps.
Cut(s) == IF Len(s) > 0 /\ ~s[Len(s)].whole THEN SubSeq(s, 1, Len(s) - 1) ELSE s
\* What a sync of the log leaves durable.
Synced(s) == IF Bug = "sync_acks_early" THEN dur ELSE s
\* What a reader of the index name sees.
IdxSeen == CASE idxPtr = "old" -> "v0"
           [] idxPtr = "copying" -> "partial"
           [] OTHER -> tmpVol

Init ==
    /\ vol = <<>>
    /\ dur = <<>>
    /\ nextId = 1
    /\ holders = {}
    /\ ph = [p \in Procs |-> "out"]
    /\ cur = [p \in Procs |-> 0]
    /\ at = [p \in Procs |-> 0]
    /\ fresh = [p \in Procs |-> FALSE]
    /\ pend = [p \in Procs |-> {}]
    /\ completed = {}
    /\ reported = {}
    /\ crashes = 0
    /\ tmpVol = "none"
    /\ tmpDur = "none"
    /\ idxPtr = "old"
    /\ idxPtrDur = "old"
    /\ ix = "idle"
    /\ idxReported = FALSE

(* The session log.                                                        *)

\* session.zig `acquireLock`: tryLock, exclusive across processes.
Lock(p) ==
    /\ ph[p] = "out"
    /\ holders = {}
    /\ holders' = {p}
    /\ ph' = [ph EXCEPT ![p] = "locked"]
    /\ UNCHANGED <<vol, dur, nextId, cur, at, fresh, pend, completed, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

\* log.zig `Log.open`: length, cut a torn tail with setLength, sync, and
\* write next at the end of the last whole line.
Open(p) ==
    /\ ph[p] = "locked"
    /\ LET kept == IF Bug = "cut_is_noop" THEN vol ELSE Cut(vol)
       IN /\ vol' = kept
          /\ dur' = Synced(kept)
          /\ at' = [at EXCEPT ![p] = Len(Cut(vol))]
    /\ ph' = [ph EXCEPT ![p] = "open"]
    /\ fresh' = [fresh EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<nextId, holders, cur, pend, completed, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

\* log.zig `Log.append`: writeAt at the log's end. The line is torn until
\* all its bytes land.
BeginWrite(p) ==
    /\ ph[p] = "open"
    /\ cur[p] = 0
    /\ nextId <= MaxLines
    /\ vol' = WriteSlot(vol, at[p] + 1, [id |-> nextId, whole |-> FALSE])
    /\ cur' = [cur EXCEPT ![p] = nextId]
    /\ nextId' = nextId + 1
    /\ fresh' = [fresh EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<dur, holders, ph, at, pend, completed, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

FinishWrite(p) ==
    /\ cur[p] # 0
    /\ at[p] + 1 <= Len(vol)
    /\ vol[at[p] + 1].id = cur[p]
    /\ vol' = [vol EXCEPT ![at[p] + 1].whole = TRUE]
    /\ at' = [at EXCEPT ![p] = at[p] + 1]
    /\ cur' = [cur EXCEPT ![p] = 0]
    /\ pend' = [pend EXCEPT ![p] = pend[p] \cup {cur[p]}]
    /\ completed' = completed \cup {cur[p]}
    /\ UNCHANGED <<dur, nextId, holders, ph, fresh, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

\* session.zig `syncThrough`: sync, then report what was written before it.
SyncLog(p) ==
    /\ ph[p] \in {"open", "draining"}
    /\ cur[p] = 0
    /\ pend[p] # {}
    /\ dur' = Synced(vol)
    /\ reported' = reported \cup pend[p]
    /\ pend' = [pend EXCEPT ![p] = {}]
    /\ ph' = [ph EXCEPT ![p] = IF ph[p] = "draining" THEN "out" ELSE ph[p]]
    /\ UNCHANGED <<vol, nextId, holders, cur, at, fresh, completed>>
    /\ UNCHANGED <<idxVars, crashes>>

\* session.zig `close`: sync what is written, then release the lock.
Unlock(p) ==
    /\ ph[p] = "open"
    /\ cur[p] = 0
    /\ pend[p] = {} \/ Bug = "unlock_before_sync"
    /\ holders' = holders \ {p}
    /\ ph' = [ph EXCEPT ![p] = IF pend[p] = {} THEN "out" ELSE "draining"]
    /\ fresh' = [fresh EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<vol, dur, nextId, cur, at, pend, completed, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

\* fx dies. The system releases its lock and keeps the bytes it wrote,
\* unless the host kept them in a buffer of the process.
ProcessCrash(p) ==
    /\ ph[p] # "out"
    /\ vol' = IF Bug = "write_buffered" /\ p \in holders THEN dur ELSE vol
    /\ holders' = holders \ {p}
    /\ ph' = [ph EXCEPT ![p] = "out"]
    /\ cur' = [cur EXCEPT ![p] = 0]
    /\ at' = [at EXCEPT ![p] = 0]
    /\ fresh' = [fresh EXCEPT ![p] = FALSE]
    /\ pend' = [pend EXCEPT ![p] = {}]
    /\ UNCHANGED <<dur, nextId, completed, reported>>
    /\ UNCHANGED <<idxVars, crashes>>

(* The index replace: catalog.zig `writeFresh`.                            *)

WriteTmpBegin ==
    /\ ix = "idle"
    /\ tmpVol' = "partial"
    /\ ix' = "writing"
    /\ UNCHANGED <<tmpDur, idxPtr, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

WriteTmpEnd ==
    /\ ix = "writing"
    /\ tmpVol' = "v1"
    /\ ix' = "written"
    /\ UNCHANGED <<tmpDur, idxPtr, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

SyncTmp ==
    /\ ix = "written"
    /\ tmpDur' = tmpVol
    /\ ix' = "synced"
    /\ UNCHANGED <<tmpVol, idxPtr, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

Rename ==
    /\ ix = "synced"
    /\ IF Bug = "rename_not_atomic"
       THEN idxPtr' = "copying" /\ ix' = "copying"
       ELSE idxPtr' = "new" /\ ix' = "renamed"
    /\ UNCHANGED <<tmpVol, tmpDur, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

CopyEnd ==
    /\ ix = "copying"
    /\ idxPtr' = "new"
    /\ ix' = "renamed"
    /\ UNCHANGED <<tmpVol, tmpDur, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

SyncDir ==
    /\ ix = "renamed"
    /\ idxPtrDur' = idxPtr
    /\ ix' = "dirsynced"
    /\ UNCHANGED <<tmpVol, tmpDur, idxPtr, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

ReportIdx ==
    /\ ix = "dirsynced"
    /\ idxReported' = TRUE
    /\ ix' = "done"
    /\ UNCHANGED <<tmpVol, tmpDur, idxPtr, idxPtrDur>>
    /\ UNCHANGED <<logVars, crashes>>

\* The rewriting process dies; what it wrote stays in the page cache.
RewriterCrash ==
    /\ ix \notin {"idle", "done", "dead"}
    /\ ix' = "dead"
    /\ UNCHANGED <<tmpVol, tmpDur, idxPtr, idxPtrDur, idxReported>>
    /\ UNCHANGED <<logVars, crashes>>

(* The OS goes down: only synced bytes and synced names survive.           *)
MachineCrash ==
    /\ crashes < MaxMachineCrashes
    /\ vol' = dur
    /\ holders' = {}
    /\ ph' = [p \in Procs |-> "out"]
    /\ cur' = [p \in Procs |-> 0]
    /\ at' = [p \in Procs |-> 0]
    /\ fresh' = [p \in Procs |-> FALSE]
    /\ pend' = [p \in Procs |-> {}]
    /\ tmpVol' = tmpDur
    /\ idxPtr' = idxPtrDur
    /\ ix' = IF ix = "done" THEN "done" ELSE "dead"
    /\ crashes' = crashes + 1
    /\ UNCHANGED <<dur, nextId, completed, reported>>
    /\ UNCHANGED <<tmpDur, idxPtrDur, idxReported>>

Next ==
    \/ \E p \in Procs :
        \/ Lock(p)
        \/ Open(p)
        \/ BeginWrite(p)
        \/ FinishWrite(p)
        \/ SyncLog(p)
        \/ Unlock(p)
        \/ ProcessCrash(p)
    \/ WriteTmpBegin
    \/ WriteTmpEnd
    \/ SyncTmp
    \/ Rename
    \/ CopyEnd
    \/ SyncDir
    \/ ReportIdx
    \/ RewriterCrash
    \/ MachineCrash

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ vol \in Seq(Line) /\ Len(vol) <= MaxLines
    /\ dur \in Seq(Line) /\ Len(dur) <= MaxLines
    /\ nextId \in 1..(MaxLines + 1)
    /\ holders \subseteq Procs
    /\ ph \in [Procs -> {"out", "locked", "open", "draining"}]
    /\ cur \in [Procs -> 0..MaxLines]
    /\ at \in [Procs -> 0..MaxLines]
    /\ fresh \in [Procs -> BOOLEAN]
    /\ pend \in [Procs -> SUBSET Ids]
    /\ completed \subseteq Ids
    /\ reported \subseteq Ids
    /\ crashes \in 0..MaxMachineCrashes
    /\ tmpVol \in {"none", "partial", "v1"}
    /\ tmpDur \in {"none", "partial", "v1"}
    /\ idxPtr \in {"old", "copying", "new"}
    /\ idxPtrDur \in {"old", "new"}
    /\ ix \in IdxSteps
    /\ idxReported \in BOOLEAN

AckedSurvive ==
    /\ reported \subseteq WholeIn(vol)
    /\ idxReported => IdxSeen = "v1"

RenameWhole == IdxSeen \in {"v0", "v1"}

LockHeldAcrossWrite ==
    \A p \in Procs : (cur[p] # 0 \/ pend[p] # {}) => holders = {p}

OpenIsClean ==
    \A p \in Procs : fresh[p] => (Len(vol) = at[p] /\ AllWhole(vol))

NoLossWithoutCrash == crashes = 0 => completed \subseteq WholeIn(vol)
=============================================================================
