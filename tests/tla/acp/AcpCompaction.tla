---------------------------- MODULE AcpCompaction ----------------------------
(***************************************************************************)
(* What `fx acp` tells a client when a session compacts its context, live  *)
(* during a turn or `/compact`, across `session/resume` reconnects, and on *)
(* `session/load` replay (`src/acp/prompt.zig`, `src/acp/sessions.zig`,    *)
(* `src/acp/history_pages.zig`, `src/acp/server.zig`, `src/acp/types.zig`).*)
(*                                                                         *)
(* A client advertises ACP v1 `session.compaction` (`compaction`), ACP v1  *)
(* `session.notices` (`notices`), or neither. `libfx` is libfx's minimal   *)
(* kernel (`cfg.minimalKernel`), which must not receive synthetic          *)
(* compaction done lines when it does not advertise `session.compaction`   *)
(* (see AcpNotices.tla for turn-text emissions).                           *)
(*                                                                         *)
(* Rules:                                                                  *)
(*  - `compaction` clients receive ACP v1 `compaction_update`:             *)
(*    `in_progress` once `.summary` or `.publication` starts, then one     *)
(*    terminal status (`completed`, `failed`, or `cancelled`) on settle.   *)
(*    A compaction that settles before starting sends nothing unless it    *)
(*    failed, in which case `failed` is its single update. Each live       *)
(*    compaction that emits updates gets a unique id within the session    *)
(*    (`compaction-<N>-<nonce>`, modeled as `<<num, conn>>`), even after a *)
(*    failed or cancelled compaction and across `session/resume` / new     *)
(*    connections that reset the per-open counter (`nextId`). On           *)
(*    `session/load`, each saved compaction replays in order as one        *)
(*    `completed` update (`compaction-<N>`): manual compactions between    *)
(*    the turns they separated, and in-turn compactions immediately before *)
(*    the finished turn that triggered them. (The WASM snapshot load path  *)
(*    `handleLoadWasmSession` holds only in-memory history, so it would    *)
(*    replay only the newest saved compaction at the start if a client     *)
(*    advertised `session.compaction`; libfx's SDK does not advertise it.) *)
(*    `compaction` clients never get a duplicate done notice or text line. *)
(*  - Non-`compaction`, non-`libfx` clients receive no `compaction_update` *)
(*    live or on replay. When a compaction completes, they receive one     *)
(*    short done line (`Context compacted (Xs)`): as an `info` ACP v1      *)
(*    Session Notice when `notices` is set, or as an operational agent     *)
(*    message otherwise, rotating the operational message id so assistant  *)
(*    replies before and after it stay in distinct messages. Failed,       *)
(*    cancelled, and no-op compactions send no done line.                  *)
(*  - `libfx` receives no done line when it does not advertise             *)
(*    `session.compaction`.                                                *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Mode,     \* "fixed"; "before" (fx before this fix); or a planted bug
    MaxOps,   \* live compaction operations per session
    MaxConns, \* session opens (1 = initial open; >1 models session/resume reconnects)
    MaxTexts  \* assistant text emissions per session

Modes == {
    "fixed",
    "before",
    "update_without_cap",
    "done_to_compaction",
    "notice_without_cap",
    "libfx_done",
    "duplicate_start",
    "reuse_id_after_fail",
    "resume_reuse_id",
    "missing_end",
    "replay_without_cap",
    "no_rotate"
}

Outcomes == {"succeeded", "failed", "cancelled", "no_op"}
Statuses == {"in_progress", "completed", "failed", "cancelled"}
EndStatuses == {"completed", "failed", "cancelled"}
NoId == <<0, 0>>

StatusOf(o) ==
    CASE o = "succeeded" -> "completed"
      [] o = "failed" -> "failed"
      [] OTHER -> "cancelled"

Max(a, b) == IF a >= b THEN a ELSE b

VARIABLES
    compaction, \* client advertised session.compaction
    notices,    \* client advertised session.notices
    libfx,      \* client is libfx's minimal kernel
    conn,       \* session open epoch (1..MaxConns); models per-open random nonce
    ops,        \* number of live compactions begun so far
    active,     \* a compaction is currently in progress
    curId,      \* live compactionId <<num, nonce>> of active compaction (NoId when inactive)
    started,    \* active compaction entered summary or publication
    saved,      \* number of committed compactions in the session log
    nextId,     \* next unused per-open compactionId number (resets to 1 on Resume)
    group,      \* message group: "none", "assistant", "operational"
    msgId,      \* current message id counter
    lastMsg,    \* message id of the last agent_message_chunk sent, 0 before any
    liveEvents, \* sequence of emitted live records
    opRecords,  \* sequence of settled compaction records: [id, started, outcome]
    reloaded,   \* client performed session/load
    replayIds   \* sequence of compactionId numbers emitted on session/load

vars == <<compaction, notices, libfx, conn, ops, active, curId, started, saved, nextId,
          group, msgId, lastMsg, liveEvents, opRecords, reloaded, replayIds>>

SendUpdate ==
    IF Mode = "before" THEN FALSE
    ELSE IF Mode = "update_without_cap" THEN TRUE
    ELSE compaction

SendDone ==
    IF Mode = "before" THEN FALSE
    ELSE CASE Mode = "done_to_compaction" -> ~libfx
           [] Mode = "libfx_done" -> ~compaction
           [] OTHER -> ~compaction /\ ~libfx

DoneType ==
    IF Mode = "notice_without_cap" \/ notices THEN "notice" ELSE "message"

Init ==
    /\ compaction \in BOOLEAN
    /\ notices \in BOOLEAN
    /\ libfx \in BOOLEAN
    /\ conn = 1
    /\ ops = 0
    /\ active = FALSE
    /\ curId = NoId
    /\ started = FALSE
    /\ saved = 0
    /\ nextId = 1
    /\ group = "none"
    /\ msgId = 0
    /\ lastMsg = 0
    /\ liveEvents = <<>>
    /\ opRecords = <<>>
    /\ reloaded = FALSE
    /\ replayIds = <<>>

\* A new prompt turn or model attempt starts (`TextEmission.assistant_started`).
Start ==
    /\ ~active
    /\ ~reloaded
    /\ group # "none"
    /\ group' = "none"
    /\ UNCHANGED <<compaction, notices, libfx, conn, ops, active, curId, started,
                   saved, nextId, msgId, lastMsg, liveEvents, opRecords, reloaded, replayIds>>

\* Model emits assistant text (to verify AssistantSplit around done lines).
AssistantText ==
    /\ ~active
    /\ ~reloaded
    /\ Cardinality({i \in 1..Len(liveEvents) : liveEvents[i].kind = "assistant"}) < MaxTexts
    /\ LET id == IF group = "assistant" THEN msgId ELSE msgId + 1
       IN /\ group' = "assistant"
          /\ msgId' = id
          /\ lastMsg' = id
          /\ liveEvents' = Append(liveEvents, [kind |-> "assistant", id |-> NoId, status |-> "-", msg |-> id, same |-> (id = lastMsg)])
    /\ UNCHANGED <<compaction, notices, libfx, conn, ops, active, curId, started, saved, nextId,
                   opRecords, reloaded, replayIds>>

\* Client opens the session again via `session/resume` (or on a new connection):
\* no history is replayed, so the client retains every earlier compaction id,
\* while ActiveSessionState resets `nextId` to 1 and generates a fresh nonce (`conn'`).
Resume ==
    /\ ~active
    /\ ~reloaded
    /\ conn < MaxConns
    /\ conn' = conn + 1
    /\ nextId' = 1
    /\ group' = "none"
    /\ UNCHANGED <<compaction, notices, libfx, ops, active, curId, started, saved,
                   msgId, lastMsg, liveEvents, opRecords, reloaded, replayIds>>

\* Compactor chose turns to compact (`compactionBegin`).
Begin ==
    /\ ~active
    /\ ~reloaded
    /\ ops < MaxOps
    /\ ops' = ops + 1
    /\ active' = TRUE
    /\ curId' = <<IF Mode = "reuse_id_after_fail" THEN saved + 1 ELSE nextId,
                  IF Mode = "resume_reuse_id" THEN 0 ELSE conn>>
    /\ started' = FALSE
    /\ UNCHANGED <<compaction, notices, libfx, conn, saved, nextId, group, msgId, lastMsg,
                   liveEvents, opRecords, reloaded, replayIds>>

\* Compactor enters `.summary` or `.publication` (`compactionRunning`).
RunStage ==
    /\ active
    /\ (~started \/ (Mode = "duplicate_start" /\ Len(liveEvents) < 3 * MaxOps + MaxTexts))
    /\ started' = TRUE
    /\ IF SendUpdate
       THEN /\ liveEvents' = Append(liveEvents, [kind |-> "compaction_update", id |-> curId, status |-> "in_progress", msg |-> 0, same |-> FALSE])
            /\ nextId' = IF Mode = "reuse_id_after_fail" THEN nextId ELSE Max(nextId, curId[1] + 1)
       ELSE /\ liveEvents' = liveEvents
            /\ nextId' = nextId
    /\ UNCHANGED <<compaction, notices, libfx, conn, ops, active, curId, saved, group, msgId, lastMsg,
                   opRecords, reloaded, replayIds>>

\* Compactor settles (`compactionSettle`).
Settle(o) ==
    /\ active
    /\ o \in Outcomes
    \* A compaction can only succeed after summary/publication started.
    /\ o = "succeeded" => started
    /\ active' = FALSE
    /\ curId' = NoId
    /\ started' = FALSE
    /\ saved' = IF o = "succeeded" THEN saved + 1 ELSE saved
    /\ opRecords' = Append(opRecords, [id |-> curId, started |-> started, outcome |-> o])
    /\ LET st == StatusOf(o)
           emit == started \/ st = "failed"
           emitUpdate == emit /\ SendUpdate /\ Mode # "missing_end"
           emitDone == emit /\ st = "completed" /\ SendDone
           rotates == emitDone /\ Mode # "no_rotate"
           nextGroup == IF rotates THEN "operational" ELSE group
           nextMsg == IF rotates /\ group # "operational" THEN msgId + 1 ELSE msgId
           doneSame == nextMsg = lastMsg
       IN /\ nextId' = IF emitUpdate /\ Mode # "reuse_id_after_fail" THEN Max(nextId, curId[1] + 1) ELSE nextId
          /\ group' = nextGroup
          /\ msgId' = nextMsg
          /\ lastMsg' = IF emitDone /\ DoneType = "message" THEN nextMsg ELSE lastMsg
          /\ liveEvents' =
                IF emitUpdate /\ emitDone THEN
                    Append(Append(liveEvents,
                        [kind |-> "compaction_update", id |-> curId, status |-> st, msg |-> 0, same |-> FALSE]),
                        [kind |-> DoneType, id |-> NoId, status |-> "-", msg |-> nextMsg, same |-> doneSame])
                ELSE IF emitUpdate THEN
                    Append(liveEvents, [kind |-> "compaction_update", id |-> curId, status |-> st, msg |-> 0, same |-> FALSE])
                ELSE IF emitDone THEN
                    Append(liveEvents, [kind |-> DoneType, id |-> NoId, status |-> "-", msg |-> nextMsg, same |-> doneSame])
                ELSE liveEvents
    /\ UNCHANGED <<compaction, notices, libfx, conn, ops, reloaded, replayIds>>

\* Client reloads the session (`session/load`).
Reload ==
    /\ ~active
    /\ ~reloaded
    /\ reloaded' = TRUE
    /\ replayIds' =
        IF Mode = "before" THEN <<>>
        ELSE IF compaction \/ Mode = "replay_without_cap" THEN [k \in 1..saved |-> k]
        ELSE <<>>
    /\ UNCHANGED <<compaction, notices, libfx, conn, ops, active, curId, started, saved, nextId,
                   group, msgId, lastMsg, liveEvents, opRecords>>

Next ==
    \/ Start
    \/ AssistantText
    \/ Resume
    \/ Begin
    \/ RunStage
    \/ \E o \in Outcomes : Settle(o)
    \/ Reload

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
(* Rules. *)

Idx == 1..Len(liveEvents)
OpIdx == 1..Len(opRecords)
EmittedIds == {liveEvents[i].id : i \in {k \in Idx : liveEvents[k].kind = "compaction_update"}}

UpdatesFor(id) ==
    LET RECURSIVE Filter(_)
        Filter(i) ==
            IF i > Len(liveEvents) THEN <<>>
            ELSE IF liveEvents[i].kind = "compaction_update" /\ liveEvents[i].id = id
                 THEN <<liveEvents[i].status>> \o Filter(i + 1)
                 ELSE Filter(i + 1)
    IN Filter(1)

DoneEvents == {i \in Idx : liveEvents[i].kind \in {"notice", "message"}}

TypeOK ==
    /\ compaction \in BOOLEAN
    /\ notices \in BOOLEAN
    /\ libfx \in BOOLEAN
    /\ conn \in 1..MaxConns
    /\ ops \in 0..MaxOps
    /\ active \in BOOLEAN
    /\ curId \in (0..(MaxOps + 1)) \X (0..MaxConns)
    /\ saved \in 0..MaxOps
    /\ nextId \in 1..(MaxOps + 2)
    /\ group \in {"none", "assistant", "operational"}
    /\ msgId \in Nat
    /\ lastMsg \in Nat
    /\ lastMsg <= msgId
    /\ reloaded \in BOOLEAN

\* ACP v1: compaction_update only when session.compaction was advertised.
UpdateNeedsCapability ==
    \A i \in Idx : liveEvents[i].kind = "compaction_update" => compaction

\* ACP v1: notice only when session.notices was advertised.
NoticeNeedsCapability ==
    \A i \in Idx : liveEvents[i].kind = "notice" => notices

\* A client with session.compaction never receives a duplicate done line.
CompactionClientGetsNoDone ==
    compaction => DoneEvents = {}

\* libfx never receives a done line in its assistant stream.
LibfxGetsNoDone ==
    libfx => DoneEvents = {}

\* Every compaction id that emitted updates follows a valid lifecycle:
\* in_progress (while active), in_progress -> end, or direct failed.
ProgressThenOneEnd ==
    \A id \in EmittedIds :
        LET seq == UpdatesFor(id)
        IN \/ seq = <<"in_progress">>
           \/ (Len(seq) = 2 /\ seq[1] = "in_progress" /\ seq[2] \in EndStatuses)
           \/ seq = <<"failed">>

\* Once no compaction is active, no compaction id is left stuck in_progress.
StartedMustEnd ==
    ~active => \A id \in EmittedIds : UpdatesFor(id) # <<"in_progress">>

\* Every live compaction that emitted updates used a distinct id, across
\* failures, cancellations, and session/resume reconnects.
LiveIdsUnique ==
    compaction =>
        /\ \A i, j \in OpIdx :
               (/\ i < j
                /\ (opRecords[i].started \/ opRecords[i].outcome = "failed")
                /\ (opRecords[j].started \/ opRecords[j].outcome = "failed"))
               => opRecords[i].id # opRecords[j].id
        /\ (active /\ started) =>
               \A k \in OpIdx :
                   (opRecords[k].started \/ opRecords[k].outcome = "failed")
                   => curId # opRecords[k].id

\* A compaction-capable client gets updates for every started or failed op,
\* and no stray updates for pre-start cancels or no-ops.
CompactionClientGetsUpdates ==
    compaction =>
        /\ \A i \in OpIdx :
               LET r == opRecords[i]
                   seq == UpdatesFor(r.id)
               IN /\ r.started => seq = <<"in_progress", StatusOf(r.outcome)>>
                  /\ (~r.started /\ r.outcome = "failed") => seq = <<"failed">>
        /\ \A i \in Idx :
               liveEvents[i].kind = "compaction_update" =>
                   \/ (active /\ started /\ liveEvents[i].id = curId)
                   \/ \E k \in OpIdx :
                          /\ (opRecords[k].started \/ opRecords[k].outcome = "failed")
                          /\ opRecords[k].id = liveEvents[i].id

\* A non-compaction, non-libfx client gets one done notice (or message) per
\* completed compaction, and none for failed, cancelled, or no-op compactions.
NonCompactionClientGetsDone ==
    (~compaction /\ ~libfx) =>
        /\ Cardinality(DoneEvents) = saved
        /\ \A i \in DoneEvents : liveEvents[i].kind = (IF notices THEN "notice" ELSE "message")

\* Two assistant texts separated by a done line land in distinct messages.
AssistantSplit ==
    \A i, j \in Idx :
        (/\ i < j
         /\ liveEvents[i].kind = "assistant"
         /\ liveEvents[j].kind = "assistant"
         /\ \E m \in (i + 1)..(j - 1) : liveEvents[m].kind \in {"notice", "message"})
        => liveEvents[i].msg # liveEvents[j].msg

\* session/load replays saved compactions as completed iff session.compaction.
ReplayMatchesSaved ==
    reloaded =>
        replayIds = IF compaction THEN [k \in 1..saved |-> k] ELSE <<>>

ASSUME Mode \in Modes /\ MaxOps \in Nat /\ MaxConns \in Nat /\ MaxConns >= 1 /\ MaxTexts \in Nat
=============================================================================
