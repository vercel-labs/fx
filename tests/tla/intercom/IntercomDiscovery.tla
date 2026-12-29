-------------------------- MODULE IntercomDiscovery --------------------------
(***************************************************************************)
(* Discovery v2 non-atomic model for `<fx home>/intercom/v2/<scope>/`.     *)
(*                                                                         *)
(* Each offer acquires a scope-level `.take.lock`, allocates a unique      *)
(* inode and nonce in `.tmp/`, locks it exclusively, verifies no live peer *)
(* holds the same session id, and renames the lock into `<scope>/`.        *)
(* Records are written to a unique `.tmp/*.tmp` file, fsynced, and renamed *)
(* over `<id>.<nonce>.json` so readers never observe a rewrite gap. A      *)
(* pruning scanner inspects a stale lock, checks `(dev, ino)` (`stillAt`)  *)
(* and local host ownership, and only then unlinks.                        *)
(*                                                                         *)
(* Empty slots use typed sentinel records (`ino = 0`) rather than `"none"` *)
(* so TLC never compares a record against a string (`RecordValue.equals`). *)
(*                                                                         *)
(* Mutants:                                                                *)
(*   "aba-unlink"   pruner skips `stillAt`, allowing unlink of a newly     *)
(*                  installed inode after an ABA race.                     *)
(*   "rewrite-gap"  writer unlinks the old `.json` before renaming the     *)
(*                  new one, exposing a transient missing record.          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Procs,          \* interactive processes (including optional foreign proc)
    ForeignProcs,   \* subset of Procs running on another host
    Ids,            \* session identifiers
    MaxEpoch,       \* bound on nonce/inode counter
    AllowFaults,    \* TRUE enables transient unreadable faults
    Mutant          \* "none" | "aba-unlink" | "rewrite-gap"

NoHeld == [present |-> FALSE, id |-> "none", ino |-> 0]
NoLock == [present |-> FALSE, ino |-> 0, live |-> FALSE, foreign |-> FALSE]
NoJson == [present |-> FALSE, ino |-> 0, ver |-> 0, foreign |-> FALSE]
NoCand == NoHeld

VARIABLES
    painted,        \* [Procs -> BOOLEAN]
    chat,           \* [Procs -> Ids \cup {"none"}]
    held,           \* [Procs -> NoHeld \cup [present: {TRUE}, id: Ids, ino: 1..MaxEpoch]]
    dir_lock,       \* [Ids -> NoLock \cup [present: {TRUE}, ino: 1..MaxEpoch, live: BOOLEAN, foreign: BOOLEAN]]
    dir_json,       \* [Ids -> NoJson \cup [present: {TRUE}, ino: 1..MaxEpoch, ver: Nat, foreign: BOOLEAN]]
    unreadable,     \* [Ids -> BOOLEAN]
    prune_cand,     \* NoCand \cup [present: {TRUE}, id: Ids, ino: 1..MaxEpoch]
    epoch,          \* next unique inode/nonce
    ver             \* monotonic record version

vars == <<painted, chat, held, dir_lock, dir_json, unreadable, prune_cand, epoch, ver>>

Init ==
    /\ painted = [p \in Procs |-> FALSE]
    /\ chat = [p \in Procs |-> "none"]
    /\ held = [p \in Procs |-> NoHeld]
    /\ dir_lock = [i \in Ids |-> NoLock]
    /\ dir_json = [i \in Ids |-> NoJson]
    /\ unreadable = [i \in Ids |-> FALSE]
    /\ prune_cand = NoCand
    /\ epoch = 1
    /\ ver = 1

OpenChat(p, i) ==
    /\ chat[p] = "none"
    /\ ~held[p].present
    /\ chat' = [chat EXCEPT ![p] = i]
    /\ UNCHANGED <<painted, held, dir_lock, dir_json, unreadable, prune_cand, epoch, ver>>

Paint(p) ==
    /\ ~painted[p]
    /\ painted' = [painted EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<chat, held, dir_lock, dir_json, unreadable, prune_cand, epoch, ver>>

TakeOffer(p) ==
    /\ painted[p]
    /\ chat[p] # "none"
    /\ ~held[p].present
    /\ epoch <= MaxEpoch
    /\ LET i == chat[p] IN
       /\ (~dir_lock[i].present \/ ~dir_lock[i].live)
       /\ held' = [held EXCEPT ![p] = [present |-> TRUE, id |-> i, ino |-> epoch]]
       /\ dir_lock' = [dir_lock EXCEPT ![i] = [present |-> TRUE, ino |-> epoch, live |-> TRUE, foreign |-> (p \in ForeignProcs)]]
       /\ dir_json' = [dir_json EXCEPT ![i] = [present |-> TRUE, ino |-> epoch, ver |-> ver, foreign |-> (p \in ForeignProcs)]]
       /\ epoch' = epoch + 1
       /\ ver' = ver + 1
    /\ UNCHANGED <<painted, chat, unreadable, prune_cand>>

RewriteOffer(p) ==
    /\ held[p].present
    /\ ver <= MaxEpoch + 2
    /\ LET h == held[p] IN
       IF Mutant = "rewrite-gap" THEN
           /\ dir_json[h.id].present
           /\ dir_json' = [dir_json EXCEPT ![h.id] = NoJson]
           /\ ver' = ver + 1
       ELSE
           /\ dir_json' = [dir_json EXCEPT ![h.id] = [present |-> TRUE, ino |-> h.ino, ver |-> ver, foreign |-> (p \in ForeignProcs)]]
           /\ ver' = ver + 1
    /\ UNCHANGED <<painted, chat, held, dir_lock, unreadable, prune_cand, epoch>>

Withdraw(p) ==
    /\ held[p].present
    /\ LET h == held[p] IN
       /\ dir_json' = IF dir_json[h.id].present /\ dir_json[h.id].ino = h.ino
                      THEN [dir_json EXCEPT ![h.id] = NoJson] ELSE dir_json
       /\ dir_lock' = IF dir_lock[h.id].present /\ dir_lock[h.id].ino = h.ino
                      THEN [dir_lock EXCEPT ![h.id] = NoLock] ELSE dir_lock
    /\ held' = [held EXCEPT ![p] = NoHeld]
    /\ chat' = [chat EXCEPT ![p] = "none"]
    /\ UNCHANGED <<painted, unreadable, prune_cand, epoch, ver>>

Crash(p) ==
    /\ held[p].present
    /\ LET h == held[p] IN
       /\ dir_lock' = IF dir_lock[h.id].present /\ dir_lock[h.id].ino = h.ino
                      THEN [dir_lock EXCEPT ![h.id] = [@ EXCEPT !.live = FALSE]] ELSE dir_lock
    /\ held' = [held EXCEPT ![p] = NoHeld]
    /\ chat' = [chat EXCEPT ![p] = "none"]
    /\ UNCHANGED <<painted, dir_json, unreadable, prune_cand, epoch, ver>>

\* Non-atomic prune step 1: inspect an unlocked local stale lock and remember its inode.
BeginPrune(i) ==
    /\ ~prune_cand.present
    /\ dir_lock[i].present
    /\ ~dir_lock[i].live
    /\ ~dir_lock[i].foreign
    /\ ~unreadable[i]
    /\ prune_cand' = [present |-> TRUE, id |-> i, ino |-> dir_lock[i].ino]
    /\ UNCHANGED <<painted, chat, held, dir_lock, dir_json, unreadable, epoch, ver>>

\* Non-atomic prune step 2: unlink only when `stillAt` matches (unless mutant skips it).
FinishPrune ==
    /\ prune_cand.present
    /\ LET c == prune_cand IN
       IF Mutant = "aba-unlink" \/ (dir_lock[c.id].present /\ dir_lock[c.id].ino = c.ino) THEN
           /\ dir_json' = [dir_json EXCEPT ![c.id] = NoJson]
           /\ dir_lock' = [dir_lock EXCEPT ![c.id] = NoLock]
       ELSE
           UNCHANGED <<dir_lock, dir_json>>
    /\ prune_cand' = NoCand
    /\ UNCHANGED <<painted, chat, held, unreadable, epoch, ver>>

ToggleFault(i) ==
    /\ AllowFaults
    /\ unreadable' = [unreadable EXCEPT ![i] = ~unreadable[i]]
    /\ UNCHANGED <<painted, chat, held, dir_lock, dir_json, prune_cand, epoch, ver>>

Next ==
    \/ \E p \in Procs, i \in Ids : OpenChat(p, i)
    \/ \E p \in Procs : Paint(p) \/ TakeOffer(p) \/ RewriteOffer(p) \/ Withdraw(p) \/ Crash(p)
    \/ \E i \in Ids : BeginPrune(i) \/ ToggleFault(i)
    \/ FinishPrune

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ painted \in [Procs -> BOOLEAN]
    /\ epoch \in 1..(MaxEpoch + 1)

PaintFirst ==
    \A p \in Procs : ~painted[p] => ~held[p].present

OneOwner ==
    \A p1, p2 \in Procs :
        (p1 # p2 /\ held[p1].present /\ held[p2].present) => held[p1].id # held[p2].id

NoLiveUnlink ==
    \A p \in Procs :
        held[p].present =>
            /\ dir_lock[held[p].id].present
            /\ dir_lock[held[p].id].ino = held[p].ino
            /\ dir_lock[held[p].id].live

OpenRecordStays ==
    \A p \in Procs :
        held[p].present =>
            /\ dir_json[held[p].id].present
            /\ dir_json[held[p].id].ino = held[p].ino

=============================================================================
