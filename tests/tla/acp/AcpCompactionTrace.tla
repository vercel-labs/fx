-------------------------- MODULE AcpCompactionTrace --------------------------
(***************************************************************************)
(* Trace validation: replays one observed `fx acp` session (live turns,    *)
(* `/compact` calls, `session/resume`, and `session/load` replay) against  *)
(* AcpCompaction. The driver generates AcpCompactionObs with Compaction,   *)
(* Notices, TMaxOps, TMaxConns, and TraceLog, whose elements are           *)
(*   [kind, id, status, same, ids]                                         *)
(* where:                                                                  *)
(*  - kind = "assistant": an assistant text chunk; `same` says whether its *)
(*    messageId matched the previous agent_message_chunk.                  *)
(*  - kind = "compaction_update": live `compaction_update` with `id` equal *)
(*    to `<<num, nonceIndex>>` and `status` in Statuses.                   *)
(*  - kind = "notice": `Context compacted (...)` sent as an `info` notice. *)
(*  - kind = "message": `Context compacted (...)` sent as an agent message *)
(*    chunk; `same` says whether its messageId matched the previous chunk. *)
(*  - kind = "resume": client reopened the session with `session/resume`.  *)
(*  - kind = "reload": client reloaded the session with `session/load`;    *)
(*    `ids` is the sequence of replayed `compaction-<N>` numbers.          *)
(*                                                                         *)
(* Internal compaction steps that emit no wire event (Start between turns, *)
(* Begin, RunStage when ~Compaction, silent pre-start Settle) are taken as *)
(* Unobserved steps.                                                       *)
(*                                                                         *)
(* NotDone is a sentinel: TLC reporting it violated means every            *)
(* observation matched a step of the spec. Exhausting the search without   *)
(* that violation means the run is not a behavior of the spec.             *)
(***************************************************************************)
EXTENDS AcpCompaction, AcpCompactionObs

VARIABLES i, silent

traceVars == <<vars, i, silent>>

LastLive == liveEvents[Len(liveEvents)]

MatchLive(o) ==
    /\ Len(liveEvents) > 0
    /\ LastLive.kind = o.kind
    /\ (o.kind = "compaction_update" => (LastLive.id = o.id /\ LastLive.status = o.status))
    /\ (o.kind \in {"assistant", "message"} => LastLive.same = o.same)

TraceInit ==
    /\ Init
    /\ compaction = Compaction
    /\ notices = Notices
    /\ libfx = FALSE
    /\ i = 0
    /\ silent = 0

ObserveLive ==
    /\ i < Len(TraceLog)
    /\ \E o \in {TraceLog[i + 1]} :
           /\ o.kind \in {"assistant", "compaction_update", "notice", "message"}
           /\ \/ AssistantText
              \/ RunStage
              \/ \E outcome \in Outcomes : Settle(outcome)
           /\ Len(liveEvents') = Len(liveEvents) + 1
           /\ MatchLive(o)'
    /\ i' = i + 1
    /\ silent' = 0

ObserveResume ==
    /\ i < Len(TraceLog)
    /\ TraceLog[i + 1].kind = "resume"
    /\ Resume
    /\ i' = i + 1
    /\ silent' = 0

ObserveReload ==
    /\ i < Len(TraceLog)
    /\ TraceLog[i + 1].kind = "reload"
    /\ Reload
    /\ replayIds' = TraceLog[i + 1].ids
    /\ i' = i + 1
    /\ silent' = 0

Unobserved ==
    /\ silent < 4
    /\ \/ Start
       \/ Begin
       \/ (RunStage /\ liveEvents' = liveEvents)
       \/ \E outcome \in Outcomes : (Settle(outcome) /\ liveEvents' = liveEvents)
    /\ i' = i
    /\ silent' = silent + 1

TraceNext == ObserveLive \/ ObserveResume \/ ObserveReload \/ Unobserved

TraceView == <<compaction, notices, conn, ops, active, curId, started, saved, nextId,
               group, msgId = lastMsg, reloaded, i, silent>>

NotDone == i < Len(TraceLog)
=============================================================================
