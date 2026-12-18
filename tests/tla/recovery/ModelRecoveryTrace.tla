------------------------- MODULE ModelRecoveryTrace -------------------------
\* The driver writes Observed and Role for one isolated terminal session.
EXTENDS ModelRecovery, ModelRecoveryObserved, Sequences
VARIABLE idx

Match(o) ==
    CASE o.op = "send" ->
             /\ \/ StartTurn
                \/ FinishToolAndSend
                \/ RetryBeforePick
                \/ (ApplyPick /\ sentCount' = sentCount + 1)
                \/ DeliverClaim
             /\ reqModel' = o.model /\ reqTeam' = o.team /\ reqAcct' = o.account
             /\ turn' = o.users /\ step' = o.step /\ toolRuns' = o.toolRuns
      [] o.op = "ok" -> ReplyOk
      [] o.op = "tool_call" -> ReplyToolCall
      [] o.op \in Failures -> ReplyFail(o.op)
      [] o.op = "pick" -> SubmitPick(o.model)
      [] o.op = "wait_holds" -> ApplyPick /\ phase' = "waiting"
      [] o.op = "cancel" -> UserCancel

TraceInit == Init /\ role = Role /\ idx = 0
\* The report to the module has no observation of its own.
TraceNext == \/ /\ idx < Len(Observed)
                /\ Match(Observed[idx + 1])
                /\ idx' = idx + 1
             \/ ReportFailure /\ UNCHANGED idx
TraceSpec == TraceInit /\ [][TraceNext]_<<vars, idx>>

\* A trace is accepted only if TLC reaches the end of a finished or cancelled turn.
NotAllMatched == idx < Len(Observed) \/ phase \notin {"done", "cancelled"}
=============================================================================
