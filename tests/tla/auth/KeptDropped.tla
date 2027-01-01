---------------------------- MODULE KeptDropped ----------------------------
(***************************************************************************)
(* The count of kept sign-outs that fx dropped before it could revoke them *)
(* (`src/core/auth/pending_revocation.zig` `List.dropped`), across fx      *)
(* processes that retry the same record at the same time, and that can    *)
(* die at any step: a closed window's SIGHUP ends `fx mcp logout` or       *)
(* `fx logout codex` at once, and so do SIGKILL and a crash.              *)
(*                                                                         *)
(* A retry reads the count under the record's lock, its caller tells the  *)
(* person or fails to, then ends the retry's part: told or not told.      *)
(*                                                                         *)
(*   hold      (the design) The count stays in the record. The retry      *)
(*             holds it with its lease while it tells (`List.telling`),   *)
(*             and a told end takes out only what that lease holds        *)
(*             (`endDropped`). Another retry leaves a live hold alone,    *)
(*             and takes again a hold whose fx died or whose lease ended. *)
(*   move      (fx before) The retry moves the count out of the record    *)
(*             before it tells, and a not-told end puts it back.          *)
(*   subtract  The count stays, with no hold, and a told end subtracts    *)
(*             what the retry read.                                        *)
(*                                                                         *)
(* The record keeps a number; the model keeps the set of drops it counts, *)
(* so that it can say which drops a person heard of. HoldInRecord shows   *)
(* that the code's numbers match the sets: a hold is always part of the   *)
(* count, so taking its number out takes out exactly its drops.           *)
(*                                                                         *)
(* NeverLost: every drop that nobody told is still counted in the record, *)
(* so the next retry tells it (RULES D9). A drop told twice is allowed.       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,     \* the fx processes that retry the record
    MaxDrops,  \* how many sign-outs are dropped in all
    Design,    \* "hold" | "move" | "subtract"
    Mutant     \* "none" | "clear_all" | "any_hold"

VARIABLES
    pending,    \* the drops the record counts
    holdIds,    \* the drops the record's hold covers
    holdOwner,  \* the fx whose lease holds them
    holdLease,  \* that lease; 0 when nothing is held
    made,       \* every drop so far
    told,       \* the drops some fx told the person of
    pc,         \* each fx: "idle", "telling", "told", "untold", "done", "dead"
    mine,       \* the drops each fx read to tell
    lease,      \* each fx's lease, unique; 0 before its retry
    nextLease,
    expired,    \* the leases whose time ended
    retaken     \* a retry took a hold that another fx's lease held before

vars == <<pending, holdIds, holdOwner, holdLease, made, told, pc, mine, lease, nextLease, expired, retaken>>

Drops == 1..MaxDrops
Leases == 0..Cardinality(Procs)
SomeProc == CHOOSE p \in Procs : TRUE
Min(a, b) == IF a < b THEN a ELSE b

TypeOK ==
    /\ pending \subseteq Drops
    /\ holdIds \subseteq Drops
    /\ holdOwner \in Procs
    /\ holdLease \in Leases
    /\ made \subseteq Drops
    /\ told \subseteq Drops
    /\ pc \in [Procs -> {"idle", "telling", "told", "untold", "done", "dead"}]
    /\ mine \in [Procs -> SUBSET Drops]
    /\ lease \in [Procs -> Leases]
    /\ nextLease \in 1..(Cardinality(Procs) + 1)
    /\ expired \subseteq Leases
    /\ retaken \in BOOLEAN

Init ==
    /\ pending = {}
    /\ holdIds = {}
    /\ holdOwner = SomeProc
    /\ holdLease = 0
    /\ made = {}
    /\ told = {}
    /\ pc = [p \in Procs |-> "idle"]
    /\ mine = [p \in Procs |-> {}]
    /\ lease = [p \in Procs |-> 0]
    /\ nextLease = 1
    /\ expired = {}
    /\ retaken = FALSE

\* `Lease.live`: its fx runs and its time has not ended.
HoldLive == holdLease # 0 /\ pc[holdOwner] # "dead" /\ holdLease \notin expired

\* A sign-out is dropped unrevoked, past the limit or in a record fx cannot read.
Drop ==
    /\ Cardinality(made) < MaxDrops
    /\ LET d == Cardinality(made) + 1 IN
        /\ made' = made \cup {d}
        /\ pending' = pending \cup {d}
    /\ UNCHANGED <<holdIds, holdOwner, holdLease, told, pc, mine, lease, nextLease, expired, retaken>>

\* `retryAt`, under the record's lock: what this retry tells.
Claim(p) ==
    /\ pc[p] = "idle"
    /\ lease' = [lease EXCEPT ![p] = nextLease]
    /\ nextLease' = nextLease + 1
    /\ pc' = [pc EXCEPT ![p] = "telling"]
    /\ CASE Design = "hold" ->
            IF pending # {} /\ ~HoldLive
            THEN /\ holdIds' = pending
                 /\ holdOwner' = p
                 /\ holdLease' = nextLease
                 /\ retaken' = (retaken \/ holdLease # 0)
                 /\ mine' = [mine EXCEPT ![p] = pending]
                 /\ UNCHANGED pending
            \* A live fx tells it now, or nothing is dropped.
            ELSE /\ mine' = [mine EXCEPT ![p] = {}]
                 /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, retaken>>
         [] Design = "move" ->
            /\ mine' = [mine EXCEPT ![p] = pending]
            /\ pending' = {}
            /\ UNCHANGED <<holdIds, holdOwner, holdLease, retaken>>
         [] Design = "subtract" ->
            /\ mine' = [mine EXCEPT ![p] = pending]
            /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, retaken>>
    /\ UNCHANGED <<made, told, expired>>

\* The notice reached the person.
Tell(p) ==
    /\ pc[p] = "telling"
    /\ told' = told \cup mine[p]
    /\ pc' = [pc EXCEPT ![p] = "told"]
    /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, made, mine, lease, nextLease, expired, retaken>>

\* The notice did not reach the person: a hang-up the probe saw, or a full disk.
Miss(p) ==
    /\ pc[p] = "telling"
    /\ pc' = [pc EXCEPT ![p] = "untold"]
    /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, made, told, mine, lease, nextLease, expired, retaken>>

MineHeld(p) == holdLease # 0 /\ holdLease = lease[p]

\* `endDropped(.told)`.
EndTold(p) ==
    /\ pc[p] = "told"
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ CASE Design = "hold" ->
            IF holdLease # 0 /\ (MineHeld(p) \/ Mutant = "any_hold")
            THEN /\ pending' = IF Mutant = "clear_all" THEN {} ELSE pending \ holdIds
                 /\ holdIds' = {}
                 /\ holdLease' = 0
            \* Another retry took the hold after this lease ended; it tells too.
            ELSE UNCHANGED <<pending, holdIds, holdLease>>
         [] Design = "move" -> UNCHANGED <<pending, holdIds, holdLease>>
         [] Design = "subtract" ->
            /\ \E gone \in SUBSET pending :
                /\ Cardinality(gone) = Min(Cardinality(mine[p]), Cardinality(pending))
                /\ pending' = pending \ gone
            /\ UNCHANGED <<holdIds, holdLease>>
    /\ UNCHANGED <<holdOwner, made, told, mine, lease, nextLease, expired, retaken>>

\* `endDropped(.not_told)`.
EndUntold(p) ==
    /\ pc[p] = "untold"
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ CASE Design = "hold" ->
            /\ IF MineHeld(p)
               THEN /\ holdIds' = {}
                    /\ holdLease' = 0
               ELSE UNCHANGED <<holdIds, holdLease>>
            /\ UNCHANGED pending
         [] Design = "move" ->
            /\ pending' = pending \cup mine[p]
            /\ UNCHANGED <<holdIds, holdLease>>
         [] Design = "subtract" -> UNCHANGED <<pending, holdIds, holdLease>>
    /\ UNCHANGED <<holdOwner, made, told, mine, lease, nextLease, expired, retaken>>

\* The end's write fails: the hold stays until its fx exits or its time ends.
EndFails(p) ==
    /\ pc[p] \in {"told", "untold"}
    /\ pc' = [pc EXCEPT ![p] = "done"]
    /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, made, told, mine, lease, nextLease, expired, retaken>>

\* SIGHUP, SIGKILL, or a crash, at any step; or the end of an fx that is done.
Die(p) ==
    /\ pc[p] # "dead"
    /\ pc' = [pc EXCEPT ![p] = "dead"]
    /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, made, told, mine, lease, nextLease, expired, retaken>>

\* A lease's time ends while its fx still runs, such as a slow retry.
Expire(p) ==
    /\ lease[p] # 0
    /\ lease[p] \notin expired
    /\ expired' = expired \cup {lease[p]}
    /\ UNCHANGED <<pending, holdIds, holdOwner, holdLease, made, told, pc, mine, lease, nextLease, retaken>>

\* Every fx ended; the record waits for the next one.
Finished ==
    /\ \A p \in Procs : pc[p] \in {"done", "dead"}
    /\ UNCHANGED vars

Next ==
    \/ Drop
    \/ \E p \in Procs : Claim(p) \/ Tell(p) \/ Miss(p) \/ EndTold(p) \/ EndUntold(p) \/ EndFails(p) \/ Die(p) \/ Expire(p)
    \/ Finished

Spec == Init /\ [][Next]_vars

\* Every drop nobody told is still counted in the record.
NeverLost == Cardinality(made \ told) <= Cardinality(pending)

\* The hold is part of the count, so the code's told end, which subtracts
\* the hold's number from the count, takes out exactly the drops it held.
HoldInRecord == holdLease # 0 => holdIds \subseteq pending

\* Witness: a retry takes a hold another fx left, after it died or its lease ended.
NoRetake == ~retaken

=============================================================================
