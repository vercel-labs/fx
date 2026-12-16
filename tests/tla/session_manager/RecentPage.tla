---------------------------- MODULE RecentPage ----------------------------
(***************************************************************************)
(* Step: the recent file, `.index-recent`, and the first page read from   *)
(* it (D124, `src/core/session_manager/recent.zig`).                       *)
(*                                                                         *)
(* The index (`index.jsonl`) lists sessions in no order. The recent file   *)
(* keeps one scope's newest K root sessions as the folded index held them *)
(* at a known length of one index file, and where its rows stop being     *)
(* known (the boundary). A reader takes that file, folds the index lines  *)
(* appended since, leaves out rows whose folder is gone, and shows the    *)
(* newest L, or says it cannot.                                            *)
(*                                                                         *)
(* Writers: a full listing writes the file from the whole folded index;   *)
(* an append, after index.lock, folds the new lines into it (Refresh);     *)
(* fx's own rewrite of the index writes it for the new index. An older fx *)
(* rewrites the index without it. A kill drops a write in flight, and a   *)
(* file can be damaged. Sessions move in and out of the scope, change     *)
(* time in either direction, and are deleted: the folder goes first, its  *)
(* tombstone follows, and a crash can lose the tombstone.                 *)
(*                                                                         *)
(* A delete renames the folder away before its tombstone, so the folder  *)
(* check alone already hides a deleted row; the fold of the appended      *)
(* tombstones is pinned by the law test in `catalog.zig` instead.          *)
(*                                                                         *)
(* A log ahead of its index line (a lost put, Catalog.tla Repair) is not  *)
(* modeled: only a stat of every session finds it, and the next full      *)
(* listing repairs it (D124).                                             *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    N,        \* sessions are 1..N
    Times,    \* the times a session's newest message can have
    K,        \* rows the file keeps for the scope
    L,        \* rows a first page shows
    MaxLen,   \* the longest index the checker explores
    MaxGen    \* how many times the index file can be replaced

Ids == 1..N

VARIABLES
    index,    \* the index file's records: [id, op \in {"put","del"}, ws \in {"in","out"}, t]
    gen,      \* which index file is current: a rewrite renames a new one in
    dir,      \* [Ids -> {"none", "live", "gone"}]: each session's folder
    file,     \* the recent file: None, Bad, or what a writer renamed in
    writer    \* a write in flight: None, or the file it will rename in

vars == <<index, gen, dir, file, writer>>

None == [kind |-> "none"]
Bad == [kind |-> "bad"]

\* A key sorts first when it is newer, then by the smaller id, as list sorts.
Before(a, b) == a.t > b.t \/ (a.t = b.t /\ a.id < b.id)

Unknown == [i \in Ids |-> [op |-> "none", ws |-> "out", t |-> 0]]

\* The index's fold: each id's newest record, and a tombstone is final.
RECURSIVE FoldFrom(_, _)
FoldFrom(seq, st) ==
    IF seq = <<>> THEN st
    ELSE LET r == Head(seq)
             next == IF st[r.id].op = "del" THEN st
                     ELSE [st EXCEPT ![r.id] = [op |-> r.op, ws |-> r.ws, t |-> r.t]]
         IN FoldFrom(Tail(seq), next)

Fold(seq) == FoldFrom(seq, Unknown)

KeyOf(i, st) == [id |-> i, t |-> st[i].t]
ScopeKeys(st) == {KeyOf(i, st) : i \in {j \in Ids : st[j].op = "put" /\ st[j].ws = "in"}}

\* The newest n keys of a set.
Newest(keys, n) == {k \in keys : Cardinality({j \in keys : Before(j, k)}) < n}
Oldest(keys) == CHOOSE k \in keys : \A j \in keys : j = k \/ Before(j, k)

\* The file a writer makes from the whole index `seq` of index file `g`.
Build(seq, g) ==
    LET keys == ScopeKeys(Fold(seq))
        kept == Newest(keys, K)
        bounded == Cardinality(keys) > K
    IN [kind |-> "file", gen |-> g, covered |-> Len(seq), rows |-> kept,
        bounded |-> bounded,
        boundary |-> IF bounded THEN Oldest(kept) ELSE [id |-> 0, t |-> 0]]

\* Whether the file can place a row with key k: past the boundary, rows the
\* file never knew may sort before it.
Places(f, k) == ~f.bounded \/ ~Before(f.boundary, k)

\* The file's rows after the index lines `seq` that follow what it folds.
RECURSIVE Apply(_, _, _, _)
Apply(f, seq, rows, tomb) ==
    IF seq = <<>> THEN rows
    ELSE LET r == Head(seq)
             without == {k \in rows : k.id # r.id}
             k == [id |-> r.id, t |-> r.t]
         IN IF r.op = "del" THEN Apply(f, Tail(seq), without, tomb \cup {r.id})
            ELSE IF r.id \in tomb THEN Apply(f, Tail(seq), rows, tomb)
            ELSE Apply(f, Tail(seq),
                       IF r.ws = "in" /\ Places(f, k) THEN without \cup {k} ELSE without,
                       tomb)

Delta(f) == SubSeq(index, f.covered + 1, Len(index))
Folded(f) == Apply(f, Delta(f), f.rows, {})

\* The stamp check: the file names the current index file, which is at
\* least as long as what the file folds.
Usable(f) == f.kind = "file" /\ f.gen = gen /\ f.covered <= Len(index)

\* What a reader shows: only rows whose folder is there, and nothing when
\* rows past the boundary would be needed to fill the page.
Unanswered == [known |-> FALSE, rows |-> {}]

FirstPage ==
    IF ~Usable(file) THEN Unanswered
    ELSE LET shown == {k \in Folded(file) : dir[k.id] = "live"}
         IN IF Cardinality(shown) < L /\ file.bounded THEN Unanswered
            ELSE [known |-> TRUE, rows |-> Newest(shown, L)]

\* What a full listing shows: the whole fold, without gone folders.
FullPage ==
    LET st == Fold(index)
    IN Newest({k \in ScopeKeys(st) : dir[k.id] = "live"}, L)

\* The file after the lines appended since it, cut back to K rows.
Refreshed(f) ==
    LET rows == Folded(f)
        cut == Cardinality(rows) > K
        kept == IF cut THEN Newest(rows, K) ELSE rows
    IN [f EXCEPT !.covered = Len(index), !.rows = kept,
                 !.bounded = f.bounded \/ cut,
                 !.boundary = IF cut THEN Oldest(kept) ELSE f.boundary]

\* An index rewritten from its fold, one record per id in id order.
Record(i, st) == [id |-> i, op |-> st[i].op, ws |-> st[i].ws, t |-> st[i].t]
Rewritten(st) ==
    LET ids == SelectSeq([n \in 1..N |-> n], LAMBDA i : st[i].op # "none")
    IN [n \in 1..Len(ids) |-> Record(ids[n], st)]

TypeOK ==
    /\ dir \in [Ids -> {"none", "live", "gone"}]
    /\ gen \in 0..MaxGen
    /\ \A n \in 1..Len(index) : index[n].id \in Ids /\ index[n].op \in {"put", "del"}

Init ==
    /\ index = <<>>
    /\ gen = 0
    /\ dir = [i \in Ids |-> "none"]
    /\ file = None
    /\ writer = None

\* A save, a turn, a title or workspace change: the session's newest put.
\* Its time may move either way, as a repair from its log can.
Put(i, w, t) ==
    /\ dir[i] # "gone"
    /\ Len(index) < MaxLen
    /\ index' = Append(index, [id |-> i, op |-> "put", ws |-> w, t |-> t])
    /\ dir' = [dir EXCEPT ![i] = "live"]
    /\ UNCHANGED <<gen, file, writer>>

\* delete() renames the folder away first; a crash may lose the tombstone.
Trash(i) ==
    /\ dir[i] = "live"
    /\ dir' = [dir EXCEPT ![i] = "gone"]
    /\ UNCHANGED <<index, gen, file, writer>>

Tombstone(i) ==
    /\ dir[i] = "gone"
    /\ Fold(index)[i].op # "del"
    /\ Len(index) < MaxLen
    /\ index' = Append(index, [id |-> i, op |-> "del", ws |-> "out", t |-> 0])
    /\ UNCHANGED <<gen, dir, file, writer>>

\* A full listing starts writing the file from the index it folded.
WriteStart ==
    /\ writer = None
    /\ writer' = Build(index, gen)
    /\ UNCHANGED <<index, gen, dir, file>>

\* The write's rename: whole, or not at all.
WriteEnd ==
    /\ writer # None
    /\ file' = writer
    /\ writer' = None
    /\ UNCHANGED <<index, gen, dir>>

\* A kill drops the write in flight; its temporary file is never read.
Kill ==
    /\ writer # None
    /\ writer' = None
    /\ UNCHANGED <<index, gen, dir, file>>

\* An append, once it lets index.lock go, starts writing the file again with
\* the lines since folded in; the write ends or is killed as a listing's is.
Refresh ==
    /\ writer = None
    /\ Usable(file)
    /\ file.covered < Len(index)
    /\ writer' = Refreshed(file)
    /\ UNCHANGED <<index, gen, dir, file>>

\* fx rewrites the index and then writes the file for the new one; a kill
\* between them leaves the old file.
RewriteByFx ==
    /\ gen < MaxGen
    /\ writer = None
    /\ LET fresh == Rewritten(Fold(index))
       IN /\ index' = fresh
          /\ gen' = gen + 1
          /\ writer' = Build(fresh, gen + 1)
    /\ UNCHANGED <<dir, file>>

\* An older fx rewrites the index and knows nothing of the file.
RewriteByOlderFx ==
    /\ gen < MaxGen
    /\ index' = Rewritten(Fold(index))
    /\ gen' = gen + 1
    /\ UNCHANGED <<dir, file, writer>>

Damage ==
    /\ file.kind = "file"
    /\ file' = Bad
    /\ UNCHANGED <<index, gen, dir, writer>>

Next ==
    \/ \E i \in Ids, w \in {"in", "out"}, t \in Times : Put(i, w, t)
    \/ \E i \in Ids : Trash(i) \/ Tombstone(i)
    \/ WriteStart \/ WriteEnd \/ Kill \/ Refresh
    \/ RewriteByFx \/ RewriteByOlderFx \/ Damage

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

\* Whenever a reader answers, it shows exactly what a full listing shows.
FirstPageExact ==
    FirstPage.known => FirstPage.rows = FullPage

\* A deleted session never shows on a first page.
NoGoneRow ==
    FirstPage.known => \A k \in FirstPage.rows : dir[k.id] = "live"
=============================================================================
