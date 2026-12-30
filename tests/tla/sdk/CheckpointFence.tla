---------------------------- MODULE CheckpointFence ----------------------------
(***************************************************************************)
(* Fencing and scoping checkpoints in durable sessions: `foldSessionLog`,  *)
(* `checkpointEntry`, `extendLogView`, `memory()`, `world()`, and          *)
(* `saveCheckpoint` in sdk/durable.js, plus `maybeCheckpoint` in           *)
(* sdk/engine.js.                                                          *)
(*                                                                         *)
(* A checkpoint stands for the log through `through` (a record cursor, or  *)
(* 0 for a seed checkpoint) and sits at a slot > `through`. Unlike `lease`,*)
(* `release`, and `record`, a checkpoint does NOT advance the chain head:  *)
(* a fold starting at the checkpoint sets `head = checkpoint.through`, so  *)
(* older workers that ignore `a` read new checkpoints identically.         *)
(*                                                                         *)
(* A new worker attaches `a = head` (its current chain head when saving).  *)
(* Seed checkpoints (`through = 0`) and legacy checkpoints from older      *)
(* workers omit `a` (modeled as `NoA = -1`) and remain valid. A checkpoint *)
(* with `a` is valid iff no rival chained entry continued `a` strictly     *)
(* between `a` and the checkpoint's slot. On an in-band store (`InBand`),  *)
(* a fenced checkpoint is refused before landing; on an out-of-band store, *)
(* it may land in the log and readers must skip it.                        *)
(*                                                                         *)
(* `ScanDown` models the shared newest-first checkpoint finder used by     *)
(* `foldSessionLog`, `memory().read()`, `extendLogView`, and               *)
(* `newestFirst`. When a checkpoint with `a` (or legacy with `through`)    *)
(* is confirmed (every slot in `(a, slot)` has been scanned with no rival  *)
(* continuing `a`), any newer unconfirmed checkpoint whose `a` is strictly *)
(* smaller than its bound is marked dead, avoiding a full-log scan past a  *)
(* confirmed checkpoint. `LatestMatchesExact` verifies that this agrees    *)
(* with the exact full-chain oracle `ChainHead(log, i - 1) = a`.           *)
(*                                                                         *)
(* Planted defects (each in its own .cfg, expected to fail its invariant): *)
(* - UnfencedCheckpoint: writes `a = "none"` -> StaleCheckpointIgnored     *)
(* - FoldPastThrough: folds past `through` -> OpenTurnContextPreserved     *)
(* - MutableHolder: reads mutable `runnerHolder` ->                        *)
(*     CheckpointHolderMatchesEpoch                                        *)
(* - AllowRewind: skips `through >= base.through` ->                       *)
(*     CheckpointThroughMonotonic                                          *)
(* - DropLegacyCheckpoint: ignores `a = "none"` -> LegacyAndSeedPreserved  *)
(* - SkipRecheckAfterSnapshot: saves after engine blocks during snapshot   *)
(*     -> NoCheckpointAfterHandoffOrFailure                                *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Workers,                  \* worker ids, e.g. {"w1", "w2"}
    OldWorkers,               \* subset of Workers running the older protocol (no `a`)
    MaxLog,                   \* maximum log length
    MaxCp,                    \* maximum checkpoints written (excluding initial seed)
    InBand,                   \* TRUE: store refuses fenced checkpoints at append time
    AllowSeed,                \* TRUE: allow a seed checkpoint before any record
    UnfencedCheckpoint,       \* defect: new workers omit `a`
    FoldPastThrough,          \* defect: saveCheckpoint folds the whole log, not <= through
    MutableHolder,            \* defect: saveCheckpoint reads mutable runnerHolder
    AllowRewind,              \* defect: saveCheckpoint allows through < latest valid through
    DropLegacyCheckpoint,     \* defect: reader ignores checkpoints without `a`
    SkipRecheckAfterSnapshot  \* defect: maybeCheckpoint skips re-check after snapshot

ASSUME OldWorkers \subseteq Workers
ASSUME MaxLog \in Nat \ {0} /\ MaxCp \in Nat
ASSUME /\ InBand \in BOOLEAN /\ AllowSeed \in BOOLEAN
       /\ UnfencedCheckpoint \in BOOLEAN /\ FoldPastThrough \in BOOLEAN
       /\ MutableHolder \in BOOLEAN /\ AllowRewind \in BOOLEAN
       /\ DropLegacyCheckpoint \in BOOLEAN /\ SkipRecheckAfterSnapshot \in BOOLEAN

HolderOf(e) == IF e = 1 THEN "h1" ELSE IF e = 2 THEN "h2" ELSE "none"
Holders == {"none", "h1", "h2"}
NoA == -1
NoSnap == [active |-> FALSE, w |-> "none", through |-> 0, blocked |-> FALSE]
NoCp == [active |-> FALSE]

VARIABLES
    log,              \* sequence of log entries (1-indexed slots)
    inputSent,        \* whether the single prompt input "p1" has been appended
    p1Started,        \* whether a record starting "p1" has been appended on the chain
    worker,           \* [Workers -> [state, head, epoch, holder, blocked, records]]
    nextEpoch,        \* 0..2: next epoch to allocate (nextEpoch + 1)
    runnerHolder,     \* mutable `this.holder` on the shared runner
    engineSnap,       \* [active, w, through, blocked]
    inflightCp,       \* [Workers -> NoCp or prepared checkpoint awaiting append]
    prevValidThrough, \* maximum valid checkpoint `through` observed so far
    wroteAfterBlock,  \* TRUE if a checkpoint was saved after engine/worker blocked
    cpCount,          \* number of checkpoints appended by workers
    act               \* last action taken, for debugging and drivers

vars == <<log, inputSent, p1Started, worker, nextEpoch, runnerHolder,
          engineSnap, inflightCp, prevValidThrough, wroteAfterBlock, cpCount, act>>

Max2(x, y) == IF x >= y THEN x ELSE y
IsChained(e) == e.k \in {"lease", "record"}

\* ---- Exact full-chain oracle ----

RECURSIVE ChainHead(_, _)
ChainHead(lg, n) ==
    IF n = 0 THEN 0
    ELSE LET h == ChainHead(lg, n - 1)
             e == lg[n]
         IN IF IsChained(e) /\ e.a = h THEN n ELSE h

ExactValidCp(lg, i) ==
    /\ lg[i].k = "checkpoint"
    /\ IF lg[i].a = NoA THEN ~DropLegacyCheckpoint
       ELSE lg[i].a = ChainHead(lg, i - 1)

ExactLatestCp(lg) ==
    LET valid == {i \in 1..Len(lg) : ExactValidCp(lg, i)}
    IN IF valid = {} THEN 0 ELSE CHOOSE i \in valid : \A j \in valid : i >= j

\* ---- Shared newest-first checkpoint finder ----

TopCand(cands) ==
    LET alive == {j \in 1..Len(cands) : ~cands[j].dead}
    IN IF alive = {} THEN 0 ELSE CHOOSE j \in alive : \A k \in alive : j <= k

\* Advance the finder by one slot `idx` with entry `e`.
StepFinder(idx, e, cands) ==
    LET afterRefute ==
            IF IsChained(e) THEN
                [j \in 1..Len(cands) |->
                    LET c == cands[j] IN
                    IF ~c.dead /\ ~c.ok /\ e.a = c.a /\ idx > c.a
                    THEN [c EXCEPT !.dead = TRUE]
                    ELSE c]
            ELSE cands
        afterAdd ==
            IF e.k = "checkpoint" THEN
                IF e.a = NoA THEN
                    IF DropLegacyCheckpoint THEN afterRefute
                    ELSE
                        LET marked == [j \in 1..Len(afterRefute) |->
                                LET c == afterRefute[j] IN
                                IF ~c.ok /\ c.a # NoA /\ c.a < e.through
                                THEN [c EXCEPT !.dead = TRUE]
                                ELSE c]
                        IN Append(marked, [slot |-> idx, a |-> NoA, through |-> e.through,
                                           bound |-> e.through, ok |-> TRUE, dead |-> FALSE])
                ELSE
                    Append(afterRefute, [slot |-> idx, a |-> e.a, through |-> e.through,
                                         bound |-> e.a, ok |-> FALSE, dead |-> FALSE])
            ELSE afterRefute
        newlyOk == {j \in 1..Len(afterAdd) : ~afterAdd[j].dead /\ ~afterAdd[j].ok /\ idx <= afterAdd[j].a + 1}
        afterConfirm ==
            [j \in 1..Len(afterAdd) |->
                LET c == afterAdd[j] IN
                IF j \in newlyOk THEN [c EXCEPT !.ok = TRUE]
                ELSE IF ~c.ok /\ ~c.dead /\ c.a # NoA /\ \E k \in newlyOk : k > j /\ c.a < afterAdd[k].bound
                THEN [c EXCEPT !.dead = TRUE]
                ELSE c]
    IN afterConfirm

\* Scan `lg` from `idx` down to `lo` inclusive.
RECURSIVE ScanDown(_, _, _, _)
ScanDown(lg, idx, lo, cands) ==
    IF idx < lo THEN cands
    ELSE ScanDown(lg, idx - 1, lo, StepFinder(idx, lg[idx], cands))

LatestCp(lg, lo) ==
    LET cands == ScanDown(lg, Len(lg), lo, <<>>)
        top == TopCand(cands)
    IN IF top > 0 /\ cands[top].ok THEN cands[top].slot ELSE 0

\* `newestFirst(stopBelow, stopAtCheckpoint = TRUE)` on `lg`.
RECURSIVE NewestFirstRec(_, _, _, _)
NewestFirstRec(lg, idx, stopBelow, cands) ==
    LET top == TopCand(cands)
        haveOk == top > 0 /\ cands[top].ok
    IN IF idx <= stopBelow THEN
           [through |-> IF haveOk THEN cands[top].through ELSE NoA,
            lowest |-> IF idx = Len(lg) THEN Len(lg) + 1 ELSE idx + 1,
            listed |-> Len(lg) - idx]
       ELSE IF haveOk /\ idx <= cands[top].through THEN
           [through |-> cands[top].through,
            lowest |-> idx,
            listed |-> Len(lg) - idx + 1]
       ELSE NewestFirstRec(lg, idx - 1, stopBelow, StepFinder(idx, lg[idx], cands))

NewestFirst(lg, stopBelow) == NewestFirstRec(lg, Len(lg), stopBelow, <<>>)

\* Old reader (ignores `a`, takes the newest checkpoint in `lo..Len(lg)`).
OldLatestCp(lg, lo) ==
    LET cps == {i \in lo..Len(lg) : lg[i].k = "checkpoint"}
    IN IF cps = {} THEN 0 ELSE CHOOSE i \in cps : \A j \in cps : i >= j

\* ---- Fold ----

EmptyFold ==
    [head |-> 0, hasPending |-> FALSE, pendingFrom |-> 0, pendingCtx |-> "none",
     openTurn |-> "none", openFrom |-> 0, openCtx |-> "none"]

RECURSIVE FoldStep(_, _, _, _)
FoldStep(lg, idx, upTo, st) ==
    IF idx > upTo THEN st
    ELSE LET e == lg[idx]
             next ==
                IF e.k = "input" THEN
                    [st EXCEPT !.hasPending = TRUE, !.pendingFrom = idx, !.pendingCtx = e.ctx]
                ELSE IF IsChained(e) /\ e.a = st.head THEN
                    IF e.k = "record" /\ e.start = "p1" THEN
                        IF st.hasPending THEN
                            [st EXCEPT !.head = idx, !.hasPending = FALSE,
                                       !.openTurn = "p1", !.openFrom = st.pendingFrom, !.openCtx = st.pendingCtx]
                        ELSE
                            [st EXCEPT !.head = idx,
                                       !.openTurn = "p1", !.openFrom = idx, !.openCtx = "none"]
                    ELSE [st EXCEPT !.head = idx]
                ELSE st
         IN FoldStep(lg, idx + 1, upTo, next)

\* Fold `lg` from base checkpoint `cpIdx` (0 for none), applying entries with
\* cursor > base.through and cursor <= upTo.
FoldFrom(lg, cpIdx, upTo) ==
    IF cpIdx = 0 THEN FoldStep(lg, 1, upTo, EmptyFold)
    ELSE LET cp == lg[cpIdx]
             base == [head |-> cp.through,
                      hasPending |-> cp.hasPending,
                      pendingFrom |-> cp.pendingFrom,
                      pendingCtx |-> cp.pendingCtx,
                      openTurn |-> cp.openTurn,
                      openFrom |-> cp.openFrom,
                      openCtx |-> cp.openCtx]
         IN FoldStep(lg, cp.through + 1, upTo, base)

FullFold(lg) == FoldFrom(lg, LatestCp(lg, 1), Len(lg))

CurrentValidThrough(lg) ==
    LET cp == LatestCp(lg, 1)
    IN IF cp = 0 THEN 0 ELSE lg[cp].through

\* ---- Helpers for actions ----

SeedEntry ==
    [k |-> "checkpoint", through |-> 0, a |-> NoA, writtenA |-> NoA,
     origin |-> "seed", holder |-> "none", epoch |-> 0, stale |-> FALSE,
     hasPending |-> FALSE, pendingFrom |-> 0, pendingCtx |-> "none",
     openTurn |-> "none", openFrom |-> 0, openCtx |-> "none"]

BuildCp(w, through) ==
    LET baseCp == LatestCp(log, 1)
        limit == IF FoldPastThrough THEN Len(log) ELSE through
        folded == FoldFrom(log, baseCp, limit)
        isOld == w \in OldWorkers
        aVal == IF isOld \/ UnfencedCheckpoint THEN NoA ELSE worker[w].head
    IN [active |-> TRUE,
        through |-> through,
        a |-> aVal,
        writtenA |-> worker[w].head,
        origin |-> IF isOld THEN "legacy" ELSE "new",
        holder |-> worker[w].holder,
        epoch |-> worker[w].epoch,
        hasPending |-> folded.hasPending,
        pendingFrom |-> folded.pendingFrom,
        pendingCtx |-> folded.pendingCtx,
        openTurn |-> folded.openTurn,
        openFrom |-> folded.openFrom,
        openCtx |-> folded.openCtx]

\* Record cursors written by worker `w` that are candidates for `through`.
ThroughChoices(w) ==
    LET h == worker[w].head
        recs == {i \in 1..h : i \in worker[w].records}
    IN IF h = 0 THEN {} ELSE recs \cup {h}

\* Order claims when all workers are homogeneous to halve the state space.
CanClaimOrder(w) ==
    IF OldWorkers = {} \/ OldWorkers = Workers THEN
        (w = "w1" /\ nextEpoch = 0) \/ (w = "w2" /\ nextEpoch = 1)
    ELSE nextEpoch < 2

\* ---- Init ----

Init ==
    /\ log \in IF AllowSeed THEN {<<>>, <<SeedEntry>>} ELSE {<<>>}
    /\ inputSent = FALSE
    /\ p1Started = FALSE
    /\ worker = [w \in Workers |->
                    [state |-> "idle", head |-> 0, epoch |-> 0,
                     holder |-> "none", blocked |-> FALSE, records |-> {}]]
    /\ nextEpoch = 0
    /\ runnerHolder = "none"
    /\ engineSnap = NoSnap
    /\ inflightCp = [w \in Workers |-> NoCp]
    /\ prevValidThrough = 0
    /\ wroteAfterBlock = FALSE
    /\ cpCount = 0
    /\ act = <<"Init", Len(log)>>

\* ---- Actions ----

SendInput ==
    /\ ~inputSent
    /\ Len(log) < MaxLog
    /\ log' = Append(log, [k |-> "input", ctx |-> "c1"])
    /\ inputSent' = TRUE
    /\ act' = <<"SendInput">>
    /\ UNCHANGED <<p1Started, worker, nextEpoch, runnerHolder, engineSnap,
                   inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>

Claim(w) ==
    /\ worker[w].state = "idle"
    /\ CanClaimOrder(w)
    /\ Len(log) < MaxLog
    /\ LET ep == nextEpoch + 1
           hld == HolderOf(ep)
           cp == IF w \in OldWorkers THEN OldLatestCp(log, 1) ELSE LatestCp(log, 1)
           h == FoldFrom(log, cp, Len(log)).head
           entry == [k |-> "lease", a |-> h, epoch |-> ep, holder |-> hld]
           slot == Len(log) + 1
       IN /\ log' = Append(log, entry)
          /\ worker' = [worker EXCEPT ![w] =
                [state |-> "active", head |-> slot, epoch |-> ep,
                 holder |-> hld, blocked |-> FALSE, records |-> {}]]
          /\ nextEpoch' = ep
          /\ runnerHolder' = hld
          /\ act' = <<"Claim", w, ep>>
          /\ UNCHANGED <<inputSent, p1Started, engineSnap, inflightCp,
                         prevValidThrough, wroteAfterBlock, cpCount>>

\* Active worker appends a chained record (optionally starting "p1").
\* If another worker already continued `head`, the worker is fenced and blocks
\* without advancing `head`.
WriteRecord(w, startP1) ==
    /\ worker[w].state = "active"
    /\ ~worker[w].blocked
    /\ Len(log) < MaxLog
    /\ startP1 \in IF inputSent /\ ~p1Started THEN {"none", "p1"} ELSE {"none"}
    /\ LET h == worker[w].head
       IN IF h = ChainHead(log, Len(log)) THEN
              LET slot == Len(log) + 1
              IN /\ log' = Append(log, [k |-> "record", a |-> h, start |-> startP1])
                 /\ worker' = [worker EXCEPT ![w].head = slot,
                                             ![w].records = @ \cup {slot}]
                 /\ p1Started' = (p1Started \/ startP1 = "p1")
                 /\ act' = <<"WriteRecord", w, startP1>>
                 /\ UNCHANGED <<inputSent, nextEpoch, runnerHolder, engineSnap,
                                inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>
          ELSE
              /\ worker' = [worker EXCEPT ![w].blocked = TRUE]
              /\ act' = <<"FencedRecord", w>>
              /\ UNCHANGED <<log, inputSent, p1Started, nextEpoch, runnerHolder,
                             engineSnap, inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>

\* Engine begins `maybeCheckpoint` (issues `libfx/snapshot`).
StartSnapshot(w, through) ==
    /\ worker[w].state = "active"
    /\ ~worker[w].blocked
    /\ ~engineSnap.active
    /\ ~inflightCp[w].active
    /\ cpCount < MaxCp
    /\ through \in ThroughChoices(w)
    /\ engineSnap' = [active |-> TRUE, w |-> w, through |-> through, blocked |-> FALSE]
    /\ act' = <<"StartSnapshot", w, through>>
    /\ UNCHANGED <<log, inputSent, p1Started, worker, nextEpoch, runnerHolder,
                   inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>

\* While `libfx/snapshot` is in flight, closing / handoff / journalFailure /
\* activeTurn becomes true.
BlockEngine ==
    /\ engineSnap.active
    /\ ~engineSnap.blocked
    /\ engineSnap' = [engineSnap EXCEPT !.blocked = TRUE]
    /\ act' = <<"BlockEngine">>
    /\ UNCHANGED <<log, inputSent, p1Started, worker, nextEpoch, runnerHolder,
                   inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>

\* `libfx/snapshot` resolves. With SkipRecheckAfterSnapshot = FALSE, a blocked
\* engine aborts without calling `saveCheckpoint`.
FinishSnapshot ==
    /\ engineSnap.active
    /\ LET w == engineSnap.w
           through == engineSnap.through
           baseCp == LatestCp(log, 1)
           baseThrough == IF baseCp = 0 THEN 0 ELSE log[baseCp].through
           isRewind == ~(w \in OldWorkers) /\ through < baseThrough
           shouldAbort ==
                \/ (engineSnap.blocked /\ ~SkipRecheckAfterSnapshot)
                \/ worker[w].blocked
                \/ (isRewind /\ ~AllowRewind)
                \* An old worker cannot save a fenced legacy checkpoint past a
                \* successor in the mixed-version check; its own `a` is absent.
                \/ (w \in OldWorkers /\ worker[w].head # ChainHead(log, Len(log)))
                \/ (w \in OldWorkers /\ through < baseThrough)
       IN /\ engineSnap' = NoSnap
          /\ IF shouldAbort THEN
                 /\ act' = <<"AbortSnapshot", w>>
                 /\ UNCHANGED <<log, inputSent, p1Started, worker, nextEpoch, runnerHolder,
                                inflightCp, prevValidThrough, wroteAfterBlock, cpCount>>
             ELSE
                 /\ wroteAfterBlock' = (wroteAfterBlock \/ engineSnap.blocked)
                 /\ inflightCp' = [inflightCp EXCEPT ![w] = BuildCp(w, through)]
                 /\ cpCount' = cpCount + 1
                 /\ act' = <<"FinishSnapshot", w, through>>
                 /\ UNCHANGED <<log, inputSent, p1Started, worker, nextEpoch, runnerHolder,
                                prevValidThrough>>

\* A prepared checkpoint reaches the store.
LandCp(w) ==
    /\ inflightCp[w].active
    /\ Len(log) < MaxLog
    /\ LET cp == inflightCp[w]
           curHead == ChainHead(log, Len(log))
           isStale == cp.writtenA # curHead
           fenced == cp.a # NoA
           \* Older workers omit `a` so they cannot be fenced on checkpoint
           \* append; exclude stale legacy landings in mixed-version checks.
           legacyRaced == cp.origin = "legacy" /\ isStale
           hld == IF MutableHolder THEN runnerHolder ELSE cp.holder
           entry == [k |-> "checkpoint",
                     through |-> cp.through,
                     a |-> cp.a,
                     writtenA |-> cp.writtenA,
                     origin |-> cp.origin,
                     holder |-> hld,
                     epoch |-> cp.epoch,
                     stale |-> isStale,
                     hasPending |-> cp.hasPending,
                     pendingFrom |-> cp.pendingFrom,
                     pendingCtx |-> cp.pendingCtx,
                     openTurn |-> cp.openTurn,
                     openFrom |-> cp.openFrom,
                     openCtx |-> cp.openCtx]
           oldThrough == CurrentValidThrough(log)
       IN /\ ~legacyRaced
          /\ inflightCp' = [inflightCp EXCEPT ![w] = NoCp]
          /\ prevValidThrough' = Max2(prevValidThrough, oldThrough)
          /\ IF InBand /\ fenced /\ isStale THEN
                 /\ act' = <<"RejectCp", w>>
                 /\ UNCHANGED <<log, inputSent, p1Started, worker, nextEpoch,
                                runnerHolder, engineSnap, wroteAfterBlock, cpCount>>
             ELSE
                 /\ log' = Append(log, entry)
                 /\ act' = <<"LandCp", w, cp.through>>
                 /\ UNCHANGED <<inputSent, p1Started, worker, nextEpoch,
                                runnerHolder, engineSnap, wroteAfterBlock, cpCount>>

Next ==
    \/ SendInput
    \/ \E w \in Workers : Claim(w)
    \/ \E w \in Workers : \E s \in {"none", "p1"} : WriteRecord(w, s)
    \/ \E w \in Workers : \E t \in ThroughChoices(w) : StartSnapshot(w, t)
    \/ BlockEngine
    \/ FinishSnapshot
    \/ \E w \in Workers : LandCp(w)

Spec == Init /\ [][Next]_vars

\* ---- Invariants ----

TypeOK ==
    /\ Len(log) <= MaxLog
    /\ inputSent \in BOOLEAN /\ p1Started \in BOOLEAN
    /\ nextEpoch \in 0..2
    /\ runnerHolder \in Holders
    /\ prevValidThrough \in 0..MaxLog
    /\ wroteAfterBlock \in BOOLEAN
    /\ cpCount \in 0..MaxCp

\* The newest-first finder agrees with the exact full-chain oracle on every log.
LatestMatchesExact ==
    LatestCp(log, 1) = ExactLatestCp(log)

\* A fenced checkpoint from a new worker is never chosen as the latest checkpoint.
StaleCheckpointIgnored ==
    LET cp == LatestCp(log, 1)
    IN cp > 0 => ~log[cp].stale

\* On an in-band store, no stale fenced checkpoint even lands in the log.
InBandNoStaleLanded ==
    InBand => \A i \in 1..Len(log) :
        (log[i].k = "checkpoint" /\ log[i].a # NoA) => ~log[i].stale

\* Folding from the latest checkpoint preserves the opener's `from` and `context`.
OpenTurnContextPreserved ==
    LET f == FullFold(log)
        inSlots == {i \in 1..Len(log) : log[i].k = "input"}
    IN (f.openTurn = "p1" /\ inSlots # {}) =>
        LET s == CHOOSE i \in inSlots : TRUE
        IN f.openFrom = s /\ f.openCtx = "c1"

\* Every checkpoint carrying a lease records the holder that matches its epoch.
CheckpointHolderMatchesEpoch ==
    \A i \in 1..Len(log) :
        (log[i].k = "checkpoint" /\ log[i].epoch > 0) =>
            log[i].holder = HolderOf(log[i].epoch)

\* The valid checkpoint's `through` never moves backward.
CheckpointThroughMonotonic ==
    CurrentValidThrough(log) >= prevValidThrough

\* When a seed or legacy checkpoint is the newest valid checkpoint (not
\* superseded by a newer unfenced checkpoint), LatestCp preserves it.
LegacyAndSeedPreserved ==
    \A i \in 1..Len(log) :
        (log[i].k = "checkpoint" /\ log[i].a = NoA /\
         \A j \in (i + 1)..Len(log) : ~(log[j].k = "checkpoint" /\ ~log[j].stale)) =>
            LatestCp(log, 1) = i

\* No checkpoint is saved after the engine became blocked during snapshot.
NoCheckpointAfterHandoffOrFailure ==
    ~wroteAfterBlock

\* Reading the suffix returned by `newestFirst(0, TRUE)` yields the exact same
\* latest checkpoint and folded state as reading from slot 1.
SuffixReadMatchesFull ==
    LET nf == NewestFirst(log, 0)
        from == IF nf.through = NoA THEN 0 ELSE nf.through
        lo == from + 1
    IN /\ LatestCp(log, lo) = LatestCp(log, 1)
       /\ FoldFrom(log, LatestCp(log, lo), Len(log)) = FullFold(log)

\* Extending any valid cached view of prefix `1..k` with `newestFirst(k, TRUE)`
\* agrees with a full read (or falls back to fullRead when `through` shrinks
\* or an unconfirmed candidate remains).
ExtendViewMatchesFull ==
    \A k \in 0..Len(log) :
        LET prefix == SubSeq(log, 1, k)
            vNf == NewestFirst(prefix, 0)
            vThrough == IF vNf.through = NoA THEN 0 ELSE vNf.through
            since == NewestFirst(log, k)
            stoppedEarly == since.through # NoA /\ since.lowest <= since.through /\ since.lowest > k + 1
            reaches == since.listed = 0 \/ since.lowest = k + 1 \/
                       (since.through # NoA /\ since.lowest <= since.through)
            combCands ==
                IF stoppedEarly THEN
                    ScanDown(log, Len(log), since.through + 1, <<>>)
                ELSE ScanDown(log, Len(log), vThrough + 1, <<>>)
            top == TopCand(combCands)
            combUnconf == top > 0 /\ ~combCands[top].ok
            combCp == IF top > 0 /\ combCands[top].ok THEN combCands[top].slot ELSE 0
            combThrough == IF combCp = 0 THEN 0 ELSE log[combCp].through
        IN (reaches /\ ~combUnconf /\ combThrough >= vThrough) =>
            /\ combThrough = CurrentValidThrough(log)
            /\ combCp = LatestCp(log, 1)

\* Rolling upgrade: when the newest checkpoint in the suffix is a valid new
\* checkpoint (no stale new checkpoint sits after it), an old reader ignoring
\* `a` gets the exact same folded state as a new reader.
MixedVersionReadableByOld ==
    LET cp == LatestCp(log, 1)
        noStaleAfter == \A j \in (cp + 1)..Len(log) : ~(log[j].k = "checkpoint" /\ log[j].stale)
    IN (cp > 0 /\ log[cp].origin = "new" /\ noStaleAfter) =>
        LET from == log[cp].through
            oldCp == OldLatestCp(log, from + 1)
        IN oldCp = cp /\ FoldFrom(log, oldCp, Len(log)) = FullFold(log)

================================================================================
