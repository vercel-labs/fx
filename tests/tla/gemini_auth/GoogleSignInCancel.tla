---- MODULE GoogleSignInCancel ----
\* How a Ctrl+C ends a Google sign-in while another fx holds google-auth.lock.
\* The sign-in attempt's worker (src/core/auth/login_flow.zig
\* SignInRuntime.completeToken) calls google_oauth.saveSignIn, which waits for
\* the lock (google_session.beginCancellableMutation, which ends at the
\* attempt's cancel), then passes the runtime's save gate
\* (SignInRuntime.AttemptSaveGate.enter, save_gate.SaveGate), which under
\* SignInRuntime.mutex refuses once the attempt was cancelled or moves the
\* state to "saving", then writes. The CLI loop (google_oauth.runLoginWithOptions)
\* sleeps, then reads the sign-in through SignInRuntime.pollTransition, which
\* takes the mutex; it acts on a Ctrl+C only between reads, by calling
\* SignInRuntime.cancel. Under the mutex, cancel records the attempt's cancel,
\* retires the attempt, and returns at once without waiting for the worker;
\* in "saving" it is too late: it records nothing, leaves the attempt to
\* publish what the save did, and returns FALSE. The CLI exits 130 when cancel
\* returned TRUE, else waits for the save's end (SignInRuntime.awaitSave) and
\* reports it (google_oauth.endOnInterrupt). After the write, the worker
\* publishes the end under the mutex, then tells deps.finish (tellFinish), and
\* only then returns (Attempt.done). pollTransition reports the current
\* attempt's end only once its worker returned, and a retired attempt's at
\* once; so awaitSave also waits for a current attempt that published its end
\* before the wait began. A retired attempt never publishes into the runtime.
\* Another fx takes and frees the lock, and fx can be killed at any step. The
\* write replaces google-auth.json in one atomic step.
\*
\* Rules:
\*   CancelStaysCancel      a cancel made before the save began to write saves
\*                          no login and is reported as a cancel, so only a
\*                          cancel after the gate is too late (RULES.md D6)
\*   ToldMatchesSaved       "cancelled" (exit 130) means no login was saved,
\*                          and "signed in" means it was
\*   RevokeWhatIsDropped    a cancel that drops granted tokens keeps them to revoke
\*   InputNeverWaitsOnStore the CLI's thread never waits for the runtime's mutex
\*                          while the worker waits for another fx's lock
\*                          (RULES.md H3)
\*   CancelStopsLockWait    once a cancel is recorded, the worker's lock wait
\*                          can end without the other fx (RULES.md D10, RULES D6)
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
    CliTrustsCancel,     \* the CLI waits for and reports the sign-in's own end when its cancel came too late
    AwaitSaveCovers,     \* what SignInRuntime.awaitSave waits for: "saving_only" (a
                         \* current attempt in "saving") or "published_end" (also one
                         \* that published its end, until its worker returns)
    MutexHeldAcrossWait, \* completeToken holds SignInRuntime.mutex while the save waits
    CancellableLockWait, \* the save's lock wait ends once a cancel is recorded
    MaxOtherHolds,       \* how many times another fx takes google-auth.lock
    ModelSaveGate,       \* split Write/Publish and model digest, write failure, peek, and picker visibility
    DigestPlace,         \* where saved_token_digest is recorded: "gate" or "after_write"
    ClearDigestOnFail,   \* whether endFailedSave clears saved_token_digest after a failed write
    TooLatePopCloses,    \* whether a too-late pop/close during saving/succeeded hides the picker as foreign
    TeamPickerActivates  \* whether opening the team picker after sign-in activates picker_active

ASSUME CheckPlace \in {"none", "before_lock", "under_lock"}
ASSUME SaveFailMapping \in {"never", "cancel_error", "after_cancel"}
ASSUME CliTrustsCancel \in BOOLEAN
ASSUME AwaitSaveCovers \in {"saving_only", "published_end"}
ASSUME MutexHeldAcrossWait \in BOOLEAN
ASSUME CancellableLockWait \in BOOLEAN
ASSUME MaxOtherHolds \in Nat
ASSUME ModelSaveGate \in BOOLEAN
ASSUME DigestPlace \in {"gate", "after_write"}
ASSUME ClearDigestOnFail \in BOOLEAN
ASSUME TooLatePopCloses \in BOOLEAN
ASSUME TeamPickerActivates \in BOOLEAN

None == "none"
Ended == {"succeeded", "failed", "cancelled"}
BeforeWrite == {"exchanging", "completing", "waitlock", "locked"}

VARIABLES
    worker,          \* the sign-in worker's step
    granted,         \* the issuer granted tokens to this sign-in
    kept,            \* the dropped tokens are kept to revoke
    saved,           \* google-auth.json holds this sign-in's login
    state,           \* SignInRuntime.state
    cancelRequested, \* the attempt's cancel flag (Attempt.cancel)
    mutex,           \* holder of SignInRuntime.mutex across a wait
    lock,            \* holder of google-auth.lock
    otherHolds,      \* times another fx took the lock
    person,          \* the CLI loop's step
    signalled,       \* the person pressed Ctrl+C (the SIGINT flag)
    told,            \* what the CLI told the person
    cancelReturned,  \* what SignInRuntime.cancel returned
    recordedEarly,   \* the CLI's cancel took the mutex before the save began to write
    killed,
    digestSet,       \* SignInRuntime.saved_token_digest holds this sign-in's token
    falseForeign,    \* a waiting worker saw the saved token before digestSet and treated it as another fx
    pickerActive,    \* AuthRuntime.picker_active
    teamPickerOpen,  \* openSignedInTeamPicker ran after sign-in succeeded
    falseClose,      \* a too-late pop/close hid the picker or emitted the foreign-session notice
    pickerDismissed  \* ClosePicker already fired (bounds the optional dismissal step)

gateVars == <<digestSet, falseForeign, pickerActive, teamPickerOpen, falseClose, pickerDismissed>>
vars == <<worker, granted, kept, saved, state, cancelRequested, mutex, lock, otherHolds,
          person, signalled, told, cancelReturned, recordedEarly, killed, gateVars>>
workerVars == <<worker, granted, kept, saved, state, mutex, lock>>
personVars == <<person, signalled, told, cancelReturned, recordedEarly>>

TypeOK ==
    /\ worker \in BeforeWrite \cup {"writing", "written", "finishing", "done", "dead"}
    /\ granted \in BOOLEAN
    /\ kept \in BOOLEAN
    /\ saved \in BOOLEAN
    /\ state \in {"polling", "saving"} \cup Ended
    /\ cancelRequested \in BOOLEAN
    /\ mutex \in {None, "worker"}
    /\ lock \in {None, "worker", "other"}
    /\ otherHolds \in 0..MaxOtherHolds
    /\ person \in {"sleeping", "reading", "cancelling", "reporting", "told", "dead"}
    /\ signalled \in BOOLEAN
    /\ told \in {None, "cancelled", "signed_in", "failed"}
    /\ cancelReturned \in BOOLEAN
    /\ recordedEarly \in BOOLEAN
    /\ killed \in BOOLEAN
    /\ digestSet \in BOOLEAN
    /\ falseForeign \in BOOLEAN
    /\ pickerActive \in BOOLEAN
    /\ teamPickerOpen \in BOOLEAN
    /\ falseClose \in BOOLEAN
    /\ pickerDismissed \in BOOLEAN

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
    /\ digestSet = FALSE
    /\ falseForeign = FALSE
    /\ pickerActive = TRUE
    /\ teamPickerOpen = FALSE
    /\ falseClose = FALSE
    /\ pickerDismissed = FALSE

Alive == ~killed

\* login_flow.zig saveMayWrite, inside SignInRuntime.currentLocked.
SaveMayWrite == state = "polling" /\ ~cancelRequested

\* A cancel retired the attempt, so it no longer publishes into the runtime.
Retired == state = "cancelled"

\* Every cancel but a too-late one records the attempt's cancel and retires the
\* attempt; a too-late one records nothing and leaves it current.
AttemptCurrent == ~cancelRequested

\* pollTransition reports an end: the current attempt's once its worker
\* returned, a retired attempt's at once.
PollSeesEnd == state \in Ended /\ (worker = "done" \/ ~AttemptCurrent)

\* awaitSave returned: it waits on the current attempt's worker in the states
\* it covers, and returns at once in the others.
AwaitSaveEnded ==
    LET covered == IF AwaitSaveCovers = "published_end"
                     THEN {"saving", "succeeded", "failed"}
                     ELSE {"saving"}
    IN (state \in covered /\ AttemptCurrent) => worker = "done"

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
       /\ state' = IF asCancel \/ Retired THEN state ELSE "failed"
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
                     /\ digestSet' = IF ModelSaveGate /\ DigestPlace = "gate" THEN TRUE ELSE digestSet
                     /\ UNCHANGED <<kept, saved, lock, mutex>>
                ELSE /\ SaveFailed(TRUE)
                     /\ lock' = None
                     /\ UNCHANGED digestSet
         [] OTHER ->
              /\ worker' = "writing"
              /\ UNCHANGED <<kept, saved, state, lock, mutex, digestSet>>
    /\ UNCHANGED <<granted, falseForeign, pickerActive, teamPickerOpen, falseClose, pickerDismissed>>

\* The write lands and releases the store lock. With ModelSaveGate, publishing
\* the completion under the runtime mutex is a separate step (Publish), so a
\* waiting worker can peek the stored token in between.
Write ==
    /\ Alive /\ worker = "writing" /\ CanTakeMutex
    /\ saved' = TRUE
    /\ lock' = None
    /\ IF ModelSaveGate
         THEN /\ worker' = "written"
              /\ UNCHANGED <<state, mutex>>
         ELSE /\ state' = IF Retired THEN state ELSE "succeeded"
              /\ worker' = "finishing"
              /\ mutex' = None
    /\ UNCHANGED <<granted, kept, gateVars>>

\* After save() returns, completeToken takes the runtime mutex and publishes
\* "succeeded". The old order (DigestPlace = "after_write") set the token
\* digest only here, after the store lock was already released.
Publish ==
    /\ Alive /\ ModelSaveGate /\ worker = "written" /\ CanTakeMutex
    /\ state' = IF Retired THEN state ELSE "succeeded"
    /\ digestSet' = IF DigestPlace = "after_write" /\ ~Retired THEN TRUE ELSE digestSet
    /\ worker' = "finishing"
    /\ mutex' = None
    /\ UNCHANGED <<granted, kept, saved, lock, falseForeign, pickerActive, teamPickerOpen, falseClose, pickerDismissed>>

\* The write fails after passing the gate (endFailedSave .failed branch).
WriteFails ==
    /\ Alive /\ ModelSaveGate /\ worker = "writing" /\ CanTakeMutex
    /\ state' = IF Retired THEN state ELSE "failed"
    /\ digestSet' = IF ClearDigestOnFail THEN FALSE ELSE digestSet
    /\ worker' = "done"
    /\ lock' = None
    /\ mutex' = None
    /\ UNCHANGED <<granted, kept, saved, falseForeign, pickerActive, teamPickerOpen, falseClose, pickerDismissed>>

\* The worker tells deps.finish, then returns and sets Attempt.done. (The ends
\* that write nothing do the same; no too-late cancel precedes them, so the
\* model sets their worker to "done" at once.)
Return ==
    /\ Alive /\ worker = "finishing"
    /\ worker' = "done"
    /\ UNCHANGED <<granted, kept, saved, state, mutex, lock>>

WorkerStep ==
    /\ (\/ /\ (Exchange \/ ExchangeStopped \/ ExchangeFails \/ BeginSave \/ TakeLock
               \/ LockWaitStops \/ LockGivesUp \/ Return)
           /\ UNCHANGED gateVars
        \/ Gate \/ Write \/ Publish \/ WriteFails)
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

\* Between reads, the loop sees the flag and calls cancel.
SeeCtrlC ==
    /\ Alive /\ person = "sleeping" /\ signalled
    /\ person' = "cancelling"
    /\ UNCHANGED <<signalled, told, cancelReturned, recordedEarly, cancelRequested>>

\* The loop wakes and calls pollTransition, which takes the mutex.
StartRead ==
    /\ Alive /\ person = "sleeping" /\ ~signalled
    /\ person' = "reading"
    /\ UNCHANGED <<signalled, told, cancelReturned, recordedEarly, cancelRequested>>

OpenTeamPickerIfSignedIn(outcome) ==
    IF ModelSaveGate /\ outcome = "signed_in"
      THEN /\ teamPickerOpen' = TRUE
           /\ pickerActive' = (pickerActive \/ TeamPickerActivates)
           /\ UNCHANGED <<digestSet, falseForeign, falseClose, pickerDismissed>>
      ELSE UNCHANGED gateVars

FinishRead ==
    /\ Alive /\ person = "reading" /\ mutex = None
    /\ IF PollSeesEnd
         THEN /\ told' = Outcome(state)
              /\ person' = "told"
              /\ OpenTeamPickerIfSignedIn(Outcome(state))
         ELSE /\ person' = "sleeping"
              /\ UNCHANGED <<told, gateVars>>
    /\ UNCHANGED <<signalled, cancelReturned, recordedEarly, cancelRequested>>

\* cancel takes the mutex and returns without waiting for the worker. After the
\* gate it is too late: it records nothing and leaves the attempt current.
\* Before, it records the attempt's cancel and retires a polling attempt.
CancelTakesMutex ==
    /\ Alive /\ person = "cancelling" /\ mutex = None
    /\ recordedEarly' = (worker \in BeforeWrite)
    /\ IF state = "saving"
         THEN /\ cancelReturned' = FALSE
              /\ UNCHANGED <<cancelRequested, state>>
         ELSE /\ cancelRequested' = TRUE
              /\ cancelReturned' = (state = "polling")
              /\ state' = IF state = "polling" THEN "cancelled" ELSE state
    /\ IF ModelSaveGate /\ state \in {"saving", "succeeded"} /\ TooLatePopCloses
         THEN /\ pickerActive' = FALSE
              /\ falseClose' = TRUE
              /\ UNCHANGED <<digestSet, falseForeign, teamPickerOpen, pickerDismissed>>
         ELSE UNCHANGED gateVars
    /\ person' = "reporting"
    /\ UNCHANGED <<signalled, told>>

\* The CLI tells the person how the sign-in ended: a cancel that took the
\* sign-in at once, or else the end the save publishes (awaitSave, then
\* pollTransition, which takes the mutex). endOnInterrupt tells a
\* pollTransition that saw no end as a cancel (exit 130).
Report ==
    /\ Alive /\ person = "reporting"
    /\ \/ /\ cancelReturned \/ ~CliTrustsCancel
          /\ told' = "cancelled"
          /\ UNCHANGED gateVars
       \/ /\ ~cancelReturned /\ CliTrustsCancel
          /\ AwaitSaveEnded /\ mutex = None
          /\ LET outcome == IF PollSeesEnd THEN Outcome(state) ELSE "cancelled"
             IN /\ told' = outcome
                /\ OpenTeamPickerIfSignedIn(outcome)
    /\ person' = "told"
    /\ UNCHANGED <<signalled, cancelReturned, recordedEarly, cancelRequested>>

\* cancel sets the state while it holds the mutex, so the gate sees it too.
PersonStep ==
    \/ /\ (PressCtrlC \/ SeeCtrlC \/ StartRead)
       /\ UNCHANGED <<workerVars, otherHolds, killed, gateVars>>
    \/ /\ (FinishRead \/ Report)
       /\ UNCHANGED <<workerVars, otherHolds, killed>>
    \/ /\ CancelTakesMutex
       /\ UNCHANGED <<worker, granted, kept, saved, mutex, lock, otherHolds, killed>>

\* A waiting worker checks the stored credential before the team is chosen.
PeekStored ==
    /\ Alive /\ ModelSaveGate /\ saved /\ ~teamPickerOpen /\ ~digestSet /\ ~falseForeign
    /\ falseForeign' = TRUE
    /\ UNCHANGED <<workerVars, cancelRequested, otherHolds, personVars, killed,
                   digestSet, pickerActive, teamPickerOpen, falseClose, pickerDismissed>>

\* Another UI path (such as closePicker on recovery Esc or composer edit) hides
\* the picker while the sign-in is already saving or succeeded.
ClosePicker ==
    /\ Alive /\ ModelSaveGate /\ state \in {"saving", "succeeded"}
    /\ pickerActive /\ ~pickerDismissed /\ person \notin {"told", "dead"}
    /\ pickerActive' = FALSE
    /\ pickerDismissed' = TRUE
    /\ UNCHANGED <<workerVars, cancelRequested, otherHolds, personVars, killed,
                   digestSet, falseForeign, teamPickerOpen, falseClose>>

\* ---- the environment ----

OtherTakesLock ==
    /\ lock = None /\ otherHolds < MaxOtherHolds
    /\ lock' = "other"
    /\ otherHolds' = otherHolds + 1
    /\ UNCHANGED <<worker, granted, kept, saved, state, cancelRequested, mutex,
                   personVars, killed, gateVars>>

OtherFreesLock ==
    /\ lock = "other"
    /\ lock' = None
    /\ UNCHANGED <<worker, granted, kept, saved, state, cancelRequested, mutex, otherHolds,
                   personVars, killed, gateVars>>

\* kill -9: the kernel frees the lock; a write that had not landed is lost.
Kill ==
    /\ Alive /\ person # "told"
    /\ killed' = TRUE
    /\ worker' = IF worker = "done" THEN "done" ELSE "dead"
    /\ person' = "dead"
    /\ lock' = IF lock = "worker" THEN None ELSE lock
    /\ mutex' = None
    /\ UNCHANGED <<granted, kept, saved, state, cancelRequested, otherHolds,
                   signalled, told, cancelReturned, recordedEarly, gateVars>>

Finished == person \in {"told", "dead"}

Next ==
    \/ WorkerStep \/ PersonStep \/ PeekStored \/ ClosePicker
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

OwnSaveRecognized == ~falseForeign

DigestClearedOnFailure == (ModelSaveGate /\ state = "failed") => ~digestSet

NoFalseForeignClose == ~falseClose

TeamPickerVisible == teamPickerOpen => pickerActive

Settles == <>Finished
====
