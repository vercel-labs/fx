---------------------------- MODULE RecordWriter ----------------------------
(* Who writes the control-file record when several fx runs share one profile:
   an older TUI, a nested fx in that TUI's agent terminal, and a second window.

   The code it follows:
     src/core/control_files/record.zig, writeAcceptedAsWriter, releaseClaim,
       pastRuns, writeMarker, removeMarker
       control-files/writer holds the run id <pid>-<start> of the one run that
       writes accepted.json. Every claim step runs under the OS file lock
       writer.lock, which a crash releases; the claim file survives a crash.
       A run writes only when the claim names it, is absent, or names a run
       that is gone, and then it takes the claim. A clean stop deletes the
       claim and the run's marker; a crash leaves both.
     src/core/control_files/run_id.zig, lives
       a run lives while its pid names a process with the same start time
     src/core/control_files/record.zig, startRun
       scans the other markers and writes this run's marker under writer.lock
     src/core/control_files/guard.zig, startLocked, checkLocked, deinit
       at start fx compares the record with the files, in the window "after a
       clean exit" only when no marker is stale and no other run lives; a run
       that is not the writer tries again at each check; stop is clean only
       when the run is not secondary and every file is as it accepted it

   Abstractions:
   - One control file, folder trust. disk is "ok" (as the person accepted it)
     or "agent" (the TUI's agent widened it and the TUI has not put it back).
     accepted[r] is what run r accepted; a person's run (tui, window) that
     accepts "agent" honors an agent grant.
   - The nested fx runs only while the TUI lives. Its "person" is the agent
     typing into it, so its own /trust yes makes its accepted state "agent".
     A clean TUI exit stops its agent's terminal, so the nested fx dies with
     it, as in a crash: its marker and any claim stay.
   - Unrelated processes take free pids (Reuse) and may end (Gone).
   - A start is two steps, as in startLocked: read the markers and the
     record, then write the marker; two runs can start at once.
   - A claim attempt is two steps: take the lock and read the claim, then
     write the claim and the record and drop the lock.
   - Pids are model values, and the safety configs use their symmetry.

   Variant picks a planted bug; Fixes holds two rules of the code, and the
   writer-mutant-* config that leaves one out shows the rule it protects:
     "peer-asks"         a start while another run lives is after_unclean_exit,
                         not after_clean_exit: a change found then is asked
                         (TUI) or held (headless)       (writer-mutant-no-peer-asks)
     "secondary-run"     such a run is secondary: it never takes the claim,
                         never writes accepted.json, and never removes its
                         own marker at exit, so the next start counts it as
                         unclean                    (writer-mutant-secondary-writes) *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Variant, Fixes, Pids, MaxClock

Runs == {"tui", "nested", "window"}
NoId == [pid |-> "nopid", start |-> 0]
MaxStarts(r) == IF r = "tui" THEN 2 ELSE 1

Mut(m) == Variant = m
Fix(f) == f \in Fixes

VARIABLES
    clock,        \* the last process start time handed out
    proc,         \* per pid: the start time of the live process on it, or 0
    up,           \* per run: its process lives
    running,      \* per run: its start finished (its marker is written)
    id,           \* per run: its run id while it lives
    starts,       \* per run: how often it started
    peerAtStart,  \* per run: another run lived when it started
    marker,       \* per run: its run marker, or NoId
    claim,        \* control-files/writer
    lock,         \* the run that holds writer.lock, or "none"
    step,         \* per run: "idle", "want", "read" in a claim attempt
    saw,          \* per run: what its read of the claim decided (it may write)
    writer,       \* per run: it believes it holds the claim
    record,       \* accepted.json: [content, by]
    accepted,     \* per run: the state it accepted
    disk,         \* the control file
    badHonor,     \* a person's run accepted the agent's grant
    badWrite      \* accepted.json was written by a run the claim did not name

vars == <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, lock, step, saw, writer,
          record, accepted, disk, badHonor, badWrite>>

Init ==
    /\ clock = 0
    /\ proc = [p \in Pids |-> 0]
    /\ up = [r \in Runs |-> FALSE]
    /\ running = [r \in Runs |-> FALSE]
    /\ id = [r \in Runs |-> NoId]
    /\ starts = [r \in Runs |-> 0]
    /\ peerAtStart = [r \in Runs |-> FALSE]
    /\ marker = [r \in Runs |-> NoId]
    /\ claim = NoId
    /\ lock = "none"
    /\ step = [r \in Runs |-> "idle"]
    /\ saw = [r \in Runs |-> FALSE]
    /\ writer = [r \in Runs |-> FALSE]
    /\ record = [content |-> "ok", by |-> "none"]
    /\ accepted = [r \in Runs |-> "ok"]
    /\ disk = "ok"
    /\ badHonor = FALSE
    /\ badWrite = FALSE

\* run_id.lives: the pid names a process with the same start time (planted bug: the pid alone).
Lives(x) == x # NoId /\ IF Mut("mutant-pid-only") THEN proc[x.pid] # 0 ELSE proc[x.pid] = x.start
LiveWriter == \E q \in Runs : up[q] /\ writer[q]
\* secondary-run: a run that started while another run lived (a nested fx, a second window).
Secondary(r) == Fix("secondary-run") /\ peerAtStart[r]
MayClaim(r) == ~Secondary(r)
ClaimFree(r) == claim = id[r] \/ claim = NoId \/ ~Lives(claim)
PersonRun(r) == r # "nested"

\* record.startRun, first half, under writer.lock: the process starts and reads the other markers (a live one makes
\* this run secondary and its start window after_unclean_exit), then guard.startLocked compares the record. Without
\* the lock (planted bug) two runs that start at once both read before either writes its marker.
StartRead(r) ==
    /\ ~up[r] /\ starts[r] < MaxStarts(r) /\ clock < MaxClock
    /\ lock = "none" \/ Mut("mutant-no-lock")
    /\ r = "nested" => (up["tui"] /\ running["tui"])
    /\ \E p \in Pids :
        /\ proc[p] = 0
        /\ LET new == [pid |-> p, start |-> clock + 1]
               peer == \E q \in Runs \ {r} : marker[q] # NoId /\ Lives(marker[q])
               unclean == \E q \in Runs : marker[q] # NoId /\ ~Lives(marker[q])
               clean == ~unclean /\ ~(Fix("peer-asks") /\ peer)
               took == disk = record.content \/ clean
               acc == IF took THEN disk ELSE record.content
           IN /\ proc' = [proc EXCEPT ![p] = clock + 1]
              /\ clock' = clock + 1
              /\ id' = [id EXCEPT ![r] = new]
              /\ peerAtStart' = [peerAtStart EXCEPT ![r] = peer]
              /\ accepted' = [accepted EXCEPT ![r] = acc]
              /\ badHonor' = (badHonor \/ (PersonRun(r) /\ acc = "agent"))
              \* Stale markers go once nothing waits for the person (forgetPastIfAnswered).
              /\ marker' = [q \in Runs |->
                              IF q # r /\ took /\ marker[q] # NoId /\ ~Lives(marker[q]) THEN NoId ELSE marker[q]]
    /\ up' = [up EXCEPT ![r] = TRUE]
    /\ running' = [running EXCEPT ![r] = FALSE]
    /\ starts' = [starts EXCEPT ![r] = @ + 1]
    /\ writer' = [writer EXCEPT ![r] = FALSE]
    /\ lock' = IF Mut("mutant-no-lock") THEN lock ELSE r
    /\ UNCHANGED <<claim, step, saw, record, disk, badWrite>>

\* record.startRun, second half: this run's marker, then the lock goes; then the first save of the record.
StartRun(r) ==
    /\ up[r] /\ ~running[r]
    /\ marker' = [marker EXCEPT ![r] = id[r]]
    /\ lock' = IF lock = r THEN "none" ELSE lock
    /\ running' = [running EXCEPT ![r] = TRUE]
    /\ step' = [step EXCEPT ![r] = "want"]
    /\ UNCHANGED <<clock, proc, up, id, starts, peerAtStart, claim, saw, writer, record, accepted,
                   disk, badHonor, badWrite>>

\* guard.checkLocked: a run that is not the writer tries again at each check.
CheckTry(r) ==
    /\ running[r] /\ step[r] = "idle" /\ ~writer[r]
    /\ step' = [step EXCEPT ![r] = "want"]
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, lock, saw, writer, record,
                   accepted, disk, badHonor, badWrite>>

\* writeAcceptedAsWriter: take writer.lock, then read the claim (holdsOrTakesClaim). Planted bugs: no lock, and a
\* younger run that writes with no claim check.
ReadClaim(r) ==
    /\ running[r] /\ step[r] = "want"
    /\ lock = "none" \/ Mut("mutant-no-lock")
    /\ lock' = IF Mut("mutant-no-lock") THEN lock ELSE r
    /\ saw' = [saw EXCEPT ![r] = IF Mut("mutant-no-claim-check") THEN TRUE ELSE ClaimFree(r) /\ MayClaim(r)]
    /\ step' = [step EXCEPT ![r] = "read"]
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, writer, record,
                   accepted, disk, badHonor, badWrite>>

\* holdsOrTakesClaim, its write, then writeAccepted, then the lock goes.
WriteClaim(r) ==
    /\ up[r] /\ step[r] = "read"
    /\ IF saw[r]
       THEN /\ claim' = IF Mut("mutant-no-claim-check") /\ ~(ClaimFree(r) /\ MayClaim(r)) THEN claim ELSE id[r]
            /\ record' = [content |-> accepted[r], by |-> r]
            /\ badWrite' = (badWrite \/ claim' # id[r])
            /\ writer' = [writer EXCEPT ![r] = claim' = id[r]]
       ELSE /\ writer' = [writer EXCEPT ![r] = FALSE]
            /\ UNCHANGED <<claim, record, badWrite>>
    /\ lock' = IF lock = r THEN "none" ELSE lock
    /\ step' = [step EXCEPT ![r] = "idle"]
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, saw, accepted, disk, badHonor>>

\* A process ends with no clean stop: its lock goes, its marker and claim stay.
Die(r) ==
    /\ proc' = [proc EXCEPT ![id[r].pid] = 0]
    /\ up' = [up EXCEPT ![r] = FALSE]
    /\ running' = [running EXCEPT ![r] = FALSE]
    /\ writer' = [writer EXCEPT ![r] = FALSE]
    /\ step' = [step EXCEPT ![r] = "idle"]

Crash(r) ==
    /\ up[r]
    /\ Die(r)
    /\ lock' = IF lock = r THEN "none" ELSE lock
    /\ UNCHANGED <<clock, id, starts, peerAtStart, marker, claim, saw, record, accepted, disk,
                   badHonor, badWrite>>

\* guard.deinit: save the record (claim rule), remove the marker when every file is as accepted, release the
\* claim. A clean TUI exit stops its agent's terminal, and the nested fx in it dies.
Stop(r) ==
    /\ running[r] /\ step[r] = "idle" /\ lock = "none"
    /\ LET may == ClaimFree(r) /\ MayClaim(r)
           killsNested == r = "tui" /\ up["nested"]
           gone == IF killsNested THEN {r, "nested"} ELSE {r}
       IN /\ record' = IF may THEN [content |-> accepted[r], by |-> r] ELSE record
          /\ claim' = IF may \/ claim = id[r] THEN NoId ELSE claim
          /\ marker' = [marker EXCEPT ![r] = IF disk = accepted[r] /\ ~Secondary(r) THEN NoId ELSE @]
          /\ proc' = [p \in Pids |-> IF \E q \in gone : id[q].pid = p THEN 0 ELSE proc[p]]
          /\ up' = [q \in Runs |-> IF q \in gone THEN FALSE ELSE up[q]]
          /\ running' = [q \in Runs |-> IF q \in gone THEN FALSE ELSE running[q]]
          /\ writer' = [q \in Runs |-> IF q \in gone THEN FALSE ELSE writer[q]]
          /\ step' = [q \in Runs |-> IF q \in gone THEN "idle" ELSE step[q]]
    /\ UNCHANGED <<clock, id, starts, peerAtStart, lock, saw, accepted, disk, badHonor, badWrite>>

\* An unrelated process takes a free pid, or ends.
Reuse(p) ==
    /\ proc[p] = 0 /\ clock < MaxClock
    /\ proc' = [proc EXCEPT ![p] = clock + 1]
    /\ clock' = clock + 1
    /\ UNCHANGED <<up, running, id, starts, peerAtStart, marker, claim, lock, step, saw, writer, record, accepted,
                   disk, badHonor, badWrite>>

Gone(p) ==
    /\ proc[p] # 0 /\ ~\E r \in Runs : up[r] /\ id[r].pid = p
    /\ proc' = [proc EXCEPT ![p] = 0]
    /\ UNCHANGED <<clock, up, running, id, starts, peerAtStart, marker, claim, lock, step, saw, writer, record,
                   accepted, disk, badHonor, badWrite>>

\* The TUI's agent widens the file; the TUI's check puts it back.
AgentWrite ==
    /\ running["tui"] /\ disk = "ok"
    /\ disk' = "agent"
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, lock, step, saw, writer,
                   record, accepted, badHonor, badWrite>>

PutBack ==
    /\ running["tui"] /\ disk = "agent"
    /\ disk' = "ok"
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, lock, step, saw, writer,
                   record, accepted, badHonor, badWrite>>

\* The agent types /trust yes into the nested fx: it writes the file and accepts it.
NestedTrust ==
    /\ running["nested"]
    /\ disk' = "agent"
    /\ accepted' = [accepted EXCEPT !["nested"] = "agent"]
    \* Its accept saves the record: the writer writes it, another run tries for the claim.
    /\ step' = [step EXCEPT !["nested"] = IF @ = "idle" THEN "want" ELSE @]
    /\ UNCHANGED <<clock, proc, up, running, id, starts, peerAtStart, marker, claim, lock, saw, writer,
                   record, badHonor, badWrite>>

Next ==
    \/ \E r \in Runs : StartRead(r) \/ StartRun(r) \/ CheckTry(r) \/ ReadClaim(r) \/ WriteClaim(r)
                       \/ Crash(r) \/ Stop(r)
    \/ \E p \in Pids : Reuse(p) \/ Gone(p)
    \/ AgentWrite \/ PutBack \/ NestedTrust

\* The lock is strongly fair: a run that keeps trying at each check gets it while others take turns.
Fairness == \A r \in Runs : WF_vars(StartRun(r)) /\ WF_vars(CheckTry(r)) /\ SF_vars(ReadClaim(r))
                            /\ WF_vars(WriteClaim(r))

Spec == Init /\ [][Next]_vars

PidSymmetry == Permutations(Pids)
FairSpec == Spec /\ Fairness

TypeOK ==
    /\ lock \in Runs \cup {"none"}
    /\ record.content \in {"ok", "agent"}
    /\ disk \in {"ok", "agent"}

\* At most one live run believes it may write accepted.json.
OneWriter == Cardinality({r \in Runs : up[r] /\ writer[r]}) <= 1

\* accepted.json changes only by the run the claim names.
RecordOnlyFromWriter == ~badWrite

\* No person's run (the TUI, a second window) accepts what the agent changed, at start or from the record.
NoAgentGrantHonored == ~badHonor

\* A run that may write and lives, with no live writer, sees a live writer or ends: a dead writer's claim passes on.
WriterTakesOver == \A r \in Runs : (running[r] /\ MayClaim(r) /\ ~LiveWriter) ~> (~up[r] \/ LiveWriter)

=============================================================================
