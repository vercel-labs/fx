---- MODULE HostSessionRefresh ----
\* Refresh persistence against an optimistic-revision host OAuth store
\* (src/core/auth/oauth_session.zig HostMutation and src/core/auth/credentials.zig
\* saveRefreshed, refreshFxSessionSteps, settleFailedFxRefresh).
\*
\* Unlike the native store, which holds a lock across load, token refresh, and
\* save (SharedLoginRefresh.tla, LoginPerTeam.tla), a WebAssembly host store
\* checks optimistic revisions on every commit. A concurrent writer (a team
\* switch, an identical-token metadata update, a sign-out, a corrupt record, a
\* different account's sign-in, or another refresh) can advance the revision
\* while the issuer answers.
\*
\* On OAuthSessionRevisionConflict, saveRefreshed reloads the store once:
\*   - same owner and same base refresh token: merges the new token fields onto
\*     the reloaded record (preserving its team) and retries commit once;
\*   - same owner and the reloaded record already holds the rotated refresh
\*     token: adopts the reloaded record without a second commit;
\*   - absent, unreadable, different owner, or a different refresh token:
\*     stops without a second commit and reports failure;
\*   - a second conflict on the retry commit stops without retrying again.
\*
\* Planted defects (check.sh):
\*   current                 NoReload: no reload on conflict
\*   mutant-clobber-team     writes the stale team instead of the reloaded team
\*   mutant-skip-owner       omits the owner identity check on reload
\*   mutant-overwrite-rot    overwrites an already-rotated third refresh token
\*   mutant-adopt-first      checks target refresh token before base token
\*   mutant-resurrect        commits again after reload sees an absent record
\*   mutant-unbounded        retries past one conflict reload
EXTENDS Naturals

CONSTANTS
    MaxEvents,
    NoReload,
    ClobberTeam,
    SkipOwnerCheck,
    OverwriteOtherRot,
    CheckAdoptedBeforeBase,
    ResurrectLogout,
    UnboundedRetry

Owners == {"u1", "u2"}
Teams == {"t1", "t2", "t3"}
AccessTokens == {"a1", "a2", "a3"}
RefreshTokens == {"r1", "r2", "r3"}
MaxRev == MaxEvents + 4

Record(owner, team, at, rt) ==
    [kind |-> "present", owner |-> owner, team |-> team, at |-> at, rt |-> rt]
Blank(kind) ==
    [kind |-> kind, owner |-> "none", team |-> "none", at |-> "none", rt |-> "none"]

PresentRecords == [kind: {"present"}, owner: Owners, team: Teams, at: AccessTokens, rt: RefreshTokens]
Absent == Blank("absent")
Corrupt == Blank("corrupt")
NoRecord == Blank("none")
StoreValues == PresentRecords \cup {Absent, Corrupt}
OptRecords == PresentRecords \cup {NoRecord}

StartRecord == Record("u1", "t1", "a1", "r1")
IsPresent(r) == r.kind = "present"

VARIABLES
    store,              \* StoreValues
    rev,                \* 0 when absent, monotonic positive revision otherwise
    nextRev,            \* next unused positive revision allocated by the host
    pc,                 \* "refreshed", "retry", "done", "failed"
    mode,               \* "full" or "rotated_only"
    nextRt,             \* "r2" (rotated) or "r1" (non-rotating)
    seen,               \* record loaded before the issuer call
    expRev,             \* revision captured by HostMutation
    latest,             \* reloaded record during conflict recovery, or NoRecord
    merged,             \* candidate record for the retry commit, or NoRecord
    saves,              \* total commit attempts
    held,               \* caller's session record after completion
    numEvents,          \* concurrent external events performed so far
    eventsAtDone,       \* numEvents when pc became done/failed (or 0)
    onlyTeamOrBump,     \* TRUE iff every concurrent event kept owner/tokens
    latestTeam,         \* team of the most recent team-switch event
    resurrected,        \* committed onto an absent store
    overwroteCorrupt,   \* committed onto a corrupt store
    overwroteForeign,   \* committed onto a different owner's record
    overwroteOtherRot,  \* committed onto a record with rt = "r3"
    overwroteSameRot,   \* committed onto a record already holding nextRt # "r1"
    clobberedTeam,      \* retry commit dropped the store's current team
    illegalSecondSave   \* issued a second commit without a matching base reload

vars == <<store, rev, nextRev, pc, mode, nextRt, seen, expRev, latest, merged, saves,
          held, numEvents, eventsAtDone, onlyTeamOrBump, latestTeam,
          resurrected, overwroteCorrupt, overwroteForeign, overwroteOtherRot,
          overwroteSameRot, clobberedTeam, illegalSecondSave>>

TypeOK ==
    /\ store \in StoreValues
    /\ rev \in 0..MaxRev
    /\ nextRev \in 2..(MaxRev + 1)
    /\ pc \in {"refreshed", "retry", "done", "failed"}
    /\ mode \in {"full", "rotated_only"}
    /\ nextRt \in {"r1", "r2"}
    /\ seen \in PresentRecords
    /\ expRev \in 0..MaxRev
    /\ latest \in OptRecords
    /\ merged \in OptRecords
    /\ saves \in 0..(MaxEvents + 3)
    /\ held \in PresentRecords
    /\ numEvents \in 0..MaxEvents
    /\ eventsAtDone \in 0..MaxEvents
    /\ onlyTeamOrBump \in BOOLEAN
    /\ latestTeam \in Teams
    /\ resurrected \in BOOLEAN
    /\ overwroteCorrupt \in BOOLEAN
    /\ overwroteForeign \in BOOLEAN
    /\ overwroteOtherRot \in BOOLEAN
    /\ overwroteSameRot \in BOOLEAN
    /\ clobberedTeam \in BOOLEAN
    /\ illegalSecondSave \in BOOLEAN

NextAt == IF mode = "full" THEN "a2" ELSE seen.at
Candidate == Record(seen.owner, seen.team, NextAt, nextRt)
SameOwner(a, b) == a.owner = b.owner

Merge(base) ==
    LET team == IF ClobberTeam THEN seen.team ELSE base.team
        at == IF mode = "full" THEN "a2" ELSE base.at
    IN Record(base.owner, team, at, nextRt)

Init ==
    /\ store = StartRecord
    /\ rev = 1
    /\ nextRev = 2
    /\ pc = "refreshed"
    /\ mode \in {"full", "rotated_only"}
    /\ nextRt \in {"r1", "r2"}
    /\ seen = StartRecord
    /\ expRev = 1
    /\ latest = NoRecord
    /\ merged = NoRecord
    /\ saves = 0
    /\ held = StartRecord
    /\ numEvents = 0
    /\ eventsAtDone = 0
    /\ onlyTeamOrBump = TRUE
    /\ latestTeam = "t1"
    /\ resurrected = FALSE
    /\ overwroteCorrupt = FALSE
    /\ overwroteForeign = FALSE
    /\ overwroteOtherRot = FALSE
    /\ overwroteSameRot = FALSE
    /\ clobberedTeam = FALSE
    /\ illegalSecondSave = FALSE

AllocRev ==
    /\ nextRev <= MaxRev
    /\ rev' = nextRev
    /\ nextRev' = nextRev + 1

ExtTeamSwitch(t) ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ IsPresent(store)
    /\ store' = [store EXCEPT !.team = t]
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ latestTeam' = t
    /\ UNCHANGED <<pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, onlyTeamOrBump, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

ExtRevBump ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ IsPresent(store)
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ UNCHANGED <<store, pc, mode, nextRt, seen, expRev, latest, merged, saves,
                   held, eventsAtDone, onlyTeamOrBump, latestTeam, resurrected,
                   overwroteCorrupt, overwroteForeign, overwroteOtherRot,
                   overwroteSameRot, clobberedTeam, illegalSecondSave>>

ExtLogout ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ store' = Absent
    /\ rev' = 0
    /\ numEvents' = numEvents + 1
    /\ onlyTeamOrBump' = FALSE
    /\ UNCHANGED <<nextRev, pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, latestTeam, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

ExtCorrupt ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ store' = Corrupt
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ onlyTeamOrBump' = FALSE
    /\ UNCHANGED <<pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, latestTeam, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

ExtForeign(rt) ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ store' = Record("u2", "t2", "a3", rt)
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ onlyTeamOrBump' = FALSE
    /\ UNCHANGED <<pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, latestTeam, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

ExtOtherRot ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ store' = Record("u1", "t2", "a3", "r3")
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ onlyTeamOrBump' = FALSE
    /\ UNCHANGED <<pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, latestTeam, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

ExtSameRot ==
    /\ pc \in {"refreshed", "retry"}
    /\ numEvents < MaxEvents
    /\ nextRt # "r1"
    /\ store' = Record("u1", "t2", "a3", nextRt)
    /\ AllocRev
    /\ numEvents' = numEvents + 1
    /\ onlyTeamOrBump' = FALSE
    /\ UNCHANGED <<pc, mode, nextRt, seen, expRev, latest, merged, saves, held,
                   eventsAtDone, latestTeam, resurrected, overwroteCorrupt,
                   overwroteForeign, overwroteOtherRot, overwroteSameRot,
                   clobberedTeam, illegalSecondSave>>

RecordWriteFlags(rec, isRetry) ==
    /\ resurrected' = (resurrected \/ store.kind = "absent")
    /\ overwroteCorrupt' = (overwroteCorrupt \/ store.kind = "corrupt")
    /\ overwroteForeign' = (overwroteForeign \/ (IsPresent(store) /\ store.owner # seen.owner))
    /\ overwroteOtherRot' = (overwroteOtherRot \/ (IsPresent(store) /\ store.rt = "r3"))
    /\ overwroteSameRot' = (overwroteSameRot \/ (IsPresent(store) /\ nextRt # "r1" /\ store.rt = nextRt))
    /\ clobberedTeam' = (clobberedTeam \/ (isRetry /\ IsPresent(store) /\ rec.team # store.team))

NoWriteFlags ==
    UNCHANGED <<resurrected, overwroteCorrupt, overwroteForeign,
                overwroteOtherRot, overwroteSameRot, clobberedTeam>>

\* First commit attempt. On conflict, reload once and decide the retry.
FirstSave ==
    /\ pc = "refreshed"
    /\ saves' = saves + 1
    /\ IF expRev = rev
       THEN /\ RecordWriteFlags(Candidate, FALSE)
            /\ store' = Candidate
            /\ AllocRev
            /\ held' = IF mode = "full" THEN Candidate ELSE held
            /\ pc' = "done"
            /\ eventsAtDone' = numEvents
            /\ UNCHANGED <<expRev, latest, merged, illegalSecondSave>>
       ELSE IF NoReload
            THEN /\ NoWriteFlags
                 /\ store' = store
                 /\ rev' = rev
                 /\ nextRev' = nextRev
                 /\ pc' = "failed"
                 /\ eventsAtDone' = numEvents
                 /\ UNCHANGED <<expRev, latest, merged, held, illegalSecondSave>>
            ELSE /\ expRev' = rev
                 /\ store' = store
                 /\ rev' = rev
                 /\ nextRev' = nextRev
                 /\ NoWriteFlags
                 /\ IF store.kind = "absent"
                    THEN IF ResurrectLogout
                         THEN /\ pc' = "retry"
                              /\ latest' = NoRecord
                              /\ merged' = Record(seen.owner, seen.team, seen.at, nextRt)
                              /\ UNCHANGED <<held, eventsAtDone, illegalSecondSave>>
                         ELSE /\ pc' = "failed"
                              /\ eventsAtDone' = numEvents
                              /\ UNCHANGED <<latest, merged, held, illegalSecondSave>>
                    ELSE IF store.kind = "corrupt"
                         THEN /\ pc' = "failed"
                              /\ eventsAtDone' = numEvents
                              /\ UNCHANGED <<latest, merged, held, illegalSecondSave>>
                         ELSE LET ownerOk == SkipOwnerCheck \/ SameOwner(seen, store)
                                  sameBase == store.rt = seen.rt
                                  sameTarget == store.rt = nextRt
                                  adopt == IF CheckAdoptedBeforeBase THEN sameTarget ELSE ~sameBase /\ sameTarget
                                  canMerge == ~adopt /\ (sameBase \/ OverwriteOtherRot)
                              IN IF ~ownerOk
                                 THEN /\ pc' = "failed"
                                      /\ eventsAtDone' = numEvents
                                      /\ UNCHANGED <<latest, merged, held, illegalSecondSave>>
                                 ELSE IF adopt
                                      THEN /\ pc' = "done"
                                           /\ held' = store
                                           /\ eventsAtDone' = numEvents
                                           /\ UNCHANGED <<latest, merged, illegalSecondSave>>
                                      ELSE IF canMerge
                                           THEN /\ pc' = "retry"
                                                /\ latest' = store
                                                /\ merged' = Merge(store)
                                                /\ UNCHANGED <<held, eventsAtDone, illegalSecondSave>>
                                           ELSE /\ pc' = "failed"
                                                /\ eventsAtDone' = numEvents
                                                /\ UNCHANGED <<latest, merged, held, illegalSecondSave>>
    /\ UNCHANGED <<mode, nextRt, seen, numEvents, onlyTeamOrBump, latestTeam>>

\* Retry commit attempt (at most once in the design).
RetrySave ==
    /\ pc = "retry"
    /\ saves < MaxEvents + 3
    /\ saves' = saves + 1
    /\ illegalSecondSave' = (illegalSecondSave \/ ~(IsPresent(latest) /\ SameOwner(seen, latest) /\ latest.rt = seen.rt))
    /\ IF expRev = rev
       THEN /\ RecordWriteFlags(merged, TRUE)
            /\ store' = merged
            /\ AllocRev
            /\ held' = IF mode = "full" THEN merged ELSE held
            /\ pc' = "done"
            /\ eventsAtDone' = numEvents
            /\ UNCHANGED <<expRev, latest, merged>>
       ELSE /\ NoWriteFlags
            /\ store' = store
            /\ rev' = rev
            /\ nextRev' = nextRev
            /\ IF UnboundedRetry
               THEN /\ expRev' = rev
                    /\ UNCHANGED <<pc, latest, merged, held, eventsAtDone>>
               ELSE /\ pc' = "failed"
                    /\ eventsAtDone' = numEvents
                    /\ UNCHANGED <<expRev, latest, merged, held>>
    /\ UNCHANGED <<mode, nextRt, seen, numEvents, onlyTeamOrBump, latestTeam>>

Next ==
    \/ \E t \in Teams : ExtTeamSwitch(t)
    \/ ExtRevBump
    \/ ExtLogout
    \/ ExtCorrupt
    \/ \E rt \in {"r1", "r2", "r3"} : ExtForeign(rt)
    \/ ExtOtherRot
    \/ ExtSameRot
    \/ FirstSave
    \/ RetrySave

Spec == Init /\ [][Next]_vars

\* ---- Invariants ----

BoundedSaves == saves <= 2

NoLostTokenOnSingleRace ==
    (pc \in {"done", "failed"} /\ onlyTeamOrBump /\ numEvents <= 1) =>
        /\ pc = "done"
        /\ IsPresent(store)
        /\ store.rt = nextRt
        /\ (mode = "full" => store.at = "a2")

TeamPreserved ==
    /\ ~clobberedTeam
    /\ (pc \in {"done", "failed"} /\ onlyTeamOrBump /\ numEvents <= 1) =>
           (IsPresent(store) /\ store.team = latestTeam)

NoResurrection == ~resurrected
NoOverwriteCorrupt == ~overwroteCorrupt
NoOverwriteForeign == ~overwroteForeign
NoOverwriteOtherRot == ~overwroteOtherRot
NoOverwriteSameRot == ~overwroteSameRot
NoIllegalSecondSave == ~illegalSecondSave

HeldMatchesStore ==
    (pc = "done" /\ mode = "full" /\ numEvents = eventsAtDone) =>
        (IsPresent(store) /\ held = store)
====
