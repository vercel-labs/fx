----------------------------- MODULE Catalog -----------------------------
(***************************************************************************)
(* Step: L3 catalog (index.jsonl).                                        *)
(*                                                                         *)
(* The index is derived, and it caches what a listing shows of a session: *)
(* the time of its newest message and how many turns it ended. Publishing *)
(* a folder happens before its index put; delete renames the folder to    *)
(* .trash before its tombstone, then purges it. A crash can land between  *)
(* any two steps and forgets owed index writes, so an entry can fall      *)
(* behind its log; the next listing reads that log again and writes the   *)
(* entry from it (Repair, D107). list() filters out entries whose folder  *)
(* is missing and appends a tombstone for them (Heal). rebuild()          *)
(* re-derives the index from live folders and purges .trash, atomically   *)
(* under index.lock.                                                      *)
(*                                                                         *)
(* Design: system-design.md "Concurrency And Ordering" (index),          *)
(* "Reliability And Recovery", and D107.                                  *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANT Ids
CONSTANT MaxTurns     \* the most turns one session's log holds here

VARIABLES
    dir,          \* [Ids -> {"none", "live", "trash", "gone"}]
    index,        \* a sequence of [id, op, turns], op \in {"put", "del"}
    pending,      \* [Ids -> {"none", "put", "del"}]: index write still owed
    everDeleted,  \* ghost: ids that were ever deleted
    logTurns,     \* [Ids -> 0..MaxTurns]: turns ended in the session's log
    dropped       \* ghost: ids whose owed put a crash dropped

vars == <<dir, index, pending, everDeleted, logTurns, dropped>>

Newest(s) == {i \in 1..Len(index) : index[i].id = s}

LastOp(s) ==
    LET is == Newest(s) IN
    IF is = {} THEN "none"
    ELSE index[CHOOSE i \in is : \A j \in is : j <= i].op

\* What the index holds of the log's turn count, 0 when it holds nothing.
LastTurns(s) ==
    LET is == Newest(s) IN
    IF is = {} THEN 0
    ELSE index[CHOOSE i \in is : \A j \in is : j <= i].turns

Indexed == {s \in Ids : LastOp(s) = "put"}
Live == {s \in Ids : dir[s] = "live"}

\* A scan also finds published folders whose first put never reached the index.
Unindexed == {s \in Live : LastOp(s) = "none"}
Listed == {s \in Indexed : dir[s] = "live"} \cup Unindexed

TypeOK ==
    /\ dir \in [Ids -> {"none", "live", "trash", "gone"}]
    /\ pending \in [Ids -> {"none", "put", "del"}]
    /\ everDeleted \subseteq Ids
    /\ logTurns \in [Ids -> 0..MaxTurns]
    /\ dropped \subseteq Ids
    /\ \A i \in 1..Len(index) :
        /\ index[i].id \in Ids
        /\ index[i].op \in {"put", "del"}
        /\ index[i].turns \in 0..MaxTurns

Init ==
    /\ dir = [s \in Ids |-> "none"]
    /\ index = <<>>
    /\ pending = [s \in Ids |-> "none"]
    /\ everDeleted = {}
    /\ logTurns = [s \in Ids |-> 0]
    /\ dropped = {}

\* First save: rename .tmp/{id} to {id}; the index put is owed next.
Publish(s) ==
    /\ dir[s] = "none"
    /\ dir' = [dir EXCEPT ![s] = "live"]
    /\ pending' = [pending EXCEPT ![s] = "put"]
    /\ UNCHANGED <<index, everDeleted, logTurns, dropped>>

IndexPut(s) ==
    /\ pending[s] = "put"
    /\ index' = Append(index, [id |-> s, op |-> "put", turns |-> logTurns[s]])
    /\ pending' = [pending EXCEPT ![s] = "none"]
    /\ UNCHANGED <<dir, everDeleted, logTurns, dropped>>

\* A turn ends: the log moves, and its entry is owed at once, so a close that
\* a crash or a closed tab never reaches cannot leave the entry behind.
EndTurn(s) ==
    /\ dir[s] = "live"
    /\ logTurns[s] < MaxTurns
    /\ logTurns' = [logTurns EXCEPT ![s] = logTurns[s] + 1]
    /\ pending' = [pending EXCEPT ![s] = "put"]
    /\ UNCHANGED <<dir, index, everDeleted, dropped>>

\* delete(): rename {id} to .trash/{id}; the tombstone is owed next.
Trash(s) ==
    /\ dir[s] = "live"
    /\ pending[s] = "none"
    /\ dir' = [dir EXCEPT ![s] = "trash"]
    /\ pending' = [pending EXCEPT ![s] = "del"]
    /\ everDeleted' = everDeleted \cup {s}
    /\ UNCHANGED <<index, logTurns, dropped>>

IndexDel(s) ==
    /\ pending[s] = "del"
    /\ index' = Append(index, [id |-> s, op |-> "del", turns |-> 0])
    /\ pending' = [pending EXCEPT ![s] = "none"]
    /\ UNCHANGED <<dir, everDeleted, logTurns, dropped>>

Purge(s) ==
    /\ dir[s] = "trash"
    /\ pending[s] = "none"
    /\ dir' = [dir EXCEPT ![s] = "gone"]
    /\ UNCHANGED <<index, pending, everDeleted, logTurns, dropped>>

\* A resume, a title, workspace or language change, or a turn's end rewrites
\* the entry of a live session (D42, D107). The session holds its writer lock
\* throughout, and delete needs that lock (Busy), so no Trash lands inside
\* it. Over a missing entry, such as a publish put a crash forgot, it heals;
\* over an entry the log has moved past, it catches the entry up.
Refresh(s) ==
    /\ dir[s] = "live"
    /\ \/ LastOp(s) # "put"
       \/ LastTurns(s) # logTurns[s]
    /\ index' = Append(index, [id |-> s, op |-> "put", turns |-> logTurns[s]])
    /\ pending' = [pending EXCEPT ![s] = "none"]
    /\ UNCHANGED <<dir, everDeleted, logTurns, dropped>>

\* A crash forgets every owed index write, and records which entries it left
\* behind so a listing can tell "never owed" from "owed and lost". A config
\* that models no turns (MaxTurns = 0) can lose no such write, so it keeps
\* the earlier design's states exactly.
Crash ==
    /\ \E s \in Ids : pending[s] # "none"
    /\ pending' = [s \in Ids |-> "none"]
    /\ dropped' = IF MaxTurns = 0 THEN dropped
                   ELSE dropped \cup {s \in Ids : pending[s] = "put"}
    /\ UNCHANGED <<dir, index, everDeleted, logTurns>>

\* list(): an entry whose log no longer matches it is read again and written
\* from that log, so a listing never shows a time or a turn count the log
\* does not hold (D107).
Repair(s) ==
    /\ MaxTurns > 0
    /\ s \in Listed
    /\ dir[s] = "live"
    /\ s \in dropped
    /\ index' = Append(index, [id |-> s, op |-> "put", turns |-> logTurns[s]])
    /\ dropped' = dropped \ {s}
    /\ UNCHANGED <<dir, pending, everDeleted, logTurns>>

\* list() self-heal: tombstone an indexed id whose folder is missing.
Heal(s) ==
    /\ s \in Indexed
    /\ dir[s] # "live"
    /\ index' = Append(index, [id |-> s, op |-> "del", turns |-> 0])
    /\ UNCHANGED <<dir, pending, everDeleted, logTurns, dropped>>

\* rebuild(): a fresh index with one put per live folder, then one del per
\* tombstoned id, each group in any order; .trash is purged. Tombstones
\* survive so a deleted id can never be re-imported or listed again. Owed
\* writes are dropped because the fresh index already reflects the folders,
\* and so is every entry a crash left behind.
Tombstoned == {s \in Ids : LastOp(s) = "del"}

Rebuild ==
    /\ LET n == Cardinality(Live)
           m == Cardinality(Tombstoned)
       IN \E order \in [1..n -> Live], gone \in [1..m -> Tombstoned] :
          /\ \A i, j \in 1..n : i # j => order[i] # order[j]
          /\ \A i, j \in 1..m : i # j => gone[i] # gone[j]
          /\ index' = [i \in 1..n |-> [id |-> order[i], op |-> "put", turns |-> logTurns[order[i]]]]
                      \o [i \in 1..m |-> [id |-> gone[i], op |-> "del", turns |-> 0]]
    /\ dir' = [s \in Ids |-> IF dir[s] = "trash" THEN "gone" ELSE dir[s]]
    /\ pending' = [s \in Ids |-> "none"]
    /\ dropped' = {}
    /\ UNCHANGED <<everDeleted, logTurns>>

Next ==
    \/ \E s \in Ids :
          \/ Publish(s)
          \/ IndexPut(s)
          \/ EndTurn(s)
          \/ Refresh(s)
          \/ Trash(s)
          \/ IndexDel(s)
          \/ Purge(s)
          \/ Repair(s)
          \/ Heal(s)
    \/ Crash
    \/ Rebuild

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

\* list() never returns a session whose folder is gone.
ListedAreLive == Listed \subseteq Live
AllLiveListed == Live \subseteq Listed

\* A deleted id never comes back, in the list or on disk.
NoResurrection ==
    \A s \in everDeleted : s \notin Listed /\ dir[s] # "live"

\* The index only ever names ids that were published.
IndexNamesPublished ==
    \A i \in 1..Len(index) : dir[index[i].id] # "none"

(* The list is right: once nothing more is owed, every listed session shows  *)
(* the turn count its log holds, unless a crash dropped that write and a    *)
(* listing has not read the log again yet (D107).                          *)
AtRest == \A s \in Ids : pending[s] = "none"

FreshListing ==
    AtRest =>
    \A s \in Listed \ dropped : LastTurns(s) = logTurns[s]

(* The index is append-only, so the checker bounds how long it grows     *)
(* before a rebuild folds it. Every property here is about the newest     *)
(* record of a session, and three sessions cannot need more records than  *)
(* this.                                                                  *)
IndexBounded == Len(index) <= 8

(* Action property: right after rebuild(), the index lists exactly the *)
(* live folders.                                                        *)
RebuildIsExact == [][Rebuild => (Indexed' = Live')]_vars
=============================================================================
