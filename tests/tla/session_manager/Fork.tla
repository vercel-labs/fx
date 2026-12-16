------------------------------- MODULE Fork -------------------------------
(***************************************************************************)
(* Step: L2 fork and blobs.                                               *)
(*                                                                         *)
(* A blob file lands before any line can reference it. A fork copies     *)
(* lines 2..S of its source at a turn boundary and hard-links the        *)
(* source's blobs. Deleting a session removes its folder, log and links. *)
(* Invariants: every blob a live log references exists in that session,  *)
(* unless the disk lost it there, and a fork keeps its copied prefix     *)
(* whatever later happens to its source. A lost blob damages only its   *)
(* session: a fork never copies a line that names one (D39).            *)
(*                                                                         *)
(* Saved permission rules are a setting each save writes whole, in or     *)
(* out of a turn. A fork takes the value its source has when it forks,   *)
(* not the one at S: when the source saved after S, the fork's first     *)
(* batch ends with that newest value (D116). Each session saves only to  *)
(* its own log after, so neither sees the other's later saves.           *)
(*                                                                         *)
(* Design: system-design.md D5, D6, D39 and D116.                         *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

\* MaxSaves bounds the saved-permissions lines in each log. `Fork.cfg`
\* keeps it at 0, so its state space stays as it was; `Fork.mutants.cfg`
\* checks the rules with a smaller one.
CONSTANTS Ids, Blobs, MaxLen, NoBlob, MaxSaves

VARIABLES
    st,      \* [Ids -> {"none", "live", "deleted"}]
    lg,      \* [Ids -> Seq(entry)]: each session's log
    links,   \* [Ids -> SUBSET Blobs]: files present in {id}/blobs/
    base,    \* [Ids -> Seq(entry)]: prefix copied at fork time (<<>> for roots)
    lost,    \* [Ids -> SUBSET Blobs]: blob files the disk lost in that session
    carried  \* [Ids -> RuleValues \cup {NoRules}]: its source's newest rules then

vars == <<st, lg, links, base, lost, carried>>

E(k, b) == [k |-> k, b |-> b]

\* A saved-permissions line's kind names the whole value it saves.
RuleValues == {"rules-a", "rules-b"}
NoRules == "no-rules"

Count(l, k) == Cardinality({i \in 1..Len(l) : l[i].k = k})
IsOpen(l) == Count(l, "start") > Count(l, "commit")

\* The value of the newest saved-permissions line in `l`.
Rules(l) ==
    LET at == {i \in 1..Len(l) : l[i].k \in RuleValues} IN
    IF at = {} THEN NoRules ELSE l[CHOOSE i \in at : \A j \in at : j <= i].k

TypeOK ==
    /\ st \in [Ids -> {"none", "live", "deleted"}]
    /\ links \in [Ids -> SUBSET Blobs]
    /\ lost \in [Ids -> SUBSET Blobs]
    /\ carried \in [Ids -> RuleValues \cup {NoRules}]

Init ==
    /\ st = [s \in Ids |-> "none"]
    /\ lg = [s \in Ids |-> <<>>]
    /\ links = [s \in Ids |-> {}]
    /\ base = [s \in Ids |-> <<>>]
    /\ lost = [s \in Ids |-> {}]
    /\ carried = [s \in Ids |-> NoRules]

Create(s) ==
    /\ st[s] = "none"
    /\ st' = [st EXCEPT ![s] = "live"]
    /\ lg' = [lg EXCEPT ![s] = <<E("created", NoBlob)>>]
    /\ UNCHANGED <<links, base, lost, carried>>

Start(s) ==
    /\ st[s] = "live"
    /\ Len(lg[s]) < MaxLen
    /\ ~IsOpen(lg[s])
    /\ lg' = [lg EXCEPT ![s] = Append(@, E("start", NoBlob))]
    /\ UNCHANGED <<st, links, base, lost, carried>>

Commit(s) ==
    /\ st[s] = "live"
    /\ Len(lg[s]) < MaxLen
    /\ IsOpen(lg[s])
    /\ lg' = [lg EXCEPT ![s] = Append(@, E("commit", NoBlob))]
    /\ UNCHANGED <<st, links, base, lost, carried>>

\* put_blob(): the file is installed before any line can reference it.
PutBlob(s, b) ==
    /\ st[s] = "live"
    /\ b \notin links[s]
    /\ links' = [links EXCEPT ![s] = @ \cup {b}]
    /\ UNCHANGED <<st, lg, base, lost, carried>>

\* append(item{blob}): the manager checks the blob exists in this session.
Item(s, b) ==
    /\ st[s] = "live"
    /\ Len(lg[s]) < MaxLen
    /\ IsOpen(lg[s])
    /\ b \in links[s]
    /\ lg' = [lg EXCEPT ![s] = Append(@, E("item", b))]
    /\ UNCHANGED <<st, links, base, lost, carried>>

\* `/permissions remember` or `revoke` saves the session's whole rule set
\* as one setting, in a turn or between turns. A save changes the value.
SaveRules(s, r) ==
    /\ st[s] = "live"
    /\ Len(lg[s]) < MaxLen
    /\ Cardinality({i \in 1..Len(lg[s]) : lg[s][i].k \in RuleValues}) < MaxSaves
    /\ r # Rules(lg[s])
    /\ lg' = [lg EXCEPT ![s] = Append(@, E(r, NoBlob))]
    /\ UNCHANGED <<st, links, base, lost, carried>>

\* append(set{blobs}): a setting may list blobs, inside a turn or outside it,
\* under the item's rule: the manager checks the blob exists in this
\* session. fx writes such lines when it moves a session off its side folder
\* (D47) and when its compactor keeps records (D50). One per session bounds
\* the states; more such lines behave as more items do.
SetBlob(s, b) ==
    /\ st[s] = "live"
    /\ Len(lg[s]) < MaxLen
    /\ Count(lg[s], "set") = 0
    /\ b \in links[s]
    /\ lg' = [lg EXCEPT ![s] = Append(@, E("set", b))]
    /\ UNCHANGED <<st, links, base, lost, carried>>

\* open(.fork{src, at}): only at a turn boundary, a line where no turn is
\* open, and only over lines whose blobs the source still has (`.last_good`
\* ends before the first that names a lost one, D39). `.turn` ends at a
\* turn's end; `.now` at the last such line, so a setting after the last
\* turn comes too, and `.line` at a line `.now` named earlier, which must
\* still be such a line (D119). Line 1 is new; lines 2..at are copied unchanged;
\* every source blob is hard-linked. When the source saved its rules after
\* `at`, the first batch ends with its newest value (D116).
Fork(src, f, at) ==
    /\ st[src] = "live"
    /\ st[f] = "none"
    /\ at \in 1..Len(lg[src])
    /\ ~IsOpen(SubSeq(lg[src], 1, at))
    /\ \A i \in 2..at : lg[src][i].b # NoBlob => lg[src][i].b \in links[src]
    /\ LET copied == SubSeq(lg[src], 2, at)
           newest == Rules(lg[src])
           carry == IF newest = Rules(SubSeq(lg[src], 1, at)) THEN <<>> ELSE <<E(newest, NoBlob)>> IN
          /\ lg' = [lg EXCEPT ![f] = <<E("created", NoBlob)>> \o copied \o carry]
          /\ base' = [base EXCEPT ![f] = copied]
          /\ carried' = [carried EXCEPT ![f] = newest]
    /\ links' = [links EXCEPT ![f] = links[src]]
    /\ st' = [st EXCEPT ![f] = "live"]
    /\ UNCHANGED lost

\* delete(): the folder, its log and its blob links go away.
Delete(s) ==
    /\ st[s] = "live"
    /\ st' = [st EXCEPT ![s] = "deleted"]
    /\ lg' = [lg EXCEPT ![s] = <<>>]
    /\ links' = [links EXCEPT ![s] = {}]
    /\ lost' = [lost EXCEPT ![s] = {}]
    /\ UNCHANGED <<base, carried>>

\* The disk loses one blob file of a live session (D39).
Lose(s, b) ==
    /\ st[s] = "live"
    /\ b \in links[s]
    /\ links' = [links EXCEPT ![s] = @ \ {b}]
    /\ lost' = [lost EXCEPT ![s] = @ \cup {b}]
    /\ UNCHANGED <<st, lg, base, carried>>

Next ==
    \E s \in Ids :
        \/ Create(s)
        \/ Start(s)
        \/ Commit(s)
        \/ Delete(s)
        \/ \E b \in Blobs : PutBlob(s, b) \/ Item(s, b) \/ SetBlob(s, b) \/ Lose(s, b)
        \/ \E r \in RuleValues : SaveRules(s, r)
        \/ \E f \in Ids, at \in 1..MaxLen : Fork(s, f, at)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

\* Every blob a live log references is present in that session, unless the
\* disk lost it there: a fork never inherits a missing reference.
RefsExist ==
    \A s \in Ids : st[s] = "live" =>
        \A i \in 1..Len(lg[s]) :
            lg[s][i].b # NoBlob => lg[s][i].b \in links[s] \cup lost[s]

\* A fork's copied prefix is intact, whatever happened to its source.
ForkKeepsPrefix ==
    \A f \in Ids : st[f] = "live" =>
        SubSeq(lg[f], 2, Len(base[f]) + 1) = base[f]

\* A fork never starts inside an open turn.
ForkAtBoundary == \A f \in Ids : ~IsOpen(base[f])

\* Line 1 of every live log is `created`.
FirstLine == \A s \in Ids : st[s] = "live" => lg[s][1].k = "created"

\* The length of a fork's log when it was made: line 1, the copied
\* prefix, and the carried rules line when the prefix's rules were not the
\* newest. A root has no prefix and carries none, so its length is 1.
ForkLen(f) == 1 + Len(base[f]) + IF carried[f] = Rules(base[f]) THEN 0 ELSE 1

\* A fork starts with the rules its source had when it forked, whatever
\* either session saves later (D116).
ForkTakesNewestRules ==
    \A f \in Ids : st[f] = "live" =>
        /\ ForkLen(f) <= Len(lg[f])
        /\ Rules(SubSeq(lg[f], 1, ForkLen(f))) = carried[f]
=============================================================================
