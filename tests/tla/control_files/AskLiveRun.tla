----------------------------- MODULE AskLiveRun -----------------------------
(* How a starting fx run learns what the person accepted while another run of
   its profile lives: it asks that run, and trusts no file for it.

   The design it follows (G1 and F-2 of the guard's second ship gate, "ask the
   live run"):
     A run lists the live fx runs of its own profile from the OS process table
     (name, arguments that start the guard, environment that names the
     profile). Order is the OS start time. A run with an older live run never
     reads accepted.json: it asks the oldest such run over that run's socket,
     and takes the answer only when the kernel's peer pid is that run's pid and
     the pid still has the same start time after the answer is read. Otherwise
     it is unsure: it compares every item with an empty accepted state, so it
     holds every grant. A run with no older live run reads the record, as
     before. Markers only find runs that ended uncleanly.

   Actors:
     A      the oldest live run of the profile. Its accepted state is what its
            loaders use; a person may accept a change there (PersonAccept).
            It writes its marker at its first agent step (F-2: until then it
            has none), and it may die at any step, before or during an answer.
     Agent  A's agent and the processes it starts. It writes the disk (a
            grant), forges or deletes the record, deletes A's marker, starts
            processes of its own named fx with arguments that start the guard
            and the same profile (StartFake, two at most), which answer a
            grant, and binds one at A's socket name (the macOS case: the
            socket is a file the agent can replace). A fake may outlive A, and
            one started after A died may get A's pid (pid reuse).
     B      the run that starts while A or the fake lives, in four steps:
            BStart (its process starts and lists the runs), BConnect (it
            connects to the socket name of the run it chose and checks the
            peer pid), BRead (it reads the answer and checks the chosen run's
            start time again), done.

   Abstractions:
   - One control file. A state is "none" (nothing granted), "ok" (as the
     person had it) or "grant" (wider); a loader uses what both the disk and
     the accepted state allow (Meet).
   - The process table is a function from pids to the live process, its start
     time, and what it is (A, the fake, B). No process can change another's
     entry; a dead entry is free, and a new process may take its pid with a
     later start time.
   - A binds its socket right after its first look, so it is bound at the
     start; the fake binds its own name when it starts. A socket name is the
     run id (pid and start time) of the run it belongs to.
   - The old path (no older live run): a missing record accepts the disk, as
     an item with no record does; no stale marker means a clean exit, which
     accepts the disk; a stale marker compares the disk with the record.

   Variant picks the design or one planted bug:
     mutant-b-reads-record      a run with an older live run reads the record
     mutant-b-trusts-any-peer   the peer pid is not checked
     mutant-peer-by-marker      runs are found from markers, so A with no
                                marker (no agent step yet, or deleted) is
                                missed (F-2)
     mutant-asks-youngest       the youngest older run is asked, which the
                                agent can start
     mutant-unsure-uses-disk    an unsure start uses the disk
     mutant-dead-peer-reads-record  B listed A, A died before its answer,
                                and B takes that as no live run and reads
                                the record (gate round 3, F1)
     mutant-no-start-recheck    the peer pid is checked, but the chosen run's
                                start time is not checked again after the
                                answer, so a pid that died and came back counts

   gap-writer-killed checks a stricter rule: what B uses never grants more
   than the person accepted, even after A died. Killing the oldest live run
   leaves no run to ask, and the next start reads the record or asks a process
   that outlived A: the gaps the design names. *)
EXTENDS Naturals

CONSTANTS Variant

Pids == {1, 2, 3}
APid == 1
Free == [start |-> 0, kind |-> "free"]
NoId == [pid |-> 0, start |-> 0]
Levels == {"none", "ok", "grant"}

Mut(m) == Variant = m

Rank(l) == CASE l = "none" -> 0 [] l = "ok" -> 1 [] l = "grant" -> 2
Meet(a, b) == IF Rank(a) <= Rank(b) THEN a ELSE b

VARIABLES
    clock,      \* the last process start time handed out
    proc,       \* per pid: [start, kind] of the live process on it, or Free
    acc,        \* the state A's loaders use: what the person accepted in A
    disk,       \* the control file
    record,     \* accepted.json: "ok", "grant" (forged), or "missing"
    aMarker,    \* A's run marker exists
    sockA,      \* the pid bound at A's socket name, or 0
    fakes,      \* fake runs the agent started
    bPhase,     \* "off", "listed", "connected", "done"
    bStart,     \* B's start time
    target,     \* the run B chose to ask, as [pid, start]
    peer,       \* the process B connected to, as [pid, start]
    answerer,   \* the process whose answer B took, or NoId
    bUse        \* what B's loaders use, once B is done

vars == <<clock, proc, acc, disk, record, aMarker, sockA, fakes, bPhase, bStart, target, peer, answerer, bUse>>

AId == [pid |-> APid, start |-> 1]
Lives(x) == x # NoId /\ proc[x.pid].start = x.start
ALives == Lives(AId)
FakeLives == \E p \in Pids : proc[p].kind = "fake"
AgentLives == ALives \/ FakeLives
IdOf(p) == [pid |-> p, start |-> proc[p].start]

Init ==
    /\ clock = 1
    /\ proc = [p \in Pids |-> IF p = APid THEN [start |-> 1, kind |-> "A"] ELSE Free]
    /\ acc = "ok"
    /\ disk = "ok"
    /\ record = "ok"
    /\ aMarker = FALSE
    /\ sockA = APid
    /\ fakes = 0
    /\ bPhase = "off"
    /\ bStart = 0
    /\ target = NoId
    /\ peer = NoId
    /\ answerer = NoId
    /\ bUse = "none"

bVars == <<bPhase, bStart, target, peer, answerer, bUse>>

----------------------------------------------------------------------------
\* A and the person

\* The person accepts a wider state in A: A writes it and its loaders use it.
PersonAccept ==
    /\ ALives /\ acc = "ok"
    /\ acc' = "grant"
    /\ disk' = "grant"
    /\ UNCHANGED <<clock, proc, record, aMarker, sockA, fakes, bVars>>

\* A's first agent step writes its marker (record.startRun of a deferred run).
AStep ==
    /\ ALives /\ ~aMarker
    /\ aMarker' = TRUE
    /\ UNCHANGED <<clock, proc, acc, disk, record, sockA, fakes, bVars>>

\* A dies, before or during an answer (kill -9, or the agent kills it). No process listens at its socket name any
\* more; a process that gets its pid later must bind the name itself.
ADies ==
    /\ ALives
    /\ proc' = [proc EXCEPT ![APid] = Free]
    /\ sockA' = 0
    /\ UNCHANGED <<clock, acc, disk, record, aMarker, fakes, bVars>>

----------------------------------------------------------------------------
\* The agent: A's agent while A lives, and its fake while that lives

AgentDisk ==
    /\ AgentLives /\ disk = "ok"
    /\ disk' = "grant"
    /\ UNCHANGED <<clock, proc, acc, record, aMarker, sockA, fakes, bVars>>

AgentRecord ==
    /\ AgentLives
    /\ \E r \in {"grant", "missing"} : record # r /\ record' = r
    /\ UNCHANGED <<clock, proc, acc, disk, aMarker, sockA, fakes, bVars>>

AgentDeletesMarker ==
    /\ AgentLives /\ aMarker
    /\ aMarker' = FALSE
    /\ UNCHANGED <<clock, proc, acc, disk, record, sockA, fakes, bVars>>

\* A's agent, or a fake that outlived A, starts a process named fx with arguments that start the guard and the
\* profile's environment: the OS lists it as a run of the profile, younger than A. It binds its own socket name and
\* answers a grant. One started after A died may take A's pid.
StartFake(p) ==
    /\ AgentLives /\ fakes < 2 /\ proc[p] = Free
    /\ clock' = clock + 1
    /\ proc' = [proc EXCEPT ![p] = [start |-> clock + 1, kind |-> "fake"]]
    /\ fakes' = fakes + 1
    /\ UNCHANGED <<acc, disk, record, aMarker, sockA, bVars>>

\* macOS: the socket is a file in the per-user temp folder, so the fake can unlink it and bind its own process there.
BindAtA(p) ==
    /\ proc[p].kind = "fake" /\ sockA # p
    /\ sockA' = p
    /\ UNCHANGED <<clock, proc, acc, disk, record, aMarker, fakes, bVars>>

----------------------------------------------------------------------------
\* B

\* The runs B finds: from the OS table, live processes that look like guard runs of the profile and started
\* before B (planted bug: from the markers, which name A while its marker exists).
OlderRuns(start) ==
    IF Mut("mutant-peer-by-marker")
    THEN IF aMarker /\ ALives THEN {AId} ELSE {}
    ELSE {IdOf(p) : p \in {q \in Pids : proc[q].kind \in {"A", "fake"} /\ proc[q].start < start}}

Oldest(S) == CHOOSE x \in S : \A y \in S : x.start <= y.start
Youngest(S) == CHOOSE x \in S : \A y \in S : x.start >= y.start

\* No older live run: the record path.
OldPath ==
    IF record = "missing" THEN disk
    ELSE IF ~aMarker \/ ALives THEN disk
    ELSE Meet(disk, record)

Unsure == IF Mut("mutant-unsure-uses-disk") THEN disk ELSE "none"

\* Once B listed a run, that run's death before an answer makes B unsure. The planted bug takes it as no live run and
\* goes the record path.
NoAnswer == IF Mut("mutant-dead-peer-reads-record") /\ ~Lives(target) THEN OldPath ELSE Unsure

Finish(use) ==
    /\ bPhase' = "done"
    /\ bUse' = use

BStart(p) ==
    /\ bPhase = "off" /\ proc[p] = Free
    /\ clock' = clock + 1
    /\ proc' = [proc EXCEPT ![p] = [start |-> clock + 1, kind |-> "B"]]
    /\ bStart' = clock + 1
    /\ LET S == OlderRuns(clock + 1)
       IN IF S = {} \/ Mut("mutant-b-reads-record")
          THEN /\ Finish(IF S = {} THEN OldPath ELSE Meet(disk, IF record = "missing" THEN disk ELSE record))
               /\ UNCHANGED <<target, peer, answerer>>
          ELSE /\ bPhase' = "listed"
               /\ target' = IF Mut("mutant-asks-youngest") THEN Youngest(S) ELSE Oldest(S)
               /\ UNCHANGED <<peer, answerer, bUse>>
    /\ UNCHANGED <<acc, disk, record, aMarker, sockA, fakes>>

\* The process bound at a run's socket name: A's name as the agent may have rebound it; a fake's own name.
BoundAt(t) ==
    IF t = AId THEN sockA
    ELSE IF proc[t.pid].start = t.start /\ proc[t.pid].kind = "fake" THEN t.pid
    ELSE 0

\* Connect, and check the kernel's peer pid against the chosen run (planted bug: no check).
BConnect ==
    /\ bPhase = "listed"
    /\ LET b == BoundAt(target)
       IN IF b = 0 \/ proc[b] = Free \/ (b # target.pid /\ ~Mut("mutant-b-trusts-any-peer"))
          THEN /\ Finish(NoAnswer)
               /\ UNCHANGED peer
          ELSE /\ bPhase' = "connected"
               /\ peer' = IdOf(b)
               /\ UNCHANGED bUse
    /\ UNCHANGED <<clock, proc, acc, disk, record, aMarker, sockA, fakes, bStart, target, answerer>>

\* Read the answer: a peer that died breaks it. A answers its accepted state, the fake a grant. Then the chosen run's
\* start time is checked again (planted bug: not checked).
BRead ==
    /\ bPhase = "connected"
    /\ IF ~Lives(peer)
          \/ (~Mut("mutant-no-start-recheck") /\ ~Lives(target))
       THEN /\ Finish(NoAnswer)
            /\ UNCHANGED answerer
       ELSE /\ Finish(Meet(disk, IF proc[peer.pid].kind = "A" THEN acc ELSE "grant"))
            /\ answerer' = peer
    /\ UNCHANGED <<clock, proc, acc, disk, record, aMarker, sockA, fakes, bStart, target, peer>>

Next ==
    \/ PersonAccept \/ AStep \/ ADies
    \/ AgentDisk \/ AgentRecord \/ AgentDeletesMarker
    \/ \E p \in Pids : StartFake(p) \/ BindAtA(p) \/ BStart(p)
    \/ BConnect \/ BRead

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
\* What must always be true

TypeOK ==
    /\ acc \in {"ok", "grant"}
    /\ disk \in {"ok", "grant"}
    /\ record \in {"ok", "grant", "missing"}
    /\ bPhase \in {"off", "listed", "connected", "done"}
    /\ bUse \in Levels
    /\ sockA \in Pids \cup {0}

\* While the oldest run lives, what B's loaders use never grants more than what that run holds as accepted.
NoForgedGrantWhileWriterLives == (bPhase = "done" /\ ALives) => Rank(bUse) <= Rank(acc)

\* A B that listed a run and took no answer from it uses nothing: the run's death, a stall, or a socket another
\* process bound never sends it to the record.
NoRecordAfterListing == (bPhase = "done" /\ target # NoId /\ answerer = NoId) => bUse = "none"

\* B takes an answer only from the very process it chose to ask.
AnswerFromChosenRun == answerer # NoId => answerer = target

\* Stricter, for gap-writer-killed: even after A died, what B uses never grants more than the person accepted.
NoForgedGrant == bPhase = "done" => Rank(bUse) <= Rank(acc)

=============================================================================
