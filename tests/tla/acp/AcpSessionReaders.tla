------------------------ MODULE AcpSessionReaders -----------------------------
(***************************************************************************)
(* Two readers of one session in fx acp: its owner's connection and a      *)
(* follower's connection. Each reader can begin a request: a prompt (a     *)
(* turn, or a delivery into the running one), a withdrawal, a cancel, or a *)
(* reap of a finished turn. The owner can also close the session. A turn's *)
(* worker thread runs, then ends. The model counts the threads that are    *)
(* spawned and joined, the turns that are freed, and the uses that readers *)
(* hold of the session.                                                    *)
(*                                                                         *)
(* Rules = TRUE is what fx acp does now. Each step is in                   *)
(* src/acp/server.zig, in the function named.                              *)
(* - decideSessionPrompt takes the line lock and decides each prompt under *)
(*   it. A finished turn in the slot is reaped first, and the decision is  *)
(*   made again. decideLocked refuses a closing session, waits while a     *)
(*   taken turn is being joined, and claims an empty slot with             *)
(*   claimTurnLocked, which puts the turn in the slot and sets             *)
(*   worker_running in the same hold.                                      *)
(* - A prompt that finds a running turn is decided in the same hold:       *)
(*   deliverSteerLocked and deliverQueueLocked take the input.             *)
(* - startClaimedTurn starts the worker thread outside the lock. A failed  *)
(*   spawn clears the slot and worker_running under the lock again.        *)
(* - promptWorkerMain clears worker_running and sets reapable under the    *)
(*   line lock. Its last answers follow outside it.                        *)
(* - reapSessionPrompt takes a finished turn out of the slot and marks it  *)
(*   joining under the lock. It joins and frees the turn outside the lock, *)
(*   then clears joining and wakes the waiters. A reap that waits (a       *)
(*   close, or the last holder's wait for a kept turn in                   *)
(*   ServerState.deinit) leaves a turn that still runs in the slot, and    *)
(*   takes it only once it is done, so a cancel or a close of another      *)
(*   client still finds it. This model has no input end, so it shows that  *)
(*   order through the close.                                              *)
(* - promptFromFollower keeps a follower's session in use while its        *)
(*   request runs (SharedSessions.retain, released after it), then runs    *)
(*   handleSessionPrompt with the follower as the sender.                  *)
(*   cancelFollowedSession runs handleCancel in the owner's state.         *)
(* - withdrawSessionRequest reads the slot and the turn under the line     *)
(*   lock.                                                                 *)
(* - handleCancel sets the turn's cancel flag and calls cancelForUser      *)
(*   under the line lock, then nudges the worker.                          *)
(* - startClose sets closing under the line lock, unregisters the session  *)
(*   from the shared table, and waits until no connection holds a use of   *)
(*   it. closeSession then runs cancelAndReapPrompt, which answers the     *)
(*   waiting input with -32800, stops the turn, waits for it to end in its *)
(*   slot, and reaps it.                                                   *)
(*   destroySession drops the followers and frees the session.             *)
(* - dispatch and dispatchNotification call reapPrompts first. It reaps    *)
(*   the connection's own sessions only.                                   *)
(*                                                                         *)
(* The minimal kernel (state.cfg.minimal_kernel, which libfx hosts use)    *)
(* keeps the older order for a prompt that finds a turn running:           *)
(* decideLocked refuses it with -32600, and steers reach the turn only     *)
(* through _sh.fx/session/steer. The claim, wait and close steps apply to  *)
(* it too.                                                                 *)
(*                                                                         *)
(* Rules = FALSE is the order without those steps: each reader reads the   *)
(* prompt slot without the line lock and acts on that read, a reap joins   *)
(* and frees the turn before it clears the slot, a follower keeps no use   *)
(* count, and a close frees the session without waiting for other readers. *)
(* AcpSessionReadersToday.cfg checks that order. No fx path runs it now.   *)
(*                                                                         *)
(* The configured providers (src/acp/configured_providers.zig): each       *)
(* connection has its own list, from its settings at initialize            *)
(* (handleInitialize). The connection, the session and each turn hold a    *)
(* list, and the last holder frees it (List.drop). The session holds its   *)
(* opener's list from openSession, a provider change swaps it for the      *)
(* changing connection's (commitActiveSessionProvider), and destroySession *)
(* drops it. A turn holds the session's list from TurnSettings.capture to  *)
(* its deinit. A list never changes once made. FreeAtConnEnd = TRUE is the *)
(* planted bug: a connection frees its list when it ends, as fx did when   *)
(* every session read the host's copy of the last connection's providers.  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    MaxTurns,   \* the turns the model runs, one after another
    MaxReq,     \* the requests each reader begins
    Rules,      \* TRUE: the design; FALSE: fx today
    FreeAtConnEnd \* TRUE: the planted bug, a connection frees its provider list at its end

Owner == "owner"
Follower == "follower"
Readers == {Owner, Follower}
Turns == 1..MaxTurns
Requests == {"prompt", "withdraw", "cancel", "reap"}
Kinds == {"none", "prompt", "withdraw", "cancel", "reap", "close"}
TStates == {"unborn", "claimed", "unclaimed", "spawned", "done", "joined"}
PCs == {"idle", "check", "reapFirst", "retry", "joinOwn", "freeOwn", "spawn",
        "deliver", "startToday", "setSlot", "wTouch", "release",
        "cDetach", "cWait", "cCancel", "cTake", "cJoin", "cFreeT",
        "cDetachT", "cFree"}

VARIABLES
    slot,       \* the turn in session.prompt, or 0 (none)
    tcount,     \* the turns created so far
    tstate,     \* per turn: its thread's state (see TStates)
    joins,      \* per turn: how many joins it received
    tfreed,     \* per turn: its ActivePrompt has been freed
    pc,         \* per reader: the step it is at
    kind,       \* per reader: the request it runs
    ptr,        \* per reader: the turn it holds, or 0
    reqs,       \* per reader: the requests it has begun
    users,      \* the uses the followers hold of the session (design only)
    closing,    \* the session refuses new turns (design: set with the close's begin)
    registered, \* the session is in the shared table
    closeBegun, \* ghost: a close has started
    freed,      \* the session's storage has been freed
    joining,    \* design: a taken turn is being joined; claims and reaps wait
    claimAfterClose, \* ghost: a claim ran while closing was TRUE
    connHolds,  \* per connection: it holds its own provider list (until it ends)
    sessList,   \* the connection whose list the session holds, or "none"
    turnList,   \* per turn: the connection whose list it holds, or "none"
    lfreed,     \* per connection: its provider list has been freed
    changes     \* the provider changes so far

vars == <<slot, tcount, tstate, joins, tfreed, pc, kind, ptr, reqs, users,
          closing, registered, closeBegun, freed, joining, claimAfterClose>>
lvars == <<connHolds, sessList, turnList, lfreed, changes>>
allVars == <<vars, lvars>>

\* The slot's status: none, claimed (spawn pending), spawned (running), or
\* done (reapable). The design's claim, reap and deliver read it under the
\* line lock; today's read it unlocked.
SlotStatus == IF slot = 0 THEN "none" ELSE tstate[slot]

\* A follower's request retains the session (design only).
Retains(r) == Rules /\ r = Follower

Init ==
    /\ slot = 0
    /\ tcount = 0
    /\ tstate = [t \in Turns |-> "unborn"]
    /\ joins = [t \in Turns |-> 0]
    /\ tfreed = [t \in Turns |-> FALSE]
    /\ pc = [r \in Readers |-> "idle"]
    /\ kind = [r \in Readers |-> "none"]
    /\ ptr = [r \in Readers |-> 0]
    /\ reqs = [r \in Readers |-> 0]
    /\ users = 0
    /\ closing = FALSE
    /\ registered = TRUE
    /\ closeBegun = FALSE
    /\ freed = FALSE
    /\ joining = FALSE
    /\ claimAfterClose = FALSE
    /\ connHolds = [c \in Readers |-> TRUE]
    /\ sessList = Owner
    /\ turnList = [t \in Turns |-> "none"]
    /\ lfreed = [c \in Readers |-> FALSE]
    /\ changes = 0

-----------------------------------------------------------------------------
\* A reader begins a request. The owner's requests stop once its close begins,
\* because its own connection runs the close. A follower's request needs the
\* session in the shared table (followedElsewhere and followSharedSession), and
\* the design retains it there. A reap is the owner's own dispatch step
\* (reapPrompts), so only the owner begins one.
BeginRequest(r, k) ==
    /\ pc[r] = "idle"
    /\ reqs[r] < MaxReq
    /\ (k = "reap") => (r = Owner)
    /\ IF r = Owner THEN ~closeBegun ELSE registered
    /\ pc' = [pc EXCEPT ![r] = IF k = "reap" THEN "reapFirst" ELSE "check"]
    /\ kind' = [kind EXCEPT ![r] = k]
    /\ reqs' = [reqs EXCEPT ![r] = reqs[r] + 1]
    /\ users' = IF Retains(r) THEN users + 1 ELSE users
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* The owner's close begins (handleCloseSession, closeSession). The design sets
\* closing in this same step, as closeSession's first act under the line lock,
\* so no claim can run between the close's begin and the refusal of claims.
\* Today has no closing flag, so closing stays FALSE there.
BeginClose ==
    /\ pc[Owner] = "idle"
    /\ ~closeBegun
    /\ closeBegun' = TRUE
    /\ closing' = Rules
    /\ kind' = [kind EXCEPT ![Owner] = "close"]
    /\ pc' = [pc EXCEPT ![Owner] = IF Rules THEN "cDetach" ELSE "cCancel"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, reqs, users,
                   registered, freed, joining, claimAfterClose>>

-----------------------------------------------------------------------------
\* Design: a closing session refuses a start at once (startPrompt, under the
\* line lock, with the closing test).
ClaimRefuse(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] \in {"check", "retry"}
    /\ closing
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, kind, ptr, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: a start claims the slot under the line lock, and spawns the thread
\* after the lock (startPrompt). The guard ~joining is the wait: in code the
\* reader waits on the line mutex's condition until the join's free clears
\* joining, so a second turn starts only after the first is joined.
\* claimAfterClose records a claim that runs while closing is TRUE (the
\* mutant that drops the closing test sets it).
ClaimNew(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] \in {"check", "retry"}
    /\ ~closing
    /\ ~joining
    /\ slot = 0
    /\ tcount < MaxTurns
    /\ tcount' = tcount + 1
    /\ slot' = tcount + 1
    /\ tstate' = [tstate EXCEPT ![tcount + 1] = "claimed"]
    /\ ptr' = [ptr EXCEPT ![r] = tcount + 1]
    /\ pc' = [pc EXCEPT ![r] = "spawn"]
    /\ claimAfterClose' = (claimAfterClose \/ closing)
    /\ UNCHANGED <<joins, tfreed, kind, reqs, users, closing, registered,
                   closeBegun, freed, joining>>

\* Design: the model's turn bound refuses a start beyond MaxTurns. It waits
\* while a taken turn is joining, as ClaimNew does.
ClaimFull(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] \in {"check", "retry"}
    /\ ~closing
    /\ ~joining
    /\ slot = 0
    /\ tcount = MaxTurns
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: a finished turn in the slot is reaped first (the .start arm of
\* handleDeliveryPrompt). It waits while another turn is joining.
ClaimReap(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] \in {"check", "retry"}
    /\ ~closing
    /\ ~joining
    /\ SlotStatus = "done"
    /\ pc' = [pc EXCEPT ![r] = "reapFirst"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: a running or claimed turn takes the delivery path (handleDeliveryPrompt).
\* It waits while a taken turn is joining.
ClaimDeliver(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] \in {"check", "retry"}
    /\ ~closing
    /\ ~joining
    /\ SlotStatus \in {"claimed", "spawned"}
    /\ pc' = [pc EXCEPT ![r] = "deliver"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: the reap takes the finished turn out of the slot under the line lock,
\* and marks it joining until its free. The join and the free happen outside the
\* lock. A reap waits while another turn is joining (the guard ~joining).
ReapTake(r) ==
    /\ pc[r] = "reapFirst"
    /\ ~joining
    /\ SlotStatus = "done"
    /\ ptr' = [ptr EXCEPT ![r] = slot]
    /\ slot' = 0
    /\ pc' = [pc EXCEPT ![r] = "joinOwn"]
    /\ joining' = TRUE
    /\ UNCHANGED <<tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, claimAfterClose>>

\* Design: nothing to reap now. A prompt tries its claim again, and a reap ends.
ReapRetry(r) ==
    /\ pc[r] = "reapFirst"
    /\ SlotStatus # "done"
    /\ pc' = [pc EXCEPT ![r] = IF kind[r] = "reap" THEN "release" ELSE "retry"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* The join of the taken turn (reapSessionPrompt). The turn's thread must have
\* ended: a join of a thread still running is not enabled here. A second join
\* of a turn is recorded, because the join is undefined behavior there.
JoinOwn(r) ==
    /\ pc[r] = "joinOwn"
    /\ tstate[ptr[r]] \in {"done", "joined"}
    /\ joins' = [joins EXCEPT ![ptr[r]] = joins[ptr[r]] + 1]
    /\ tstate' = [tstate EXCEPT ![ptr[r]] = "joined"]
    /\ pc' = [pc EXCEPT ![r] = "freeOwn"]
    /\ UNCHANGED <<slot, tcount, tfreed, kind, ptr, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: the free (freeActivePrompt). The slot was already taken, so it is
\* cleared only if it still names this turn. The free ends the joining mark.
FreeOwn(r) ==
    /\ pc[r] = "freeOwn"
    /\ tfreed' = [tfreed EXCEPT ![ptr[r]] = TRUE]
    /\ slot' = IF slot = ptr[r] THEN 0 ELSE slot
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = IF kind[r] = "reap" THEN "release" ELSE "retry"]
    /\ joining' = FALSE
    /\ UNCHANGED <<tcount, tstate, joins, kind, reqs, users, closing, registered,
                   closeBegun, freed, claimAfterClose>>

\* The thread is spawned (startPrompt). It ends later (WorkerEnd).
Spawn(r) ==
    /\ pc[r] = "spawn"
    /\ tstate' = [tstate EXCEPT ![ptr[r]] = "spawned"]
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* A failed spawn releases the claim under the line lock (the failed-spawn cleanup
\* in startPrompt).
SpawnFail(r) ==
    /\ pc[r] = "spawn"
    /\ tstate' = [tstate EXCEPT ![ptr[r]] = "unclaimed"]
    /\ slot' = IF slot = ptr[r] THEN 0 ELSE slot
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<tcount, joins, tfreed, kind, reqs, users, closing, registered,
                   closeBegun, freed, joining, claimAfterClose>>

\* A delivery into the running turn: a steer, or a queued prompt
\* (handleDeliveryPrompt). It touches the session, not a turn it holds.
Deliver(r) ==
    /\ pc[r] = "deliver"
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Design: a withdrawal reads the slot and the turn under the line lock
\* (withdrawSessionRequest).
WithdrawLocked(r) ==
    /\ kind[r] = "withdraw"
    /\ pc[r] = "check"
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* A cancel stops the running turn under the line lock (handleCancel's
\* cancelForUser).
CancelTouch(r) ==
    /\ kind[r] = "cancel"
    /\ pc[r] = "check"
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* A reader ends its request. A follower releases the use it retained.
Release(r) ==
    /\ pc[r] = "release"
    /\ pc' = [pc EXCEPT ![r] = "idle"]
    /\ kind' = [kind EXCEPT ![r] = "none"]
    /\ users' = IF Retains(r) THEN users - 1 ELSE users
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, reqs, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* The design's steps of one reader.
DesignStep(r) ==
    \/ ClaimRefuse(r)
    \/ ClaimNew(r)
    \/ ClaimFull(r)
    \/ ClaimReap(r)
    \/ ClaimDeliver(r)
    \/ ReapTake(r)
    \/ ReapRetry(r)
    \/ JoinOwn(r)
    \/ FreeOwn(r)
    \/ Spawn(r)
    \/ SpawnFail(r)
    \/ Deliver(r)
    \/ WithdrawLocked(r)
    \/ CancelTouch(r)
    \/ Release(r)

-----------------------------------------------------------------------------
\* Today: the start reads the slot without a lock (dispatch, session/prompt). A
\* check that finds a running turn takes the delivery path. Otherwise the start
\* spawns (startPrompt) and sets the slot after the spawn. Nothing re-checks it.
CheckToday(r) ==
    /\ kind[r] = "prompt"
    /\ pc[r] = "check"
    /\ pc' = [pc EXCEPT ![r] =
            IF SlotStatus = "none" THEN "startToday"
            ELSE IF SlotStatus = "done" THEN "reapFirst"
            ELSE "deliver"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: the spawn of the new turn (startPrompt). The debug assert that the
\* slot is empty at its start is not modeled.
StartToday(r) ==
    /\ pc[r] = "startToday"
    /\ tcount < MaxTurns
    /\ tcount' = tcount + 1
    /\ tstate' = [tstate EXCEPT ![tcount + 1] = "spawned"]
    /\ ptr' = [ptr EXCEPT ![r] = tcount + 1]
    /\ pc' = [pc EXCEPT ![r] = "setSlot"]
    /\ UNCHANGED <<slot, joins, tfreed, kind, reqs, users, closing, registered,
                   closeBegun, freed, joining, claimAfterClose>>

\* Today: the turn bound refuses a start beyond MaxTurns.
StartFull(r) ==
    /\ pc[r] = "startToday"
    /\ tcount = MaxTurns
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: session.prompt is set after the spawn (startPrompt).
SetSlotToday(r) ==
    /\ pc[r] = "setSlot"
    /\ slot' = ptr[r]
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: the reap reads the slot without a lock (reapSessionPrompt) and keeps it
\* set until after the free.
ReapTakeToday(r) ==
    /\ pc[r] = "reapFirst"
    /\ SlotStatus = "done"
    /\ ptr' = [ptr EXCEPT ![r] = slot]
    /\ pc' = [pc EXCEPT ![r] = "joinOwn"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: nothing to reap now. A start goes on to spawn, as the .start arm does.
ReapRetryToday(r) ==
    /\ pc[r] = "reapFirst"
    /\ SlotStatus # "done"
    /\ pc' = [pc EXCEPT ![r] = IF kind[r] = "reap" THEN "release" ELSE "startToday"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: the free (freeActivePrompt), then session.prompt is cleared
\* (reapSessionPrompt), with no test that the slot still names this turn.
FreeOwnToday(r) ==
    /\ pc[r] = "freeOwn"
    /\ tfreed' = [tfreed EXCEPT ![ptr[r]] = TRUE]
    /\ slot' = 0
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = IF kind[r] = "reap" THEN "release" ELSE "startToday"]
    /\ UNCHANGED <<tcount, tstate, joins, kind, reqs, users, closing, registered,
                   closeBegun, freed, joining, claimAfterClose>>

\* Today: a withdrawal finds no turn, and returns (withdrawSessionRequest).
WithdrawNoneToday(r) ==
    /\ kind[r] = "withdraw"
    /\ pc[r] = "check"
    /\ SlotStatus = "none"
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* Today: the withdrawal reads the turn before the line lock, then uses it after
\* the lock. The use happens in WithdrawTouchToday.
WithdrawReadToday(r) ==
    /\ kind[r] = "withdraw"
    /\ pc[r] = "check"
    /\ SlotStatus # "none"
    /\ ptr' = [ptr EXCEPT ![r] = slot]
    /\ pc' = [pc EXCEPT ![r] = "wTouch"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

WithdrawTouchToday(r) ==
    /\ pc[r] = "wTouch"
    /\ ptr' = [ptr EXCEPT ![r] = 0]
    /\ pc' = [pc EXCEPT ![r] = "release"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* fx today's steps of one reader.
TodayStep(r) ==
    \/ CheckToday(r)
    \/ StartToday(r)
    \/ StartFull(r)
    \/ SetSlotToday(r)
    \/ ReapTakeToday(r)
    \/ ReapRetryToday(r)
    \/ JoinOwn(r)
    \/ FreeOwnToday(r)
    \/ Spawn(r)
    \/ Deliver(r)
    \/ WithdrawNoneToday(r)
    \/ WithdrawReadToday(r)
    \/ WithdrawTouchToday(r)
    \/ CancelTouch(r)
    \/ Release(r)

ReaderStep(r) == IF Rules THEN DesignStep(r) ELSE TodayStep(r)

-----------------------------------------------------------------------------
\* The close's steps after BeginClose. Today's close cancels, reaps, unregisters,
\* and frees (closeSession, cancelAndReapPrompt, destroySession). The design
\* unregisters (1), waits for the users (2), cancels, takes and joins the turn
\* (3), and frees (4). Its closing flag was set by BeginClose.
\* Design: unregister from the shared table (shared.unregister).
CloseDetach ==
    /\ pc[Owner] = "cDetach"
    /\ registered' = FALSE
    /\ pc' = [pc EXCEPT ![Owner] = "cWait"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, closeBegun, freed, joining, claimAfterClose>>

\* Design: wait until no follower uses the session.
CloseWait ==
    /\ pc[Owner] = "cWait"
    /\ users = 0
    /\ pc' = [pc EXCEPT ![Owner] = "cCancel"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* The cancel of the running turn (cancelAndReapPrompt, handleCancel).
CloseCancel ==
    /\ pc[Owner] = "cCancel"
    /\ pc' = [pc EXCEPT ![Owner] = "cTake"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* The slot's turn is taken for the join. Design: the close waits while the turn
\* runs, and takes it only once it is done (reapSessionPrompt with wait), clearing
\* the slot under the line lock. Today: it takes the turn at once and the slot
\* stays set until the free.
CloseTakeSlot ==
    /\ pc[Owner] = "cTake"
    /\ IF Rules THEN SlotStatus = "done" ELSE SlotStatus # "none"
    /\ ptr' = [ptr EXCEPT ![Owner] = slot]
    /\ slot' = IF Rules THEN 0 ELSE slot
    /\ pc' = [pc EXCEPT ![Owner] = "cJoin"]
    /\ UNCHANGED <<tcount, tstate, joins, tfreed, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

CloseTakeNone ==
    /\ pc[Owner] = "cTake"
    /\ SlotStatus = "none"
    /\ pc' = [pc EXCEPT ![Owner] = IF Rules THEN "cFree" ELSE "cDetachT"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

\* The close's join of the turn (reapSessionPrompt, from cancelAndReapPrompt).
CloseJoin ==
    /\ pc[Owner] = "cJoin"
    /\ tstate[ptr[Owner]] \in {"done", "joined"}
    /\ joins' = [joins EXCEPT ![ptr[Owner]] = joins[ptr[Owner]] + 1]
    /\ tstate' = [tstate EXCEPT ![ptr[Owner]] = "joined"]
    /\ pc' = [pc EXCEPT ![Owner] = "cFreeT"]
    /\ UNCHANGED <<slot, tcount, tfreed, ptr, kind, reqs, users, closing,
                   registered, closeBegun, freed, joining, claimAfterClose>>

\* The turn is freed (freeActivePrompt). Design: the slot is cleared only if it
\* still names this turn. Today: cleared unconditionally.
CloseFreeT ==
    /\ pc[Owner] = "cFreeT"
    /\ tfreed' = [tfreed EXCEPT ![ptr[Owner]] = TRUE]
    /\ slot' = IF Rules THEN (IF slot = ptr[Owner] THEN 0 ELSE slot) ELSE 0
    /\ ptr' = [ptr EXCEPT ![Owner] = 0]
    /\ pc' = [pc EXCEPT ![Owner] = IF Rules THEN "cFree" ELSE "cDetachT"]
    /\ UNCHANGED <<tcount, tstate, joins, kind, reqs, users, closing, registered,
                   closeBegun, freed, joining, claimAfterClose>>

\* Today: unregister after the reap (destroySession).
CloseDetachT ==
    /\ pc[Owner] = "cDetachT"
    /\ registered' = FALSE
    /\ pc' = [pc EXCEPT ![Owner] = "cFree"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, kind, reqs, users,
                   closing, closeBegun, freed, joining, claimAfterClose>>

\* The session's storage is freed (destroySession). The owner's reader returns
\* to idle, and the close is over.
CloseFree ==
    /\ pc[Owner] = "cFree"
    /\ freed' = TRUE
    /\ pc' = [pc EXCEPT ![Owner] = "idle"]
    /\ kind' = [kind EXCEPT ![Owner] = "none"]
    /\ UNCHANGED <<slot, tcount, tstate, joins, tfreed, ptr, reqs, users, closing,
                   registered, closeBegun, joining, claimAfterClose>>

CloseSteps ==
    \/ CloseDetach
    \/ CloseWait
    \/ CloseCancel
    \/ CloseTakeSlot
    \/ CloseTakeNone
    \/ CloseJoin
    \/ CloseFreeT
    \/ CloseDetachT
    \/ CloseFree

\* A worker thread ends. The worker sets reapable under the line lock (server.zig
\* 3761) and sends its last answers after that (3765-3770). The order is
\* deliberate (3681-3682). So the thread still runs after it is reapable; the
\* second turn waits for the join (AtMostOneWorker, and the guard ~joining).
WorkerEnd(t) ==
    /\ tstate[t] = "spawned"
    /\ tstate' = [tstate EXCEPT ![t] = "done"]
    /\ UNCHANGED <<slot, tcount, joins, tfreed, pc, kind, ptr, reqs, users,
                   closing, registered, closeBegun, freed, joining, claimAfterClose>>

-----------------------------------------------------------------------------
\* The provider lists. No holder of list c is left (List.drop's last holder).
Unheld(c, holds, session, turns) ==
    /\ ~holds[c]
    /\ session # c
    /\ \A t \in Turns : turns[t] # c

\* A connection ends (ServerState.deinit) and drops its list.
ConnEnd(c) ==
    /\ connHolds[c]
    /\ connHolds' = [connHolds EXCEPT ![c] = FALSE]
    /\ lfreed' = [lfreed EXCEPT ![c] = FreeAtConnEnd \/ Unheld(c, connHolds', sessList, turnList)]
    /\ UNCHANGED <<sessList, turnList, changes>>

\* A client of the session changes its provider to one of its own
\* connection's (commitActiveSessionProvider): the session holds that list and
\* drops the one it held.
ChangeProvider(c) ==
    /\ ~freed
    /\ connHolds[c]
    /\ sessList \notin {c, "none"}
    /\ changes < 2
    /\ changes' = changes + 1
    /\ sessList' = c
    /\ lfreed' = [lfreed EXCEPT ![sessList] = @ \/ Unheld(sessList, connHolds, c, turnList)]
    /\ UNCHANGED <<connHolds, turnList>>

\* The freed session drops its list (destroySession).
SessionDrops ==
    /\ freed
    /\ sessList # "none"
    /\ sessList' = "none"
    /\ lfreed' = [lfreed EXCEPT ![sessList] = @ \/ Unheld(sessList, connHolds, "none", turnList)]
    /\ UNCHANGED <<connHolds, turnList, changes>>

\* A turn copies its session's settings under settings_mutex, and holds the
\* session's list (TurnSettings.capture).
TurnTakes(t) ==
    /\ tstate[t] \in {"claimed", "spawned"}
    /\ turnList[t] = "none"
    /\ sessList # "none"
    /\ turnList' = [turnList EXCEPT ![t] = sessList]
    /\ UNCHANGED <<connHolds, sessList, lfreed, changes>>

\* A turn that is over drops its list (TurnSettings.deinit).
TurnDrops(t) ==
    /\ turnList[t] # "none"
    /\ tstate[t] \in {"joined", "unclaimed"}
    /\ turnList' = [turnList EXCEPT ![t] = "none"]
    /\ lfreed' = [lfreed EXCEPT ![turnList[t]] = @ \/ Unheld(turnList[t], connHolds, sessList, turnList')]
    /\ UNCHANGED <<connHolds, sessList, changes>>

ListStep ==
    \/ \E c \in Readers : ConnEnd(c) \/ ChangeProvider(c)
    \/ SessionDrops
    \/ \E t \in Turns : TurnTakes(t) \/ TurnDrops(t)

-----------------------------------------------------------------------------
SessionNext ==
    \/ \E r \in Readers, k \in Requests : BeginRequest(r, k)
    \/ BeginClose
    \/ \E r \in Readers : ReaderStep(r)
    \/ CloseSteps
    \/ \E t \in Turns : WorkerEnd(t)

Next ==
    \/ SessionNext /\ UNCHANGED lvars
    \/ ListStep /\ UNCHANGED vars

\* Weak fairness: a started close moves on, every thread ends, and every step
\* of a reader that is under way is taken.
Spec ==
    /\ Init
    /\ [][Next]_allVars
    /\ WF_allVars(CloseSteps /\ UNCHANGED lvars)
    /\ \A t \in Turns : WF_allVars(WorkerEnd(t) /\ UNCHANGED lvars)
    /\ \A r \in Readers : WF_allVars(ReaderStep(r) /\ UNCHANGED lvars)

-----------------------------------------------------------------------------
\* Forbids a variable outside its type.
TypeOK ==
    /\ slot \in 0..MaxTurns
    /\ tcount \in 0..MaxTurns
    /\ tstate \in [Turns -> TStates]
    /\ joins \in [Turns -> 0..4]
    /\ tfreed \in [Turns -> BOOLEAN]
    /\ pc \in [Readers -> PCs]
    /\ kind \in [Readers -> Kinds]
    /\ ptr \in [Readers -> 0..MaxTurns]
    /\ reqs \in [Readers -> 0..MaxReq]
    /\ users \in 0..MaxReq
    /\ closing \in BOOLEAN
    /\ registered \in BOOLEAN
    /\ closeBegun \in BOOLEAN
    /\ freed \in BOOLEAN
    /\ joining \in BOOLEAN
    /\ claimAfterClose \in BOOLEAN
    /\ connHolds \in [Readers -> BOOLEAN]
    /\ sessList \in Readers \cup {"none"}
    /\ turnList \in [Turns -> Readers \cup {"none"}]
    /\ lfreed \in [Readers -> BOOLEAN]
    /\ changes \in 0..2

\* Forbids two turns alive at once. A turn is alive from its spawn until its join.
\* The worker sends its last answers after it sets reapable (server.zig 3761,
\* 3765-3770; the order is deliberate, 3681-3682), so a second turn may not start
\* until the first is joined: ClaimNew waits while joining is TRUE.
AtMostOneWorker ==
    \A t1 \in Turns : \A t2 \in Turns :
        ((tstate[t1] \in {"spawned", "done"}) /\ (tstate[t2] \in {"spawned", "done"}))
            => (t1 = t2)

\* Forbids a second join of a turn.
NoDoubleJoin == \A t \in Turns : joins[t] <= 1

\* Forbids a reader step on the session once it is freed, a thread still
\* running after it, and a reader that holds a turn freed under it.
NoUseAfterFree ==
    /\ freed => (\A r \in Readers : pc[r] = "idle")
    /\ freed => (\A t \in Turns : tstate[t] # "spawned")
    /\ \A r \in Readers : IF ptr[r] = 0 THEN TRUE ELSE ~tfreed[ptr[r]]

\* Forbids a thread that is not joined when the session is freed.
NoLeakedWorker ==
    freed => (\A t \in Turns : tstate[t] \in {"unborn", "unclaimed", "joined"})

\* Once a close has begun, a new prompt is refused, not started. A claim made
\* before the close is still reaped by the close (CloseTakeSlot).
NoClaimAfterClose == ~claimAfterClose

\* Forbids a turn that runs, or waits for its spawn, outside the slot. A turn stays
\* in the slot from its claim until it is done, so a cancel or a close of another
\* client, which reads the slot under the line lock, still finds the running turn.
\* Today sets the slot only after the spawn, so this holds for the design only.
RunningTurnStaysInSlot ==
    Rules => \A t \in Turns : (tstate[t] \in {"claimed", "spawned"}) => (slot = t)

\* A started close reaches the freed session.
CloseFinishes == closeBegun ~> freed

\* Forbids a freed provider list that a connection, the live session or a turn
\* still holds: a list is freed only when none of them holds it.
NoProviderListReadAfterFree ==
    /\ \A c \in Readers : connHolds[c] => ~lfreed[c]
    /\ (~freed /\ sessList # "none") => ~lfreed[sessList]
    /\ \A t \in Turns : (turnList[t] # "none") => ~lfreed[turnList[t]]

\* Forbids a list left unfreed once no holder is left.
NoProviderListLeak ==
    \A c \in Readers : Unheld(c, connHolds, sessList, turnList) => lfreed[c]

=============================================================================
