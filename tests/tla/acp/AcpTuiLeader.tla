------------------------------ MODULE AcpTuiLeader ------------------------------
(***************************************************************************)
(* Not landed: this is the design of S14a. No TUI serves a socket yet, so    *)
(* the drivers that run the real TUI wait for the code and run behind a      *)
(* flag until it lands.                                                    *)
(* The TUI as a session leader (S14a). A process that holds a session's    *)
(* lock is either an fx acp process (Procs \ Tui) or the interactive TUI   *)
(* (Tui). Both write the same leader record, folder and socket, so another  *)
(* process can find the holder, load the session, and follow its turn.     *)
(*                                                                         *)
(* This is a sibling of AcpLeader.tla, not an extension of it. AcpLeader   *)
(* is the fx acp model that its Today config and its driver trace (which   *)
(* runs the real fx acp) check, and its verdicts must not move. Here a     *)
(* holder also owns a socket folder that a crash leaves behind, a TUI      *)
(* holder runs a turn that other connections follow, and the lock may be   *)
(* refused a TUI that has not listened. The lock, record, and reader rules  *)
(* are copied from AcpLeader with those changes. The joiner rules are not:  *)
(* they are AcpJoin's, reached through the instance J below.                *)
(*                                                                         *)
(* Rules, each a named property:                                            *)
(* - ListenFirst: a holder has listened, or its socket failed, before it    *)
(*   holds the lock. A TUI opens its first session only after its socket    *)
(*   listens, and a record is written only after that (Record needs          *)
(*   listening).                                                              *)
(* - NormalExitClears: a process that ends normally has cleared its record   *)
(*   and let go of the lock (the TUI's close clears its record before it      *)
(*   unlocks). A killed process keeps its record, which is the next rule's.   *)
(* - DeadFolderTakenOver: after a crash the record names the dead process.   *)
(*   The next holder removes that folder before it writes its own record,    *)
(*   whether it is an fx acp or a TUI (takeover.zig).                         *)
(* - LiveFolderKept: a takeover never removes the folder of a live,           *)
(*   listening process.                                                      *)
(* - LoadSeesAll, ResumeSeesLive, AnswerFirst, ClosedGetsNothing, CopyBounded, *)
(*   DropIsNoted: a connection that joins a TUI-led session gets the saved    *)
(*   turns, the running copy, a notice if the copy dropped an update, and     *)
(*   the answer, then each live update once and in order (AcpJoin).          *)
(* - OwnKind: the TUI's sink keeps and sends each update in both versions,    *)
(*   so the reader gets the one its own initialize takes (G1).               *)
(* - HeldWhileRunning: a running command's held bytes wait for its next      *)
(*   chunk, so no client gets a character cut (G6).                          *)
(*                                                                         *)
(* The reader is one connection on the leader socket. It joins only a TUI  *)
(* holder that still lists the session. A TUI releases the lock only when   *)
(* its turn has ended and no joiner is attached: a TUI that quits while a   *)
(* follower is attached is S14d and is not modelled here. A holder's crash   *)
(* ends its turn as interrupted and closes the joined connection. The next   *)
(* holder repairs nothing here, since AcpTakeover models that.               *)
(*                                                                         *)
(* Planted bugs (Planted, the knob in the config): tui-lock-before-listen    *)
(* (ListenFirst), tui-exit-holding (NormalExitClears), takeover-skipped      *)
(* (DeadFolderTakenOver), takeover-own-folder (LiveFolderKept), and          *)
(* joiner-dup and copy-outside-lock (LoadSeesAll), release-before-commit      *)
(* (CopyHoldsUntilCommit), release-outside-hold (CommitAndReleaseTogether).   *)
(* The TUI's turn sink (src/core/app/tui_messages.zig): delivery-skips-copy   *)
(* (DropIsNoted) sends an update to the owner and the joiners but not into    *)
(* the copy; copy-one-kind (OwnKind) keeps and sends only the version the      *)
(* TUI's own shadow client takes; prompt-not-in-copy (LoadSeesAll) leaves the  *)
(* turn's prompt out of the copy; command-not-held (HeldWhileRunning) sends a  *)
(* running command's held bytes cut, as if the command had ended (CmdCut).     *)
(* Witness-* configs use the                                                    *)
(* witness invariants, which must be violated, so the model is not vacuous.  *)
(*                                                                         *)
(* Tui = {} is fx acp alone (AcpTuiLeader-acp-only.cfg). Records = FALSE is  *)
(* a TUI that writes no record today (AcpTuiLeaderToday.cfg).                *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    Procs,      \* the processes that may run; each runs once
    Tui,        \* the processes that are the interactive TUI, a subset of Procs
    Records,    \* TRUE: the holder records its socket in the lock file; FALSE: not
    Planted,    \* the planted bug, or "none"
    MaxTurns,   \* the TUI's turns, one after another
    MaxSends,   \* the updates a turn sends before it ends
    Limit,      \* the running copy's capacity, in updates
    TuiJoin     \* TRUE: the TUI takes a second connection's load; FALSE: it refuses it as busy

None == "no process"
Reader == "reader"

VARIABLES
    started,    \* the process has started
    alive,      \* the process has not exited or been killed
    listening,  \* the process's leader socket listens
    failed,     \* the process's leader socket could not start
    locked,     \* ghost: the process has taken a session lock, once
    holder,     \* the process that holds the session's lock, or None
    record,     \* the process the lock file names, or None
    leads,      \* the process lists the session
    killed,     \* ghost: the process was killed, not ended normally
    folder,     \* the process's socket folder exists on disk
    fstep,      \* the reader's step
    ftarget,    \* the process the lock file named when the reader read it
    fconn,      \* the process the reader connected to
    foundOk,    \* ghost: a found answer came from the lock's holder
    staleOk,    \* ghost: a stale socket belonged to a dead process
    turn, phase, sent, runItems, copy, dropped, log, owner, joiner, got,
    mark, skip, closedLen, early, changed,   \* AcpJoin's variables, unchanged in meaning
    fifo, pend, replay, holdWrote,           \* AcpJoin's outbox variables, unused while Outbox is FALSE
    ver,                                     \* AcpJoin's per-joiner versions; the reader lists no extension (OwnKind)
    broken      \* ghost: a running command's held bytes went out cut

\* The joiner rules are AcpJoin's, for the one reader connection. Its turns,
\* joiner, and running copy are the TUI holder's. The reader's initialize lists no
\* extension. The planted copy-one-kind gives every member the version of the TUI's
\* own shadow client, which lists every extension that changes only what a client is
\* shown: AcpJoin's Pick then gives the reader that version, as if it listed them.
J == INSTANCE AcpJoin WITH Joiners <- {Reader}, MaxTurns <- MaxTurns,
                          MaxSends <- MaxSends, Limit <- Limit, Rules <- TuiJoin, JoinPlanted <- "none",
                          Outbox <- FALSE, Cap <- 0,
                          Listing <- IF Planted = "copy-one-kind" THEN {Reader} ELSE {}

outboxVars == <<fifo, pend, replay, holdWrote, ver>>
leaderVars == <<started, alive, listening, failed, locked, holder, record, leads, killed, folder>>
readerVars == <<fstep, ftarget, fconn, foundOk, staleOk>>
joinVars == <<turn, phase, sent, runItems, copy, dropped, log, owner, joiner, got,
              mark, skip, closedLen, early, changed, outboxVars>>
tuiVars == <<broken>>
turnVars == <<joinVars, tuiVars>>
vars == <<leaderVars, readerVars, turnVars>>

\* The TUI's session is free for release: its turn has ended, and no joiner
\* is attached. A TUI that is not free keeps the session listed.
TuiFree == phase = "idle" /\ joiner[Reader] \in {"out", "closed"}

\* The record names no dead process whose folder is still on disk. The next
\* holder removes that folder before it records or lets go of the lock.
Settled == IF record \in Procs THEN ~folder[record] ELSE TRUE

Init ==
    /\ started = [p \in Procs |-> FALSE]
    /\ alive = [p \in Procs |-> FALSE]
    /\ listening = [p \in Procs |-> FALSE]
    /\ failed = [p \in Procs |-> FALSE]
    /\ locked = [p \in Procs |-> FALSE]
    /\ holder = None
    /\ record = None
    /\ leads = [p \in Procs |-> FALSE]
    /\ killed = [p \in Procs |-> FALSE]
    /\ folder = [p \in Procs |-> FALSE]
    /\ fstep = "idle"
    /\ ftarget = None
    /\ fconn = None
    /\ foundOk = FALSE
    /\ staleOk = FALSE
    /\ J!Init
    /\ broken = FALSE

\* A process starts.
Start(p) ==
    /\ ~started[p]
    /\ started' = [started EXCEPT ![p] = TRUE]
    /\ alive' = [alive EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<listening, failed, locked, holder, record, leads, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* A started process listens on its leader socket, and creates its folder.
Listen(p) ==
    /\ alive[p] /\ ~listening[p] /\ ~failed[p]
    /\ listening' = [listening EXCEPT ![p] = TRUE]
    /\ folder' = [folder EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<started, alive, failed, locked, holder, record, leads, killed>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The socket cannot start, so the process runs without one. It fails only
\* before it holds the lock (startLeader runs before the reader loop).
Fail(p) ==
    /\ alive[p] /\ ~failed[p] /\ ~locked[p]
    /\ failed' = [failed EXCEPT ![p] = TRUE]
    /\ listening' = [listening EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<started, alive, locked, holder, record, leads, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* A process takes a free session lock once its socket listens or has failed.
\* The planted tui-lock-before-listen lets a TUI take it before it listens.
\* The old record stays until the takeover and the empty step run.
Lock(p) ==
    /\ alive[p] /\ holder = None
    /\ (listening[p] \/ failed[p] \/ (Planted = "tui-lock-before-listen" /\ p \in Tui))
    /\ holder' = p
    /\ locked' = [locked EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<started, alive, listening, failed, record, leads, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The holder removes the folder of the dead process its lock file names,
\* before it writes its own record (takeOverDeadLeader, which runs on winning the
\* lock). The planted takeover-own-folder also removes the holder's own folder.
Takeover(p) ==
    /\ Planted /= "takeover-skipped"
    /\ alive[p] /\ holder = p
    /\ record \in Procs /\ record /= p
    /\ ~alive[record] /\ folder[record]
    /\ folder' = IF Planted = "takeover-own-folder"
                 THEN [folder EXCEPT ![record] = FALSE, ![p] = FALSE]
                 ELSE [folder EXCEPT ![record] = FALSE]
    /\ UNCHANGED <<started, alive, listening, failed, locked, holder, record, leads, killed>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* A holder whose socket failed empties the record a dead holder left, once
\* the takeover has removed that holder's folder (setLockWon, then no record).
Empty(p) ==
    /\ alive[p] /\ holder = p /\ failed[p]
    /\ record \in Procs /\ record /= p /\ ~folder[record]
    /\ record' = None
    /\ UNCHANGED <<started, alive, listening, failed, locked, holder, leads, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The holder records its listening socket in the lock file and lists the
\* session. It may do so only when the record names no one, or names a process
\* whose folder the takeover has removed. The planted takeover-skipped skips the
\* takeover and records over the dead folder.
Record(p) ==
    /\ Records
    /\ alive[p] /\ holder = p /\ listening[p] /\ record /= p
    /\ (Settled \/ Planted = "takeover-skipped")
    /\ record' = p
    /\ leads' = [leads EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<started, alive, listening, failed, locked, holder, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The holder clears its record and stops listing the session. A TUI does this
\* only when the session is free (TuiFree).
Clear(p) ==
    /\ alive[p] /\ holder = p /\ record = p
    /\ TuiFree
    /\ record' = None
    /\ leads' = [leads EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<started, alive, listening, failed, locked, holder, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The holder unlocks once its record is clear and it lists nothing.
Unlock(p) ==
    /\ alive[p] /\ holder = p /\ record /= p /\ ~leads[p] /\ Settled
    /\ holder' = None
    /\ UNCHANGED <<started, alive, listening, failed, locked, record, leads, killed, folder>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* A normal exit: the process stops listening, removes its folder, and ends. It
\* ends after it has let go of the lock. The planted tui-exit-holding lets a TUI
\* end while it still holds the lock, with its record still set.
Exit(p) ==
    /\ alive[p]
    /\ (holder /= p \/ (Planted = "tui-exit-holding" /\ p \in Tui /\ phase = "idle"))
    /\ alive' = [alive EXCEPT ![p] = FALSE]
    /\ listening' = [listening EXCEPT ![p] = FALSE]
    /\ leads' = [leads EXCEPT ![p] = FALSE]
    /\ holder' = IF holder = p THEN None ELSE holder
    /\ folder' = [folder EXCEPT ![p] = FALSE]
    /\ UNCHANGED <<started, failed, locked, record, killed>>
    /\ UNCHANGED <<readerVars, turnVars>>

\* The holder's turn ends as interrupted: a crash leaves no turn to save.
DropTurn ==
    /\ phase' = "idle"
    /\ sent' = 0
    /\ runItems' = <<>>
    /\ copy' = <<>>
    /\ dropped' = FALSE
    /\ joiner' = [j \in {Reader} |-> "closed"]
    /\ closedLen' = [j \in {Reader} |-> Len(got[j])]
    /\ UNCHANGED <<turn, log, owner, got, mark, skip, early, changed, outboxVars, tuiVars>>

\* The process is killed: it ends at once, its record and folder stay on disk,
\* and it releases the lock. A TUI holder's turn stops, and its joiner is closed.
Crash(p) ==
    /\ alive[p]
    /\ alive' = [alive EXCEPT ![p] = FALSE]
    /\ listening' = [listening EXCEPT ![p] = FALSE]
    /\ leads' = [leads EXCEPT ![p] = FALSE]
    /\ killed' = [killed EXCEPT ![p] = TRUE]
    /\ holder' = IF holder = p THEN None ELSE holder
    /\ UNCHANGED <<started, failed, locked, record, folder>>
    /\ UNCHANGED readerVars
    /\ IF holder = p THEN DropTurn ELSE UNCHANGED turnVars

\* The reader reads the lock file: it names a process, or nothing.
Read ==
    /\ fstep = "idle"
    /\ ftarget' = record
    /\ fstep' = IF record = None THEN "none" ELSE "read"
    /\ UNCHANGED <<fconn, foundOk, staleOk>>
    /\ UNCHANGED leaderVars
    /\ UNCHANGED turnVars

\* The reader connects to the socket the lock file named. A socket that
\* answers reaches its process; otherwise the socket is stale.
Connect ==
    /\ fstep = "read"
    /\ IF listening[ftarget]
       THEN /\ fstep' = "connected"
            /\ fconn' = ftarget
            /\ UNCHANGED staleOk
       ELSE /\ fstep' = "stale"
            /\ staleOk' = ~alive[ftarget]
            /\ UNCHANGED fconn
    /\ UNCHANGED <<ftarget, foundOk>>
    /\ UNCHANGED leaderVars
    /\ UNCHANGED turnVars

\* The reader asks the process it reached whether it lists the session.
Ask ==
    /\ fstep = "connected"
    /\ IF leads[fconn]
       THEN /\ fstep' = "found"
            /\ foundOk' = (holder = fconn)
       ELSE /\ fstep' = "notleader"
            /\ UNCHANGED foundOk
    /\ UNCHANGED <<ftarget, fconn, staleOk>>
    /\ UNCHANGED leaderVars
    /\ UNCHANGED turnVars

\* The reader starts again after any end state.
Again ==
    /\ fstep \in {"none", "stale", "found", "notleader"}
    /\ fstep' = "idle"
    /\ UNCHANGED <<ftarget, fconn, foundOk, staleOk>>
    /\ UNCHANGED leaderVars
    /\ UNCHANGED turnVars

\* A joiner lists itself on a TUI-led session that it found, with AcpJoin's first
\* step: a load writes the replay and lists the joiner, a resume only lists it.
JoinListLoad ==
    /\ fstep = "found" /\ foundOk /\ leads[fconn] /\ fconn \in Tui
    /\ J!LoadList(Reader)
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

JoinListResume ==
    /\ fstep = "found" /\ foundOk /\ leads[fconn] /\ fconn \in Tui
    /\ J!ResumeList(Reader)
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* The listed joiner's answer, with AcpJoin's second step. The turn's updates wait
\* for it (AcpJoin's Joining).
JoinAnswer ==
    /\ (J!AnswerLoad(Reader) \/ J!AnswerResume(Reader))
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* The joined connection closes the session, with AcpJoin's Close.
JoinClose ==
    /\ J!Close(Reader)
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* The planted joiner-dup replays the running copy twice in a load.
MutJoinLoad ==
    /\ Planted = "joiner-dup"
    /\ fstep = "found" /\ foundOk /\ leads[fconn] /\ fconn \in Tui
    /\ joiner[Reader] = "out"
    /\ joiner' = [joiner EXCEPT ![Reader] = "loaded"]
    /\ got' = [got EXCEPT ![Reader] = log \o copy \o copy \o (IF dropped THEN <<J!Note>> ELSE <<>>) \o <<J!Ans>>]
    /\ mark' = [mark EXCEPT ![Reader] = Len(owner)]
    /\ skip' = [skip EXCEPT ![Reader] = J!SkipAtJoin]
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>
    /\ UNCHANGED <<turn, phase, sent, runItems, copy, dropped, log, owner, closedLen, early, changed, outboxVars>>

\* A turn runs only while a TUI holds the session and its socket listens.
HolderOpen == holder \in Tui /\ alive[holder] /\ listening[holder]

\* The two planted sinks that leave an update out of the running copy: delivery-skips-copy
\* every update, prompt-not-in-copy only the turn's prompt, its first update (the TUI's user
\* chunk, which the sink keeps with RunningCopy.addChunk). The owner and the joined connections
\* still get it (SendPastCopy).
SkipsCopy == Planted = "delivery-skips-copy" \/ (Planted = "prompt-not-in-copy" /\ sent = 0)

TurnStart == HolderOpen /\ J!Start /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>
\* The planted copy-outside-lock splits an update in two. The running copy takes it
\* first (CopyFirst), and the owner and the joined connections get it under the
\* audience lock later (Deliver). A load between the two replays the update from the
\* copy before the owner has it, and the update then arrives live a second time.
\* Without the planted bug, Send does both at once.
TurnSend == HolderOpen /\ Planted /= "copy-outside-lock" /\ ~SkipsCopy /\ J!Send /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>
\* The commit and the copy's release run in one hold of the audience lock (prompt.zig:4468-4482,
\* "the copy goes in this same hold"), so a turn is saved only while no join holds that lock.
\* The two planted orders split the save and run it outside the hold (SplitSave, below).
TurnSave ==
    /\ HolderOpen /\ Planted \notin {"release-before-commit", "release-outside-hold"}
    /\ Len(runItems) = sent /\ ~J!Blocked
    /\ J!Save /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

CopyFirst ==
    /\ HolderOpen /\ Planted = "copy-outside-lock"
    /\ phase = "running" /\ sent < MaxSends /\ Len(runItems) = sent
    /\ runItems' = Append(runItems, J!SendItem)
    /\ copy' = IF J!Keeps THEN Append(copy, J!SendItem) ELSE copy
    /\ dropped' = (dropped \/ ~J!Keeps)
    /\ UNCHANGED <<turn, phase, sent, log, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

Deliver ==
    /\ HolderOpen /\ Planted = "copy-outside-lock"
    /\ phase = "running" /\ Len(runItems) = sent + 1 /\ ~J!Blocked
    /\ sent' = sent + 1
    /\ owner' = Append(owner, J!SendItem)
    /\ got' = [j \in {Reader} |-> IF J!Hears(j) THEN Append(got[j], J!SendItem) ELSE got[j]]
    /\ early' = [j \in {Reader} |-> early[j] \/ (joiner[j] \in {"listed", "resuming"} /\ J!Hears(j))]
    /\ UNCHANGED <<turn, phase, runItems, copy, dropped, log, joiner, mark, skip, closedLen, changed, outboxVars>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>
\* An update that a planted sink sends to the owner and the joined connections but not into the
\* running copy, with no drop marked: a load during the turn misses it, and no notice says so.
SendPastCopy ==
    /\ HolderOpen /\ SkipsCopy
    /\ phase = "running" /\ sent < MaxSends /\ ~J!Blocked
    /\ sent' = sent + 1
    /\ runItems' = Append(runItems, J!SendItem)
    /\ owner' = Append(owner, J!SendItem)
    /\ J!Deliver(J!SendItem)
    /\ UNCHANGED <<turn, phase, copy, dropped, log, mark, skip, closedLen, changed>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* A turn's updates before its last stand for its command's output while the command runs.
\* Each ends inside a character, whose bytes the sink holds back until the next chunk completes
\* it (turn_updates.zig sendCommandOutput). At the call card's update while the command still
\* runs (a yield), the sink asks whether it runs (TurnUpdates.command_running, from the TUI's
\* managed executions) and keeps the held bytes (finishCommandOutput). The planted
\* command-not-held answers that no command runs, so such an update goes out with its held
\* bytes cut. Without the plant nothing sets broken, so the rules config gains no state.
CmdCut ==
    /\ HolderOpen /\ Planted = "command-not-held"
    /\ sent + 1 < MaxSends
    /\ J!Send
    /\ broken' = TRUE
    /\ UNCHANGED <<leaderVars, readerVars>>

TurnSendTail == HolderOpen /\ J!SendTail /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>
TurnRelease == HolderOpen /\ J!Release /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* The two planted save orders, each run outside the audience hold. Both split the save
\* into its commit and its release, so a join can read between the two steps.
SplitSave == {"release-before-commit", "release-outside-hold"}

\* Planted release-before-commit: the copy is freed while the turn is still running and
\* not yet in the log, so a joiner reads neither. CopyHoldsUntilCommit must be violated.
ReleaseEarly ==
    /\ HolderOpen /\ Planted = "release-before-commit"
    /\ phase = "running" /\ copy /= <<>>
    /\ copy' = <<>> /\ dropped' = FALSE
    /\ UNCHANGED <<turn, phase, sent, runItems, log, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* The commit of a split save: the log takes the turn; the copy keeps it until its release.
TurnCommit ==
    /\ HolderOpen /\ Planted \in SplitSave
    /\ phase = "running" /\ Len(runItems) = sent
    /\ phase' = "saved" /\ log' = log \o runItems
    /\ UNCHANGED <<turn, sent, runItems, copy, dropped, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

\* Planted release-outside-hold: the copy is freed after the commit, outside the audience
\* hold, so a join in between reads the turn from the log and from the copy. CommitAndReleaseTogether
\* must be violated.
LateRelease ==
    /\ HolderOpen /\ Planted = "release-outside-hold"
    /\ phase = "saved" /\ copy /= <<>>
    /\ copy' = <<>> /\ dropped' = FALSE
    /\ UNCHANGED <<turn, phase, sent, runItems, log, owner, joiner, got, mark, skip, closedLen, early, changed, outboxVars>>
    /\ UNCHANGED <<leaderVars, readerVars, tuiVars>>

Next ==
    \/ \E p \in Procs :
        \/ Start(p) \/ Listen(p) \/ Fail(p) \/ Lock(p) \/ Takeover(p)
        \/ Empty(p) \/ Record(p) \/ Clear(p) \/ Unlock(p) \/ Exit(p) \/ Crash(p)
    \/ Read \/ Connect \/ Ask \/ Again
    \/ JoinListLoad \/ JoinListResume \/ JoinAnswer \/ JoinClose \/ MutJoinLoad
    \/ TurnStart \/ TurnSend \/ TurnSave \/ TurnSendTail \/ TurnRelease
    \/ CopyFirst \/ Deliver
    \/ ReleaseEarly \/ TurnCommit \/ LateRelease
    \/ SendPastCopy \/ CmdCut

\* Weak fairness: a holder that can record its socket does so, and a holder that
\* can remove a dead folder does so.
Spec == Init /\ [][Next]_vars
    /\ \A p \in Procs : WF_vars(Record(p)) /\ WF_vars(Takeover(p))

-----------------------------------------------------------------------------
\* Forbids a variable outside its type.
TypeOK ==
    /\ started \in [Procs -> BOOLEAN] /\ alive \in [Procs -> BOOLEAN]
    /\ listening \in [Procs -> BOOLEAN] /\ failed \in [Procs -> BOOLEAN]
    /\ locked \in [Procs -> BOOLEAN] /\ leads \in [Procs -> BOOLEAN]
    /\ killed \in [Procs -> BOOLEAN] /\ folder \in [Procs -> BOOLEAN]
    /\ holder \in Procs \cup {None} /\ record \in Procs \cup {None}
    /\ fstep \in {"idle", "read", "none", "connected", "stale", "found", "notleader"}
    /\ ftarget \in Procs \cup {None} /\ fconn \in Procs \cup {None}
    /\ foundOk \in BOOLEAN /\ staleOk \in BOOLEAN
    /\ J!TypeOK
    /\ broken \in BOOLEAN

\* Forbids listing a session whose lock the process does not hold.
LeadsImpliesHolds == \A p \in Procs : leads[p] => holder = p

\* Forbids a lock file that names a live process which does not hold the
\* lock or does not listen.
RecordNamesHolder ==
    \A p \in Procs : (record = p /\ alive[p]) => (holder = p /\ listening[p])

\* A holder has listened, or its socket failed, before it holds the lock.
\* This is the TUI rule that the socket listens before the first session opens.
ListenFirst == \A p \in Procs : holder = p => (listening[p] \/ failed[p])

\* A process that ended normally has no record that names it.
NormalExitClears ==
    \A p \in Procs : (started[p] /\ ~alive[p] /\ ~killed[p]) => record /= p

\* A live, listening process has its folder: no takeover removes it.
LiveFolderKept ==
    \A p \in Procs : (alive[p] /\ listening[p]) => folder[p]

\* Liveness form: once a live holder finds the record naming a dead process whose
\* folder is on disk, that folder goes, unless the holder dies first (a dead holder
\* takes nothing over). The record is not in the right-hand side, so a holder that
\* records over the dead folder, as the planted takeover-skipped does, still fails.
DeadFolderTakenOver ==
    \A p, q \in Procs :
        (holder = p /\ alive[p] /\ record = q /\ q /= p /\ ~alive[q] /\ folder[q])
            ~> (~folder[q] \/ ~alive[p])

\* The reader's connection is to the process its lock file named.
ReachedTarget ==
    fstep \in {"connected", "found", "notleader"} => fconn = ftarget

\* Forbids a found answer from a process that does not hold the session's lock.
FoundIsHolder == fstep = "found" => foundOk

\* Forbids calling a socket stale while its process is alive.
StaleOnlyIfDead == fstep = "stale" => staleOk

\* A process that holds the lock lists the session only once it is recorded:
\* the record is written while it listens, or it lets go.
RecordFollowsLock ==
    \A p \in Procs :
        (holder = p /\ alive[p] /\ listening[p])
            ~> (record = p \/ holder /= p \/ ~alive[p])

\* AcpJoin's joiner rules, named here for the TUI-led session.
LoadSeesAll == J!LoadSeesAll
ResumeSeesLive == J!ResumeSeesLive
AnswerFirst == J!AnswerFirst
ClosedGetsNothing == J!ClosedGetsNothing
CopyBounded == J!CopyBounded
DropIsNoted == J!DropIsNoted

\* A TUI that refuses the join, as fx does today, never lists, loads or resumes a
\* joiner (AcpTuiLeaderJoinToday). A holder's crash closes the reader's connection
\* even when it never joined (DropTurn), so "closed" is allowed here.
NoJoinListed == joiner[Reader] \in {"out", "closed"}

\* While a turn runs and before its save, the copy keeps every update it did not drop, so a
\* join that reads the log and the copy cannot miss an update (the release follows the commit).
CopyHoldsUntilCommit ==
    phase = "running" => \A i \in DOMAIN runItems : runItems[i] \in J!Range(copy) \/ dropped

\* A turn's update is never in the log and in the copy at once: the commit and the copy's
\* release run in one hold of the audience lock, so no join reads the turn twice.
CommitAndReleaseTogether == ~(\E x \in J!Range(log) : x \in J!Range(copy))

\* Forbids a copy or live update given to the reader in another member's version: the reader
\* lists no extension, so it takes each one without (G1, the copy keeps every member kind's
\* version: RunningCopy.add's with and without).
OwnKind == \A i \in DOMAIN ver[Reader] : ~ver[Reader][i]

\* Forbids held command bytes sent cut while their command still runs (G6): a joiner, and the
\* TUI, get each character of a running command's output whole.
HeldWhileRunning == ~broken

\* Witnesses: each must be violated, so the model is not vacuous.
WitnessJoined == joiner[Reader] \notin {"loaded", "resumed"}
WitnessCrashedFolderTaken == ~(\E q \in Procs : killed[q] /\ ~folder[q])
WitnessLoadAfterDrop == ~(joiner[Reader] = "loaded" /\ dropped)
=============================================================================
