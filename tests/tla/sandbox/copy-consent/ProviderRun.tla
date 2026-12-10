----------------------------- MODULE ProviderRun -----------------------------
(***************************************************************************)
(* One or two shell calls that fx places on its built-in provider, the     *)
(* `fx sandbox run` program, which does every Vercel action through the    *)
(* Vercel Sandbox CLI. This models code that has not landed yet.           *)
(*                                                                         *)
(* Consent comes from the person's profile config: its `copy` key lists    *)
(* the folders whose repositories fx may copy, or says "all". A file in    *)
(* the repository never counts. For a repository the config does not      *)
(* cover, fx asks; a yes holds for this fx process (YesScope "process"),   *)
(* or adds the folder to `copy` for every process (YesScope "config").     *)
(* Then fx launches the program. The program takes its sandbox's run lock, copies  *)
(* the worktree when the sandbox copy is behind, and starts the command    *)
(* with one `vercel sandbox exec`. The Mac is the source of truth: a run   *)
(* never writes Mac files, and the sandbox copy's changes come back only   *)
(* when the person pulls them. A sandbox copy with changes the Mac does    *)
(* not have blocks the next run (exit 125) until it is pulled or forced.   *)
(*                                                                         *)
(* The CLI as measured: every CLI error exits 1, a code a command can also *)
(* give, so the program reads its own start and exit markers. A signal to  *)
(* the CLI stops only the CLI, and the remote command runs on. So the      *)
(* program stops a command itself: a second exec kills the command's       *)
(* process group (the helper starts it with setsid) and leaves a cancel    *)
(* mark, which keeps a command that has not started yet from starting. The *)
(* stream can end after the start marker and before the exit marker; the   *)
(* result is then unknown (255). The helper also guards the copy in the   *)
(* sandbox: it starts a command only while no copy runs and the copy holds *)
(* the tree the run expects, and a copy waits for running commands, so a   *)
(* request that outlived its program never runs on a moved tree.           *)
(*                                                                         *)
(* Time moves in ticks only while a stop is in flight: fx sends SIGKILL    *)
(* Grace ticks after SIGTERM, and the program's kill lands after KillTicks.*)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Calls,          \* the shell calls, as model values
    Bug,            \* "none", or the one defect a config plants
    Identity,       \* "per_agent": a sandbox per agent and worktree; "per_worktree": one per worktree
    SameOwner,      \* TRUE: every call comes from one agent; FALSE: each call has its own agent
    Channel,        \* how a call can ask the person: "tui", "headless", or "sub_agent"
    CopyConfig,     \* "covers": the profile's `copy` key covers the repository; "none": it does not
    RepoClaim,      \* TRUE: the repository holds a file that claims a copy grant, which must not count
    YesScope,       \* the reach of a yes to the question: "process" or "config"
    Faults,         \* TRUE: CLI calls can fail, and the stream can end after a start
    Grace,          \* ticks between fx's SIGTERM and its SIGKILL
    KillTicks,      \* ticks the program's remote kill takes to land
    MaxEdits        \* Mac edits in one behavior

ASSUME Bug \in {"none", "copy_during_run", "cli_code", "signal_only_stop",
                "no_cancel_mark", "no_dirty_check", "copy_before_consent",
                "lost_as_125", "no_remote_lock", "repo_file_grants",
                "ask_despite_config", "other_yes_counts"}
ASSUME Identity \in {"per_agent", "per_worktree"}
ASSUME Channel \in {"tui", "headless", "sub_agent"}
ASSUME CopyConfig \in {"none", "covers"}
ASSUME RepoClaim \in BOOLEAN
ASSUME YesScope \in {"process", "config"}

Owner(c) == IF SameOwner THEN "a1" ELSE c
Owners == {Owner(c) : c \in Calls}
\* The sandbox side's guard of the copy, which fx-cloud and "no_remote_lock" lack.
RemoteGuard == Bug \notin {"copy_during_run", "no_remote_lock"}
Box(c) == IF Identity = "per_agent" THEN Owner(c) ELSE "worktree"
Boxes == {Box(c) : c \in Calls}
InBox(b) == {c \in Calls : Box(c) = b}

Phases == {"idle", "consent", "asking", "lock", "copying", "exec", "running",
           "cleanup", "done"}
Results == {"none", "ran", "125", "143", "255", "forced", "E7", "E8", "E10"}

VARIABLES
    consent,        \* [Owners -> ...]: "none", "yes" (an answered yes), or "declined" (the decline mark of this turn)
    asking,         \* the calls whose copy question is open
    macVer,         \* the Mac worktree's version
    edits,          \* Mac edits so far
    copyVer,        \* [Boxes -> -1..]: the version the sandbox copy holds; -1: none, or unknown after a broken copy
    dirty,          \* [Boxes -> BOOLEAN]: commands changed the copy since its last copy or pull
    holders,        \* [Boxes -> SUBSET Calls]: calls holding the run lock shared, so their command may run
    copier,         \* [Boxes -> Calls \cup {"none"}]: the call holding the run lock alone, to copy
    phase,          \* [Calls -> Phases]
    sent,           \* [Calls -> BOOLEAN]: the exec request is out, so the helper may start the command
    wantVer,        \* [Calls -> -1..]: the version the call's lock step found or put in its sandbox
    seenVer,        \* [Calls -> -1..]: the version the command saw when it started
    started,        \* [Calls -> BOOLEAN]: the program read the start marker
    remote,         \* [Calls -> {"none", "running", "exited", "killed"}]: the remote command
    code,           \* [Calls -> 0..1]: its exit code
    stopReq,        \* [Calls -> BOOLEAN]: fx sent SIGTERM
    term,           \* [Calls -> -1..Grace]: ticks since SIGTERM, or -1
    killWait,       \* [Calls -> -1..KillTicks]: ticks the program's kill has been in flight, or -1
    cancelled,      \* [Calls -> BOOLEAN]: the cancel mark is in the sandbox
    prog,           \* [Calls -> {"none", "live", "dead"}]: the program process
    result,         \* [Calls -> Results]: what fx tells the model
    repCode,        \* [Calls -> -1..1]: the code fx reports with "ran"
    lostSandbox,    \* a copy overwrote changes in the sandbox copy that were not pulled
    copiedEarly,    \* a copy happened before a yes
    treeMoved       \* a copy changed the sandbox copy while a command ran in it

vars == <<consent, asking, macVer, edits, copyVer, dirty, holders, copier, phase,
          sent, wantVer, seenVer, started, remote, code, stopReq, term, killWait,
          cancelled, prog, result, repCode, lostSandbox, copiedEarly, treeMoved>>

\* The variables most actions leave alone, in groups.
person == <<macVer, edits>>
marks == <<lostSandbox, copiedEarly, treeMoved>>
stopv == <<stopReq, term, killWait, cancelled>>

\* The person allowed the copy for this owner: in the profile config, or with a yes.
Granted(o) == CopyConfig = "covers" \/ consent[o] = "yes"
\* What fx counts. "ask_despite_config" is today's built-in runner, which has no `copy` key
\* and asks for each folder; "repo_file_grants" lets a repository file grant the copy.
Counted(o) ==
    \/ IF Bug = "ask_despite_config" THEN consent[o] = "yes" ELSE Granted(o)
    \/ Bug = "repo_file_grants" /\ RepoClaim
    \/ Bug = "other_yes_counts" /\ consent[o] = "other_yes"

Init ==
    /\ consent = [o \in Owners |-> "none"]
    /\ asking = {}
    /\ macVer = 0
    /\ edits = 0
    /\ copyVer = [b \in Boxes |-> -1]
    /\ dirty = [b \in Boxes |-> FALSE]
    /\ holders = [b \in Boxes |-> {}]
    /\ copier = [b \in Boxes |-> "none"]
    /\ phase = [c \in Calls |-> "idle"]
    /\ sent = [c \in Calls |-> FALSE]
    /\ wantVer = [c \in Calls |-> -1]
    /\ seenVer = [c \in Calls |-> -1]
    /\ started = [c \in Calls |-> FALSE]
    /\ remote = [c \in Calls |-> "none"]
    /\ code = [c \in Calls |-> 0]
    /\ stopReq = [c \in Calls |-> FALSE]
    /\ term = [c \in Calls |-> -1]
    /\ killWait = [c \in Calls |-> -1]
    /\ cancelled = [c \in Calls |-> FALSE]
    /\ prog = [c \in Calls |-> "none"]
    /\ result = [c \in Calls |-> "none"]
    /\ repCode = [c \in Calls |-> -1]
    /\ lostSandbox = FALSE
    /\ copiedEarly = FALSE
    /\ treeMoved = FALSE

\* A call ends: fx reports `res`, the program exits, and it lets go of the run lock.
Finish(c, res, rc) ==
    /\ phase' = [phase EXCEPT ![c] = "done"]
    /\ result' = [result EXCEPT ![c] = res]
    /\ repCode' = [repCode EXCEPT ![c] = rc]
    /\ holders' = [holders EXCEPT ![Box(c)] = @ \ {c}]
    /\ copier' = [copier EXCEPT ![Box(c)] = IF @ = c THEN "none" ELSE @]
    /\ prog' = [prog EXCEPT ![c] = IF @ = "live" THEN "dead" ELSE @]

-----------------------------------------------------------------------------
(* fx: placement and consent, before the program starts.                   *)

Place(c) ==
    /\ phase[c] = "idle"
    /\ phase' = [phase EXCEPT ![c] = "consent"]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, holders, copier, sent,
                   wantVer, seenVer, started, remote, code, stopv, prog, result,
                   repCode, marks>>

Launch(c) ==
    /\ phase' = [phase EXCEPT ![c] = "lock"]
    /\ prog' = [prog EXCEPT ![c] = "live"]

CheckConsent(c) ==
    /\ phase[c] = "consent"
    /\ IF Counted(Owner(c)) \/ Bug = "copy_before_consent"
         THEN /\ Launch(c)
              /\ UNCHANGED <<consent, asking, result, repCode, holders, copier>>
       ELSE IF consent[Owner(c)] = "declined"
         THEN /\ Finish(c, "E8", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE IF Channel = "headless"
         THEN /\ Finish(c, "E7", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE IF Channel = "sub_agent"
         THEN /\ Finish(c, "E10", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE \* One question at a time in a process: another call of it waits for the answer.
            /\ \A d \in asking : Owner(d) # Owner(c)
            /\ asking' = asking \cup {c}
            /\ phase' = [phase EXCEPT ![c] = "asking"]
            /\ UNCHANGED <<consent, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<person, copyVer, dirty, sent, wantVer, seenVer, started, remote,
                   code, stopv, marks>>

\* "config" adds the repository's folder to `copy`, so every process counts it from now on.
AnswerYes(c) ==
    /\ phase[c] = "asking"
    /\ consent' = IF YesScope = "config"
                    THEN [o \in Owners |-> "yes"]
                    ELSE [consent EXCEPT ![Owner(c)] = "yes"]
    /\ asking' = asking \ {c}
    /\ Launch(c)
    /\ UNCHANGED <<person, copyVer, dirty, holders, copier, sent, wantVer, seenVer,
                   started, remote, code, stopv, result, repCode, marks>>

AnswerNo(c) ==
    /\ phase[c] = "asking"
    /\ consent' = [consent EXCEPT ![Owner(c)] = "declined"]
    /\ asking' = asking \ {c}
    /\ Finish(c, "E8", -1)
    /\ UNCHANGED <<person, copyVer, dirty, sent, wantVer, seenVer, started, remote,
                   code, stopv, marks>>

-----------------------------------------------------------------------------
\* A yes from anyone but the person: the auto reviewer, a parent, a permission grant,
\* full-access, or chat text. It never answers the question, so the call keeps asking.
\* Only the planted bug takes it as a yes.
NonPersonYes(c) ==
    /\ phase[c] = "asking"
    /\ IF Bug = "other_yes_counts"
         THEN /\ consent' = [consent EXCEPT ![Owner(c)] = "other_yes"]
              /\ asking' = asking \ {c}
              /\ Launch(c)
              /\ UNCHANGED <<person, copyVer, dirty, holders, copier, sent, wantVer,
                             seenVer, started, remote, code, stopv, result, repCode, marks>>
         ELSE UNCHANGED vars

-----------------------------------------------------------------------------
(* The program: the run lock and the copy.                                 *)

\* The sandbox copy holds the Mac's version and nothing else: the call shares the lock
\* and sends its exec at once.
ShareLock(c) ==
    LET b == Box(c) IN
    /\ phase[c] = "lock"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ copyVer[b] = macVer
    /\ ~dirty[b]
    /\ copier[b] = "none"
    /\ holders' = [holders EXCEPT ![b] = @ \cup {c}]
    /\ wantVer' = [wantVer EXCEPT ![c] = copyVer[b]]
    /\ sent' = [sent EXCEPT ![c] = TRUE]
    /\ phase' = [phase EXCEPT ![c] = "exec"]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, copier, seenVer, started,
                   remote, code, stopv, prog, result, repCode, marks>>

\* The copy is behind or changed: the call needs the lock alone, and no command of the box
\* may still run in the sandbox (the helper checks its run groups). A copy with changes
\* the Mac does not have blocks the run: exit 125, with the files and the pull hint.
TakeLockToCopy(c) ==
    LET b == Box(c) IN
    /\ phase[c] = "lock"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ copyVer[b] # macVer \/ dirty[b]
    /\ copier[b] = "none"
    /\ holders[b] = {} \/ Bug = "copy_during_run"
    /\ IF dirty[b] /\ Bug # "no_dirty_check"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED copier
       ELSE IF (\E d \in InBox(b) : remote[d] = "running") /\ Bug # "copy_during_run"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED copier
       ELSE /\ copier' = [copier EXCEPT ![b] = c]
            /\ phase' = [phase EXCEPT ![c] = "copying"]
            /\ UNCHANGED <<holders, result, repCode, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopv, marks>>

\* The copy lands, and the call keeps the lock shared and sends its exec.
Copy(c) ==
    LET b == Box(c) IN
    /\ phase[c] = "copying"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ RemoteGuard => \A d \in InBox(b) : remote[d] # "running"
    /\ copyVer' = [copyVer EXCEPT ![b] = macVer]
    /\ dirty' = [dirty EXCEPT ![b] = FALSE]
    /\ lostSandbox' = (lostSandbox \/ dirty[b])
    /\ copiedEarly' = (copiedEarly \/ ~Granted(Owner(c)))
    /\ treeMoved' = (treeMoved \/ \E d \in InBox(b) : remote[d] = "running")
    /\ copier' = [copier EXCEPT ![b] = "none"]
    /\ holders' = [holders EXCEPT ![b] = @ \cup {c}]
    /\ wantVer' = [wantVer EXCEPT ![c] = macVer]
    /\ sent' = [sent EXCEPT ![c] = TRUE]
    /\ phase' = [phase EXCEPT ![c] = "exec"]
    /\ UNCHANGED <<consent, asking, person, seenVer, started, remote, code, stopv,
                   prog, result, repCode>>

\* The copy fails part way: the command never ran, and the copy is unknown, so the next
\* run copies again. A broken copy is not the sandbox's own work.
CopyFails(c) ==
    LET b == Box(c) IN
    /\ Faults
    /\ phase[c] = "copying"
    /\ prog[c] = "live"
    /\ copyVer' = [copyVer EXCEPT ![b] = -1]
    /\ Finish(c, "125", -1)
    /\ UNCHANGED <<consent, asking, person, dirty, sent, wantVer, seenVer, started,
                   remote, code, stopv, marks>>

-----------------------------------------------------------------------------
(* The program: one `vercel sandbox exec` per run.                         *)

\* The helper starts the command, unless the cancel mark is there. It can do so while the
\* request is out, even after the program is gone.
Start(c) ==
    /\ sent[c]
    /\ remote[c] = "none"
    /\ ~cancelled[c]
    /\ RemoteGuard => copier[Box(c)] = "none" /\ copyVer[Box(c)] = wantVer[c]
    /\ remote' = [remote EXCEPT ![c] = "running"]
    /\ seenVer' = [seenVer EXCEPT ![c] = copyVer[Box(c)]]
    /\ IF prog[c] = "live" /\ phase[c] = "exec"
         THEN /\ started' = [started EXCEPT ![c] = TRUE]
              /\ phase' = [phase EXCEPT ![c] = "running"]
         ELSE UNCHANGED <<started, phase>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, holders, copier, sent,
                   wantVer, code, stopv, prog, result, repCode, marks>>

\* The copy moved since the run's lock step: the helper does not start the command, and a
\* live program exits 125 (did not run).
StaleStart(c) ==
    /\ RemoteGuard
    /\ sent[c]
    /\ remote[c] = "none"
    /\ ~cancelled[c]
    /\ copier[Box(c)] = "none"
    /\ copyVer[Box(c)] # wantVer[c]
    /\ sent' = [sent EXCEPT ![c] = FALSE]
    /\ IF prog[c] = "live" /\ phase[c] = "exec"
         THEN Finish(c, "125", -1)
         ELSE UNCHANGED <<phase, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, wantVer, seenVer, started,
                   remote, code, stopv, marks>>

\* The CLI refuses before the command starts: exit 1, an `Error:` line, and no marker.
CliFails(c) ==
    /\ Faults
    /\ phase[c] = "exec"
    /\ remote[c] = "none"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ sent' = [sent EXCEPT ![c] = FALSE]
    /\ IF Bug = "cli_code" THEN Finish(c, "ran", 1) ELSE Finish(c, "125", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, wantVer, seenVer, started,
                   remote, code, stopv, marks>>

\* The command ends in the sandbox, maybe after changing files of the copy.
CommandEnds(c) ==
    /\ remote[c] = "running"
    /\ \E rc \in {0, 1}, wrote \in BOOLEAN :
         /\ code' = [code EXCEPT ![c] = rc]
         /\ dirty' = [dirty EXCEPT ![Box(c)] = @ \/ wrote]
    /\ remote' = [remote EXCEPT ![c] = "exited"]
    /\ UNCHANGED <<consent, asking, person, copyVer, holders, copier, phase, sent,
                   wantVer, seenVer, started, stopv, prog, result, repCode, marks>>

\* The exit marker arrives, and the program exits with the command's own code.
Report(c) ==
    /\ phase[c] = "running"
    /\ prog[c] = "live"
    /\ remote[c] = "exited"
    /\ killWait[c] = -1
    /\ Finish(c, "ran", code[c])
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopv, marks>>

\* The stream ends after the start marker and before the exit marker. The program cannot
\* tell whether the command still runs, so it kills the run's group before it lets go of
\* the lock, and then reports 255.
StreamLost(c) ==
    /\ Faults
    /\ phase[c] = "running"
    /\ prog[c] = "live"
    /\ killWait[c] = -1
    /\ ~stopReq[c]
    /\ IF Bug = "lost_as_125"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED killWait
       ELSE /\ phase' = [phase EXCEPT ![c] = "cleanup"]
            /\ killWait' = [killWait EXCEPT ![c] = 0]
            /\ UNCHANGED <<holders, copier, prog, result, repCode>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopReq, term, cancelled, marks>>

-----------------------------------------------------------------------------
(* Stop: fx sends SIGTERM to the program, and SIGKILL when Grace ends.     *)

Stop(c) ==
    /\ phase[c] \in {"lock", "copying", "exec", "running"}
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ stopReq' = [stopReq EXCEPT ![c] = TRUE]
    /\ term' = [term EXCEPT ![c] = 0]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, holders, copier, phase,
                   sent, wantVer, seenVer, started, remote, code, killWait, cancelled,
                   prog, result, repCode, marks>>

\* No exec is out yet: nothing can run, so the program exits 143 at once. A copy cut short
\* leaves the copy unknown, and the next run copies again.
StopBeforeExec(c) ==
    LET b == Box(c) IN
    /\ stopReq[c]
    /\ prog[c] = "live"
    /\ phase[c] \in {"lock", "copying"}
    /\ copyVer' = [copyVer EXCEPT ![b] = IF phase[c] = "copying" THEN -1 ELSE @]
    /\ Finish(c, "143", -1)
    /\ UNCHANGED <<consent, asking, person, dirty, sent, wantVer, seenVer, started,
                   remote, code, stopv, marks>>

\* The exec is out: the program sends its kill, which leaves the cancel mark and kills the
\* group. "signal_only_stop" only ends the program's CLI, and "no_cancel_mark" does so
\* while the start marker has not come.
StopAfterExec(c) ==
    /\ stopReq[c]
    /\ prog[c] = "live"
    /\ phase[c] \in {"exec", "running"}
    /\ killWait[c] = -1
    /\ IF Bug = "signal_only_stop" \/ (Bug = "no_cancel_mark" /\ ~started[c])
         THEN /\ Finish(c, "143", -1)
              /\ UNCHANGED killWait
         ELSE /\ killWait' = [killWait EXCEPT ![c] = 0]
              /\ phase' = [phase EXCEPT ![c] = "cleanup"]
              /\ UNCHANGED <<holders, copier, prog, result, repCode>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopReq, term, cancelled, marks>>

\* The kill lands: the cancel mark is in place, and the run's group is gone.
KillLands(c) ==
    /\ killWait[c] = KillTicks
    /\ cancelled' = [cancelled EXCEPT ![c] = TRUE]
    /\ remote' = [remote EXCEPT ![c] = IF @ = "running" THEN "killed" ELSE @]
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ IF prog[c] = "live"
         THEN Finish(c, IF stopReq[c] THEN "143" ELSE "255", -1)
         ELSE UNCHANGED <<phase, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, code, stopReq, term, marks>>

\* The kill cannot be sent (the sandbox cannot be reached): the program says the command
\* may still run in the sandbox (255).
KillFails(c) ==
    /\ Faults
    /\ killWait[c] \in 0..KillTicks
    /\ prog[c] = "live"
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ Finish(c, "255", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopReq, term, cancelled, marks>>

\* Grace is over: fx kills the program and its kill in flight, and reports a forced stop.
SigKill(c) ==
    /\ term[c] = Grace
    /\ prog[c] = "live"
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ Finish(c, "forced", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, sent, wantVer, seenVer,
                   started, remote, code, stopReq, term, cancelled, marks>>

\* The program reacts to SIGTERM within the tick it arrives in.
Reacting(c) == stopReq[c] /\ prog[c] = "live" /\ killWait[c] = -1
               /\ phase[c] \in {"lock", "copying", "exec", "running"}

Tick ==
    /\ \E c \in Calls : (term[c] \in 0..(Grace - 1) /\ prog[c] = "live") \/ killWait[c] \in 0..(KillTicks - 1)
    /\ \A c \in Calls : ~(term[c] = Grace /\ prog[c] = "live")
    /\ \A c \in Calls : killWait[c] # KillTicks
    /\ \A c \in Calls : ~Reacting(c)
    /\ term' = [c \in Calls |-> IF term[c] \in 0..(Grace - 1) /\ prog[c] = "live" THEN term[c] + 1 ELSE term[c]]
    /\ killWait' = [c \in Calls |-> IF killWait[c] \in 0..(KillTicks - 1) THEN killWait[c] + 1 ELSE killWait[c]]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, holders, copier, phase,
                   sent, wantVer, seenVer, started, remote, code, stopReq, cancelled,
                   prog, result, repCode, marks>>

-----------------------------------------------------------------------------
(* The person: Mac edits, and a pull of the sandbox copy's changes.        *)

Edit ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ macVer' = macVer + 1
    /\ UNCHANGED <<consent, asking, copyVer, dirty, holders, copier, phase, sent,
                   wantVer, seenVer, started, remote, code, stopv, prog, result,
                   repCode, marks>>

\* `fx sandbox pull` takes the run lock alone, applies the copy's changes to the Mac, and
\* records that the copy and the Mac hold the same version.
Pull(b) ==
    /\ dirty[b]
    /\ holders[b] = {}
    /\ copier[b] = "none"
    /\ \A d \in InBox(b) : remote[d] # "running"
    /\ macVer' = macVer + 1
    /\ copyVer' = [copyVer EXCEPT ![b] = macVer + 1]
    /\ dirty' = [dirty EXCEPT ![b] = FALSE]
    /\ UNCHANGED <<consent, asking, edits, holders, copier, phase, sent, wantVer,
                   seenVer, started, remote, code, stopv, prog, result, repCode, marks>>

AllDone == \A c \in Calls : phase[c] = "done" /\ remote[c] # "running"

Next ==
    \/ \E c \in Calls :
        \/ Place(c) \/ CheckConsent(c) \/ AnswerYes(c) \/ AnswerNo(c) \/ NonPersonYes(c)
        \/ ShareLock(c) \/ TakeLockToCopy(c) \/ Copy(c) \/ CopyFails(c)
        \/ Start(c) \/ StaleStart(c) \/ CliFails(c) \/ CommandEnds(c) \/ Report(c) \/ StreamLost(c)
        \/ Stop(c) \/ StopBeforeExec(c) \/ StopAfterExec(c) \/ KillLands(c)
        \/ KillFails(c) \/ SigKill(c)
    \/ Tick
    \/ Edit
    \/ \E b \in Boxes : Pull(b)
    \/ (AllDone /\ UNCHANGED vars)

\* The program's steps and the person's answer are fair. Edits, pulls, stops, and faults
\* need not happen.
Fairness ==
    /\ \A c \in Calls :
        /\ WF_vars(Place(c)) /\ WF_vars(CheckConsent(c)) /\ WF_vars(AnswerYes(c))
        /\ WF_vars(ShareLock(c)) /\ WF_vars(TakeLockToCopy(c)) /\ WF_vars(Copy(c))
        /\ WF_vars(Start(c)) /\ WF_vars(StaleStart(c)) /\ WF_vars(CommandEnds(c)) /\ WF_vars(Report(c))
        /\ WF_vars(StopBeforeExec(c)) /\ WF_vars(StopAfterExec(c))
        /\ WF_vars(KillLands(c)) /\ WF_vars(SigKill(c))
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Rules.                                                                  *)

TypeOK ==
    /\ consent \in [Owners -> {"none", "yes", "declined", "other_yes"}]
    /\ asking \subseteq Calls
    /\ phase \in [Calls -> Phases]
    /\ result \in [Calls -> Results]
    /\ remote \in [Calls -> {"none", "running", "exited", "killed"}]
    /\ holders \in [Boxes -> SUBSET Calls]

\* Nothing of the repository leaves the Mac before the person allowed it, in the profile
\* config or with a yes. A file in the repository is not the person.
NoCopyWithoutConsent == ~copiedEarly

\* Only the person's answer sets a yes. Every other source leaves the question open.
PersonOnlyYes == \A o \in Owners : consent[o] # "other_yes"

\* A run that cannot ask never asks: a headless run gets E7, a sub-agent E10.
NoQuestionWithoutChannel == Channel # "tui" => asking = {}

\* A repository the profile config covers is never asked about ("no going back and forth").
NoQuestionWhenCovered == CopyConfig = "covers" => asking = {}

\* A repository the profile config covers runs everywhere, headless and in sub-agents too.
CoveredNeverRefused ==
    CopyConfig = "covers" => \A c \in Calls : result[c] \notin {"E7", "E8", "E10"}

\* What fx reports is true: 125 only when the command never ran and never will, a code
\* only when the command gave it, 143 only for a stop, and 255 only once the call reached
\* its exec (its lock step set wantVer), so the command may have run.
ExitTruth ==
    \A c \in Calls :
        /\ result[c] = "125" => remote[c] = "none" /\ ~sent[c]
        /\ result[c] = "ran" => remote[c] = "exited" /\ repCode[c] = code[c]
        /\ result[c] = "143" => stopReq[c]
        /\ result[c] = "255" => wantVer[c] >= 0

\* Once fx says a call stopped or did not run, its command does not run in the sandbox.
NoOrphanAfterStop ==
    \A c \in Calls : result[c] \in {"143", "forced", "125"} => remote[c] # "running"

\* A command sees the tree its own lock step found or put there.
SeesOwnTree == \A c \in Calls : started[c] => seenVer[c] = wantVer[c]

\* No copy moves the sandbox copy while a command runs in it.
TreeStableDuringRun == ~treeMoved

\* A copy never throws away sandbox changes the person has not pulled.
NoSandboxWorkLost == ~lostSandbox

\* Witnesses: each must be violated, which shows the path can happen.
NoRunWithoutQuestionHeadless == Channel = "headless" => \A c \in Calls : result[c] # "ran"
NeverBlocked == \A c \in Calls : result[c] # "125"

\* Every call ends.
EventuallyEnds == \A c \in Calls : <>(phase[c] = "done")

=============================================================================
