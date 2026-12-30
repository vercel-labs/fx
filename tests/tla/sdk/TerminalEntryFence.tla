------------------------ MODULE TerminalEntryFence ------------------------
(***************************************************************************)
(* Fencing of terminal session-log entries (`failed`, `ended`, `stopped`)  *)
(* in `sdk/durable.js` (`foldSessionLog`, `chainedKind`, `memory().append`,*)
(* `world().append`, and `DurableSession.run`).                            *)
(*                                                                         *)
(* Two workers share an append-only session log. Each worker is either     *)
(* "new" (writes `a = localHead` on terminal entries) or "legacy"          *)
(* (0.0.21: omits `a`, written here as `NoAnchor = -1`). `lease`,          *)
(* `release`, and `record` are chained entries whose `a` continues the     *)
(* chain head (`NullAnchor = 0` represents JSON `null` at the start of     *)
(* the log).                                                               *)
(*                                                                         *)
(* Appends are modeled out-of-band: a stale entry is appended to the log   *)
(* and `FoldNew` ignores it when `entry.a # head`. This subsumes in-band   *)
(* fencing, where the World refuses a stale write before append and leaves *)
(* the log unchanged.                                                      *)
(*                                                                         *)
(* `AdvanceHead` compares the two candidate designs:                       *)
(*   - TRUE  (Option A): an accepted terminal entry carrying `a` advances  *)
(*     `head` to its cursor, like `lease`, `release`, and `record`.        *)
(*   - FALSE (Option B): an accepted terminal entry carrying `a` is        *)
(*     checked against `head` without advancing `head`.                    *)
(*                                                                         *)
(* `StartWithLegacy` begins from a saved 0.0.21 log containing a legacy    *)
(* terminal entry (`a = NoAnchor`) between two chained leases.             *)
(*                                                                         *)
(* Planted defects:                                                        *)
(*   - `UnchainedWrite`: new workers omit `a` on terminal entries (as in   *)
(*     0.0.21), breaking `NoStaleNewWorkerKillsLiveTurn`.                  *)
(*   - `AcceptLegacy = FALSE`: new readers drop legacy terminal entries,   *)
(*     breaking `LegacyEntriesPreserved`.                                  *)
(*   - `LegacyAdvancesHead`: legacy terminal entries advance `head`,       *)
(*     dropping the chained lease after them and breaking                  *)
(*     `ChainedAfterLegacyPreserved`.                                      *)
(*                                                                         *)
(* The log stops growing at `initLen + MaxExtra`, so TLC runs with         *)
(* `-deadlock`.                                                            *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Workers,            \* set of worker ids (at least two)
    NewWorkers,         \* subset of Workers running the upgraded code
    Turns,              \* set of turn ids
    AdvanceHead,        \* TRUE: Option A (advance head); FALSE: Option B (fence only)
    AcceptLegacy,       \* TRUE: accept legacy terminal entries (a = NoAnchor)
    LegacyAdvancesHead, \* planted defect: legacy terminal entries move head
    UnchainedWrite,     \* planted defect: new workers omit `a` on terminal entries
    StartWithLegacy,    \* TRUE: start from a saved log with a legacy terminal entry
    MaxExtra            \* bound on entries appended after the initial log

ASSUME Cardinality(Workers) >= 2
ASSUME NewWorkers \subseteq Workers
ASSUME Turns # {}
ASSUME AdvanceHead \in BOOLEAN
ASSUME AcceptLegacy \in BOOLEAN
ASSUME LegacyAdvancesHead \in BOOLEAN
ASSUME UnchainedWrite \in BOOLEAN
ASSUME StartWithLegacy \in BOOLEAN
ASSUME MaxExtra \in Nat

NoAnchor == -1
NullAnchor == 0
None == "none"

ChainedKinds == {"lease", "release", "record"}
TerminalKinds == {"failed", "ended", "stopped"}
MaxInit == IF StartWithLegacy THEN 3 ELSE 0
MaxLen == MaxInit + MaxExtra

FirstWorker == CHOOSE w \in Workers : TRUE
SecondWorker == CHOOSE w \in Workers : w # FirstWorker
FirstTurn == CHOOSE t \in Turns : TRUE

Version(w) == IF w \in NewWorkers THEN "new" ELSE "legacy"

EmptyFold ==
    [head |-> NullAnchor, holder |-> None, epoch |-> 0, chained |-> {}, terminals |-> {}]

NewOpt ==
    [acceptLegacy |-> AcceptLegacy, legacyAdvances |-> LegacyAdvancesHead, advanceHead |-> AdvanceHead]

OldOpt ==
    [acceptLegacy |-> TRUE, legacyAdvances |-> FALSE, advanceHead |-> FALSE]

\* Mirrors `foldSessionLog` in `sdk/durable.js`.
RECURSIVE FoldFrom(_, _, _, _, _)
FoldFrom(s, i, acc, isNew, opt) ==
    IF i > Len(s) THEN acc
    ELSE
        LET e == s[i]
            nxt ==
                IF e.k \in ChainedKinds THEN
                    IF e.a = acc.head THEN
                        [head |-> i,
                         holder |-> IF e.k = "lease" THEN e.holder
                                    ELSE IF e.k = "release" /\ acc.holder = e.holder THEN None
                                    ELSE acc.holder,
                         epoch |-> IF e.k = "lease" /\ e.epoch > acc.epoch THEN e.epoch ELSE acc.epoch,
                         chained |-> acc.chained \cup {i},
                         terminals |-> acc.terminals]
                    ELSE acc
                ELSE \* e.k \in TerminalKinds
                    IF ~isNew THEN
                        \* Legacy 0.0.21 reader: always applies terminal entry, never moves head.
                        [acc EXCEPT !.terminals = @ \cup {i}]
                    ELSE IF e.a = NoAnchor THEN
                        IF opt.acceptLegacy THEN
                            [acc EXCEPT !.head = IF opt.legacyAdvances THEN i ELSE @,
                                        !.terminals = @ \cup {i}]
                        ELSE acc
                    ELSE
                        IF e.a = acc.head THEN
                            [acc EXCEPT !.head = IF opt.advanceHead THEN i ELSE @,
                                        !.terminals = @ \cup {i}]
                        ELSE acc
        IN FoldFrom(s, i + 1, nxt, isNew, opt)

FoldNew(s) == FoldFrom(s, 1, EmptyFold, TRUE, NewOpt)
FoldOld(s) == FoldFrom(s, 1, EmptyFold, FALSE, OldOpt)
FoldFor(s, w) == IF Version(w) = "new" THEN FoldNew(s) ELSE FoldOld(s)

LegacyInitLog(k) ==
    << [k |-> "lease", a |-> NullAnchor, holder |-> FirstWorker,  writer |-> FirstWorker,  turn |-> None,      epoch |-> 1],
       [k |-> k,       a |-> NoAnchor,   holder |-> None,         writer |-> FirstWorker,  turn |-> FirstTurn, epoch |-> 0],
       [k |-> "lease", a |-> 1,          holder |-> SecondWorker, writer |-> SecondWorker, turn |-> None,      epoch |-> 2] >>

VARIABLES
    log,               \* sequence of appended log entries (1-indexed cursors)
    initLen,           \* length of the initial log (0 or 3)
    mode,              \* mode[w] \in {"idle", "read", "holding"}
    localHead,         \* head observed at read or after winning a write
    readLen,           \* log length when mode[w] = "read" (0 otherwise)
    readEpoch,         \* epoch observed when mode[w] = "read" (0 otherwise)
    staleNewTerminals, \* cursors of terminal entries written by a new worker while not holder
    handoffBroken,     \* TRUE if a claim succeeded for its writer's reader but not the other's
    missedNewTerminal  \* TRUE if a new worker's accepted claim skipped an accepted new terminal
                       \* written after that worker's read (relevant to earlyStart)

vars == <<log, initLen, mode, localHead, readLen, readEpoch,
          staleNewTerminals, handoffBroken, missedNewTerminal>>

EntryOK(e) ==
    /\ e.k \in ChainedKinds \cup TerminalKinds
    /\ e.a \in {NoAnchor} \cup (0..MaxLen)
    /\ e.holder \in Workers \cup {None}
    /\ e.writer \in Workers
    /\ e.turn \in Turns \cup {None}
    /\ e.epoch \in 0..MaxLen

TypeOK ==
    /\ initLen \in {0, 3}
    /\ Len(log) \in initLen..MaxLen
    /\ \A i \in 1..Len(log) : EntryOK(log[i])
    /\ mode \in [Workers -> {"idle", "read", "holding"}]
    /\ localHead \in [Workers -> 0..MaxLen]
    /\ readLen \in [Workers -> 0..MaxLen]
    /\ readEpoch \in [Workers -> 0..MaxLen]
    /\ staleNewTerminals \subseteq (1..MaxLen)
    /\ handoffBroken \in BOOLEAN
    /\ missedNewTerminal \in BOOLEAN

Init ==
    /\ IF StartWithLegacy
         THEN \E k \in TerminalKinds : log = LegacyInitLog(k) /\ initLen = 3
         ELSE log = <<>> /\ initLen = 0
    /\ mode = [w \in Workers |-> "idle"]
    /\ localHead = [w \in Workers |-> 0]
    /\ readLen = [w \in Workers |-> 0]
    /\ readEpoch = [w \in Workers |-> 0]
    /\ staleNewTerminals = {}
    /\ handoffBroken = FALSE
    /\ missedNewTerminal = FALSE

\* An idle worker reads the log using its own version's fold.
Read(w) ==
    /\ mode[w] = "idle"
    /\ LET f == FoldFor(log, w)
       IN /\ mode' = [mode EXCEPT ![w] = "read"]
          /\ localHead' = [localHead EXCEPT ![w] = f.head]
          /\ readLen' = [readLen EXCEPT ![w] = Len(log)]
          /\ readEpoch' = [readEpoch EXCEPT ![w] = f.epoch]
    /\ UNCHANGED <<log, initLen, staleNewTerminals, handoffBroken, missedNewTerminal>>

\* A worker that read the log appends a lease continuing the head it saw
\* (either to start idle work or to take over an expired lease).
Claim(w) ==
    /\ mode[w] = "read"
    /\ Len(log) < initLen + MaxExtra
    /\ LET entry == [k |-> "lease", a |-> localHead[w], holder |-> w,
                     writer |-> w, turn |-> None, epoch |-> readEpoch[w] + 1]
           nextLog == Append(log, entry)
           cur == Len(nextLog)
           ownAfter == FoldFor(nextLog, w)
           otherAfter == IF Version(w) = "new" THEN FoldOld(nextLog) ELSE FoldNew(nextLog)
           newAfter == FoldNew(nextLog)
           won == ownAfter.head = cur
       IN /\ log' = nextLog
          /\ mode' = [mode EXCEPT ![w] = IF won THEN "holding" ELSE "idle"]
          /\ localHead' = [localHead EXCEPT ![w] = IF won THEN cur ELSE 0]
          /\ readLen' = [readLen EXCEPT ![w] = 0]
          /\ readEpoch' = [readEpoch EXCEPT ![w] = 0]
          /\ handoffBroken' = (handoffBroken \/ (won /\ otherAfter.holder # w))
          /\ missedNewTerminal' =
                (missedNewTerminal \/
                    (Version(w) = "new" /\ newAfter.head = cur /\
                     \E i \in newAfter.terminals :
                         readLen[w] < i /\ i < cur /\ log[i].a # NoAnchor))
    /\ UNCHANGED <<initLen, staleNewTerminals>>

\* A worker that believes it holds the lease appends a chained record.
WriteRecord(w) ==
    /\ mode[w] = "holding"
    /\ Len(log) < initLen + MaxExtra
    /\ LET entry == [k |-> "record", a |-> localHead[w], holder |-> None,
                     writer |-> w, turn |-> FirstTurn, epoch |-> 0]
           nextLog == Append(log, entry)
           cur == Len(nextLog)
           won == FoldFor(nextLog, w).head = cur
       IN /\ log' = nextLog
          /\ mode' = [mode EXCEPT ![w] = IF won THEN "holding" ELSE "idle"]
          /\ localHead' = [localHead EXCEPT ![w] = IF won THEN cur ELSE 0]
    /\ UNCHANGED <<initLen, readLen, readEpoch, staleNewTerminals, handoffBroken, missedNewTerminal>>

\* A worker that believes it holds the lease appends a terminal entry.
\* Note: a worker replaced while stalled still has mode[w] = "holding"
\* until a fenced write tells it otherwise.
WriteTerminal(w, k, t) ==
    /\ mode[w] = "holding"
    /\ Len(log) < initLen + MaxExtra
    /\ LET isNew == Version(w) = "new"
           fencedWrite == isNew /\ ~UnchainedWrite
           anchor == IF fencedWrite THEN localHead[w] ELSE NoAnchor
           entry == [k |-> k, a |-> anchor, holder |-> None,
                     writer |-> w, turn |-> t, epoch |-> 0]
           nextLog == Append(log, entry)
           cur == Len(nextLog)
           beforeNew == FoldNew(log)
           acceptedNew == cur \in FoldNew(nextLog).terminals
       IN /\ log' = nextLog
          /\ staleNewTerminals' =
                IF isNew /\ beforeNew.holder # w
                  THEN staleNewTerminals \cup {cur}
                  ELSE staleNewTerminals
          /\ IF fencedWrite
               THEN IF acceptedNew
                      THEN /\ mode' = mode
                           /\ localHead' = [localHead EXCEPT ![w] = IF AdvanceHead THEN cur ELSE localHead[w]]
                      ELSE /\ mode' = [mode EXCEPT ![w] = "idle"]
                           /\ localHead' = [localHead EXCEPT ![w] = 0]
               ELSE UNCHANGED <<mode, localHead>>
    /\ UNCHANGED <<initLen, readLen, readEpoch, handoffBroken, missedNewTerminal>>

\* A worker releases its lease and returns to idle.
Release(w) ==
    /\ mode[w] = "holding"
    /\ Len(log) < initLen + MaxExtra
    /\ LET entry == [k |-> "release", a |-> localHead[w], holder |-> w,
                     writer |-> w, turn |-> None, epoch |-> 0]
       IN /\ log' = Append(log, entry)
          /\ mode' = [mode EXCEPT ![w] = "idle"]
          /\ localHead' = [localHead EXCEPT ![w] = 0]
    /\ UNCHANGED <<initLen, readLen, readEpoch, staleNewTerminals, handoffBroken, missedNewTerminal>>

Next ==
    \E w \in Workers :
        \/ Read(w)
        \/ Claim(w)
        \/ WriteRecord(w)
        \/ \E k \in TerminalKinds, t \in Turns : WriteTerminal(w, k, t)
        \/ Release(w)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
\* No terminal entry written by a replaced/stale new worker takes effect
\* in the upgraded fold.
NoStaleNewWorkerKillsLiveTurn ==
    staleNewTerminals \cap FoldNew(log).terminals = {}

\* Every legacy terminal entry present in the saved initial log remains
\* applied after folding with the upgraded reader.
LegacyEntriesPreserved ==
    \A i \in 1..initLen :
        log[i].k \in TerminalKinds => i \in FoldNew(log).terminals

\* Every chained entry accepted in the saved initial log by the legacy
\* reader remains accepted by the upgraded reader (legacy terminal entries
\* must not advance `head` and fence subsequent chained entries).
ChainedAfterLegacyPreserved ==
    \A i \in 1..initLen :
        i \in FoldOld(SubSeq(log, 1, initLen)).chained => i \in FoldNew(log).chained

\* Legacy and upgraded readers agree on the chain head during a rolling upgrade.
OldAndNewAgreeOnHead ==
    FoldOld(log).head = FoldNew(log).head

\* Every lease claim accepted by its writer's own reader is also accepted
\* as the holder by the other version's reader.
OldAndNewCanHandOff ==
    ~handoffBroken /\ FoldOld(log).holder = FoldNew(log).holder

\* An accepted claim by a new worker never skips over an accepted terminal
\* entry that a new worker appended after the claiming worker's read.
\* (Matters when a claim starts speculatively via earlyStart without
\* re-reading the log after the lease lands.)
ClaimSeesPrecedingTerminal ==
    ~missedNewTerminal
=============================================================================
