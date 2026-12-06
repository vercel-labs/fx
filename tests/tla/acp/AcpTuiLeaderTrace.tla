---------------------- MODULE AcpTuiLeaderTrace ----------------------
(***************************************************************************)
(* Trace validation: replays one observed run of the real fx TUI, in tmux,  *)
(* against AcpTuiLeader. TraceLog and the constants come from the generated *)
(* AcpTuiObs module, written by tests/tla/drivers/acp/tui_leader/trace.ts.  *)
(*                                                                         *)
(* An observation is what the driver saw. start: the TUI's composer is up.  *)
(* listen: its leader folder exists and accepts a connection. lock: its     *)
(* session lock holds bytes. record: the lock names its socket. read: a      *)
(* second process read the lock, and found a record or none. connect: that  *)
(* process connected to the record's socket. clear, unlock and exit: after   *)
(* /quit, the record is cleared if one was seen, the lock is empty, and the  *)
(* process has ended. crash: the process was killed with SIGKILL.            *)
(*                                                                         *)
(* The driver never emits fail. It cannot see a socket that failed to start, *)
(* so a lock with no listen is not explained by a Fail step. That is what    *)
(* makes the rules model reject today's run.                                 *)
(*                                                                         *)
(* Today's run is a behavior of the planted tui-lock-before-listen config    *)
(* with Records FALSE: a TUI takes its lock with no socket and no record. The *)
(* rules are the ones in AcpTuiLeader.tla with no planted bug. Each step is   *)
(* checked by TraceLog through TraceNext, with no hidden step.               *)
(*                                                                         *)
(* NotDone is violated when every observation has been matched. TLC reports  *)
(* it as ACCEPTED; a run TLC rejects has no such state.                       *)
(***************************************************************************)
EXTENDS AcpTuiLeader, AcpTuiObs, Naturals, Sequences

VARIABLES i

TraceInit == i = 0 /\ Init

\* The observation the trace takes next, or a placeholder once every one is taken.
\* The guard in TraceNext stops at the end of the log, so the index is taken only when it is in range.
NextOp == TraceLog[IF i < Len(TraceLog) THEN i + 1 ELSE 1]

NoMatch == TRUE

\* One observed step, as the model takes it. Any other operation matches nothing.
\* A read's found answer must match the lock the model holds: a record when one
\* is recorded, none otherwise.
\* The driver reads only after the TUI has recorded itself. So a read that finds no record is
\* taken only when no live, listening process holds the lock. RecordFollowsLock is a leads-to,
\* which no finite trace can violate; this guard checks the same rule at the one point the
\* driver observes.
LiveListeningHolder == IF holder \in Procs THEN alive[holder] /\ listening[holder] ELSE FALSE

ClientStep(o) ==
    CASE o.op = "start" -> Start(o.who)
      [] o.op = "listen" -> Listen(o.who)
      [] o.op = "lock" -> Lock(o.who)
      [] o.op = "record" -> Record(o.who)
      [] o.op = "read" -> (Read /\ ((o.found = "none") <=> (record = None)) /\ ((o.found = "none") => ~LiveListeningHolder))
      [] o.op = "connect" -> (Connect /\ fstep' = "connected")
      [] o.op = "clear" -> Clear(o.who)
      [] o.op = "unlock" -> Unlock(o.who)
      [] o.op = "exit" -> Exit(o.who)
      [] o.op = "crash" -> Crash(o.who)
      [] o.op = "turn_start" -> TurnStart
      [] o.op = "turn_save" -> TurnSave
      [] o.op = "ask" -> Ask
      [] o.op = "join_load" -> JoinListLoad
      [] o.op = "join_answer" -> JoinAnswer
      [] NoMatch -> FALSE

TraceNext == i < Len(TraceLog) /\ i' = i + 1 /\ ClientStep(NextOp)

NotDone == i < Len(TraceLog)

=============================================================================
