---- MODULE GoogleSignInCancel ----
\* How a Ctrl+C ends a Google sign-in while another fx holds google-auth.lock.
\* The sign-in worker (src/core/auth/login_flow.zig SignInRuntime.completeToken)
\* calls google_oauth.saveSignIn, which waits for the lock
\* (google_session.beginCancellableMutation), then passes the runtime's save
\* gate (SignInRuntime.enterSave, save_gate.SaveGate), which under
\* SignInRuntime.mutex refuses after a cancel or moves the state to "saving",
\* then writes. The CLI loop (google_oauth.runLoginWithOptions) sleeps, then
\* reads the sign-in through SignInRuntime.pollTransition, which takes the
\* mutex; it acts on a Ctrl+C only between reads, by calling
\* SignInRuntime.cancel, which records the request, takes the mutex, and joins
\* the worker. It exits 130 for a cancel. Another fx takes and frees the lock,
\* and fx can be killed at any step. The write replaces google-auth.json in
\* one atomic step.
\*
\* Rules:
\*   CancelStaysCancel      a cancel recorded before the save began to write
\*                          saves no login and is reported as a cancel
\*                          (RULES.md R2.4)
\*   ToldMatchesSaved       "cancelled" (exit 130) means no login was saved,
\*                          and "signed in" means it was
\*   RevokeWhatIsDropped    a cancel that drops granted tokens keeps them to revoke
\*   InputNeverWaitsOnStore the CLI's thread never waits for the runtime's mutex
\*                          while the worker waits for another fx's lock
\*                          (RULES.md R2.1)
\*   CancelStopsLockWait    once a cancel is recorded, the worker's lock wait
\*                          can end without the other fx (RULES.md R2.3, R2.4)
\*   Settles                every run that is not killed tells the person an end
\*
\* Left out: the account fields, the browser page, the TUI (whose frame reads
\* the runtime through the same mutex, as the CLI's pollTransition does), and
\* a save that fails with no cancel (it keeps no tokens to revoke).

EXTENDS Naturals

CONSTANTS
    CheckPlace,          \* where the save passes its gate: "none" (fx before the
                         \* gate), "before_lock", "under_lock"
    SaveFailMapping,     \* when completeToken ends a failed save as a cancel:
                         \* "never", "cancel_error" (only the save's own Cancelled), "after_cancel"
    CliTrustsCancel,     \* the CLI reports the sign-in's own end when its cancel came after it
    MutexHeldAcrossWait, \* completeToken holds SignInRuntime.mutex while the save waits
    CancellableLockWait, \* the save's lock wait ends once a cancel is recorded
    MaxOtherHolds        \* how many times another fx takes google-auth.lock

ASSUME CheckPlace \in {"none", "before_lock", "under_lock"}
ASSUME SaveFailMapping \in {"never", "cancel_error", "after_cancel"}
ASSUME CliTrustsCancel \in BOOLEAN
ASSUME MutexHeldAcrossWait \in BOOLEAN
ASSUME CancellableLockWait \in BOOLEAN
ASSUME MaxOtherHolds \in Nat

None == "none"
Ended == {"succeeded", "failed", "cancelled"}
BeforeWrite == {"exchanging", "completing", "waitlock", "locked"}

VARIABLES
    worker,          \* the sign-in worker's step
    granted,         \* the issuer granted tokens to this sign-in
    kept,            \* the dropped tokens are kept to revoke
    saved,           \* google-auth.json holds this sign-in's login
    state,           \* SignInRuntime.state
    cancelRequested, \* SignInRuntime.cancel_requested
    mutex,           \* holder of SignInRuntime.mutex across a wait
    lock,            \* holder of google-auth.lock
    otherHolds,      \* times another fx took the lock
    person,          \* the CLI loop's step
    signalled,       \* the person pressed Ctrl+C (the SIGINT flag)
    told,            \* what the CLI told the person
    cancelReturned,  \* what SignInRuntime.cancel returned
    recordedEarly,   \* the CLI recorded the cancel before the save began to write
    killed

vars == <<worker, granted, kept, saved, state, cancelRequested, mutex, lock, otherHolds,
          person, signalled, told, cancelReturned, recordedEarly, killed>>
workerVars == <<worker, granted, kept, saved, state, mutex, lock>>
personVars == <<person, signalled, told, cancelReturned, recordedEarly>>

TypeOK ==
    /\ worker \in BeforeWrite \cup {"writing", "done", "dead"}
    /\ granted \in BOOLEAN
    /\ kept \in BOOLEAN
    /\ saved \in BOOLEAN
    /\ state \in {"polling", "saving"} \cup Ended
    /\ cancelRequested \in BOOLEAN
    /\ mutex \in {None, "worker"}
    /\ lock \in {None, "worker", "other"}
    /\ otherHolds \in 0..MaxOtherHolds
    /\ person \in {"sleeping", "reading", "cancelling", "joining", "told", "dead"}
    /\ signalled \in BOOLEAN
    /\ told \in {None, "cancelled", "signed_in", "failed"}
    /\ cancelReturned \in BOOLEAN
    /\ recordedEarly \in BOOLEAN
    /\ killed \in BOOLEAN

Init ==
    /\ worker = "exchanging"
    /\ granted = FALSE
    /\ kept = FALSE
    /\ saved = FALSE
    /\ state = "polling"
    /\ cancelRequested = FALSE
    /\ mutex = None
    /\ lock = None
    /\ otherHolds = 0
    /\ person = "sleeping"
    /\ signalled = FALSE
    /\ told = None
    /\ cancelReturned = FALSE
    /\ recordedEarly = FALSE
    /\ killed = FALSE

Alive == ~killed

\* login_flow.zig saveMayWrite.
SaveMayWrite == state = "polling" /\ ~cancelRequested

\* ---- the sign-in worker ----

\* The browser callback comes and the issuer grants the tokens. The cancellable
\* transport can still hand back a reply that landed before the cancel.
Exchange ==
    /\ Alive /\ worker = "exchanging"
    /\ worker' = "completing"
    /\ granted' = TRUE
    /\ UNCHANGED <<kept, saved, state, mutex, lock>>

\* The cancel stops the callback wait or the token request: nothing granted.
ExchangeStopped ==
    /\ Alive /\ worker = "exchanging" /\ cancelRequested
    /\ worker' = "done"
    /\ UNCHANGED <<granted, kept, saved, state, mutex, lock>>

\* The exchange fails. publishFailure keeps quiet after a cancel.
ExchangeFails ==
    /\ Alive /\ worker = "exchanging" /\ mutex = None
    /\ worker' = "done"
    /\ state' = IF state = "polling" /\ ~cancelRequested THEN "failed" ELSE state
    /\ UNCHANGED <<granted, kept, saved, mutex, lock>>

\* completeToken: after a cancel it drops the tokens and keeps them to revoke,
\* else it calls saveSignIn. A gate passed before the lock moves to "saving" now.
BeginSave ==
    /\ Alive /\ worker = "completing" /\ mutex = None
    /\ IF ~SaveMayWrite
         THEN /\ worker' = "done"
              /\ kept' = TRUE
              /\ UNCHANGED <<mutex, state>>
         ELSE /\ worker' = "waitlock"
              /\ mutex' = IF MutexHeldAcrossWait THEN "worker" ELSE None
              /\ state' = IF CheckPlace = "before_lock" THEN "saving" ELSE state
              /\ UNCHANGED kept
    /\ UNCHANGED <<granted, saved, lock>>

TakeLock ==
    /\ Alive /\ worker = "waitlock" /\ lock = None
    /\ worker' = "locked"
    /\ lock' = "worker"
    /\ UNCHANGED <<granted, kept, saved, state, mutex>>

\* The save wrote nothing (login_flow.zig failedSaveEnd).
SaveFailed(stoppedByCancel) ==
    LET asCancel == CASE SaveFailMapping = "after_cancel" ->
                           state # "saving" /\ (cancelRequested \/ state # "polling")
                      [] SaveFailMapping = "cancel_error" -> stoppedByCancel /\ state # "saving"
                      [] OTHER -> FALSE
    IN /\ kept' = (kept \/ asCancel)
       /\ state' = IF asCancel THEN state ELSE "failed"
       /\ UNCHANGED saved
       /\ worker' = "done"
       /\ mutex' = None

\* The lock wait sees the recorded cancel and ends (tryLockUnlessCancelled).
LockWaitStops ==
    /\ Alive /\ CancellableLockWait /\ worker = "waitlock" /\ cancelRequested
    /\ SaveFailed(TRUE)
    /\ UNCHANGED <<granted, lock>>

\* The lock wait gives up on a holder that kept the lock past its bound.
LockGivesUp ==
    /\ Alive /\ worker = "waitlock" /\ lock = "other"
    /\ SaveFailed(FALSE)
    /\ UNCHANGED <<granted, lock>>

\* Without MutexHeldAcrossWait the gate takes the mutex for this one step.
CanTakeMutex == MutexHeldAcrossWait \/ mutex = None

\* Under the lock, the save passes its gate: it writes only while the sign-in
\* runs and no cancel came, and from then on a cancel is too late.
Gate ==
    /\ Alive /\ worker = "locked" /\ CanTakeMutex
    /\ CASE CheckPlace = "under_lock" ->
              IF SaveMayWrite
                THEN /\ state' = "saving"
                     /\ worker' = "writing"
                     /\ UNCHANGED <<kept, saved, lock, mutex>>
                ELSE /\ SaveFailed(TRUE)
                     /\ lock' = None
         [] OTHER ->
              /\ worker' = "writing"
              /\ UNCHANGED <<kept, saved, state, lock, mutex>>
    /\ UNCHANGED granted

\* The write lands; completeToken then publishes the login under the mutex.
Write ==
    /\ Alive /\ worker = "writing" /\ CanTakeMutex
    /\ saved' = TRUE
    /\ state' = "succeeded"
    /\ worker' = "done"
    /\ lock' = None
    /\ mutex' = None
    /\ UNCHANGED <<granted, kept>>

WorkerStep ==
    /\ (Exchange \/ ExchangeStopped \/ ExchangeFails \/ BeginSave \/ TakeLock
        \/ LockWaitStops \/ LockGivesUp \/ Gate \/ Write)
    /\ UNCHANGED <<cancelRequested, otherHolds, personVars, killed>>

\* ---- the person and the CLI loop ----

Outcome(s) == CASE s = "succeeded" -> "signed_in"
                [] s = "failed" -> "failed"
                [] OTHER -> "cancelled"

\* The person presses Ctrl+C; the handler only sets the SIGINT flag.
PressCtrlC ==
    /\ Alive /\ ~signalled /\ person \notin {"told", "dead"}
    /\ signalled' = TRUE
    /\ UNCHANGED <<person, told, cancelReturned, recordedEarly, cancelRequested>>

\* Between reads, the loop sees the flag and calls cancel, which records it.
SeeCtrlC ==
    /\ Alive /\ person = "sleeping" /\ signalled
    /\ cancelRequested' = TRUE
    /\ recordedEarly' = (worker \in BeforeWrite)
    /\ person' = "cancelling"
    /\ UNCHANGED <<signalled, told, cancelReturned>>

\* The loop wakes and calls pollTransition, which takes the mutex.
StartRead ==
    /\ Alive /\ person = "sleeping" /\ ~signalled
    /\ person' = "reading"
    /\ UNCHANGED <<signalled, told, cancelReturned, recordedEarly, cancelRequested>>

FinishRead ==
    /\ Alive /\ person = "reading" /\ mutex = None
    /\ IF state \in Ended /\ worker = "done"
         THEN /\ told' = Outcome(state)
              /\ person' = "told"
         ELSE /\ person' = "sleeping"
              /\ UNCHANGED told
    /\ UNCHANGED <<signalled, cancelReturned, recordedEarly, cancelRequested>>

CancelTakesMutex ==
    /\ Alive /\ person = "cancelling" /\ mutex = None
    /\ cancelReturned' = (state = "polling")
    /\ person' = "joining"
    /\ UNCHANGED <<signalled, told, recordedEarly, cancelRequested>>

\* cancel joins the worker; the CLI then tells the person how the sign-in ended.
Join ==
    /\ Alive /\ person = "joining" /\ worker = "done"
    /\ told' = IF CliTrustsCancel /\ ~cancelReturned THEN Outcome(state) ELSE "cancelled"
    /\ person' = "told"
    /\ UNCHANGED <<signalled, cancelReturned, recordedEarly, cancelRequested>>

\* cancel sets the state while it holds the mutex, so the gate sees it too.
PersonStep ==
    \/ /\ (PressCtrlC \/ SeeCtrlC \/ StartRead \/ FinishRead \/ Join)
       /\ UNCHANGED <<workerVars, otherHolds, killed>>
    \/ /\ CancelTakesMutex
       /\ state' = IF state = "polling" THEN "cancelled" ELSE state
       /\ UNCHANGED <<worker, granted, kept, saved, mutex, lock, otherHolds, killed>>

\* ---- the environment ----

OtherTakesLock ==
    /\ lock = None /\ otherHolds < MaxOtherHolds
    /\ lock' = "other"
    /\ otherHolds' = otherHolds + 1
    /\ UNCHANGED <<worker, granted, kept, saved, state, cancelRequested, mutex,
                   personVars, killed>>

OtherFreesLock ==
    /\ lock = "other"
    /\ lock' = None
    /\ UNCHANGED <<worker, granted, kept, saved, state, cancelRequested, mutex, otherHolds,
                   personVars, killed>>

\* kill -9: the kernel frees the lock; a write that had not landed is lost.
Kill ==
    /\ Alive /\ person # "told"
    /\ killed' = TRUE
    /\ worker' = IF worker = "done" THEN "done" ELSE "dead"
    /\ person' = "dead"
    /\ lock' = IF lock = "worker" THEN None ELSE lock
    /\ mutex' = None
    /\ UNCHANGED <<granted, kept, saved, state, cancelRequested, otherHolds,
                   signalled, told, cancelReturned, recordedEarly>>

Finished == person \in {"told", "dead"}

Next ==
    \/ WorkerStep \/ PersonStep
    \/ OtherTakesLock \/ OtherFreesLock \/ Kill
    \/ (Finished /\ UNCHANGED vars)

Spec == Init /\ [][Next]_vars
        /\ WF_vars(WorkerStep) /\ WF_vars(PersonStep) /\ WF_vars(OtherFreesLock)

\* ---- rules ----

CancelStaysCancel == recordedEarly => (~saved /\ told \in {None, "cancelled"})

ToldMatchesSaved ==
    /\ (told = "cancelled" => ~saved)
    /\ (told = "signed_in" => saved)

RevokeWhatIsDropped ==
    (~killed /\ worker = "done" /\ granted /\ ~saved /\ recordedEarly) => kept

InputNeverWaitsOnStore ==
    ~(person \in {"reading", "cancelling"} /\ mutex = "worker" /\ worker = "waitlock" /\ lock = "other")

CancelStopsLockWait ==
    (Alive /\ cancelRequested /\ worker = "waitlock" /\ lock = "other") => ENABLED LockWaitStops

Settles == <>Finished
====
