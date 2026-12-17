---------------------------- MODULE SubagentMention ----------------------------
(***************************************************************************)
(* Design model for subagent mentions in the composer's @ list. Design B   *)
(* is landed: src/core/agent_mentions/agent_mentions.zig, checked by       *)
(* tests/tla/drivers/subagent_mention/walk.ts.                             *)
(*                                                                         *)
(* One receiving conversation, one subagent name shared by two identities: *)
(* First, and Replacement, which the owner may start under the same name   *)
(* once First is closed. The person opens the @ list, picks rows, types or *)
(* pastes names, edits inside a mention, submits (during a turn, the       *)
(* prompt asks to steer it), and recalls the last prompt. fx may die with  *)
(* prompts accepted but not delivered; the resume puts them back in the    *)
(* box, unsent, with their references (CrashRestore). The owner closes     *)
(* agents and starts the replacement. The worker starts turns, joins       *)
(* steering at a boundary, and ends turns.                                 *)
(*                                                                         *)
(*   Design "current": no agent rows; the person types the name they see,   *)
(*     and the receiving agent finds whoever holds that name when it reads. *)
(*   Design "A": a picked row binds the child id, which rides with the     *)
(*     prompt the way a skill binding does today; the worker resolves it   *)
(*     when the prompt enters model context. Like a skill binding, a bound *)
(*     prompt never joins the running turn (sameTurnSteeringEligible): it  *)
(*     ends that turn and runs as its own.                                 *)
(*   Design "B": the same binding as a reference of its own, resolved at   *)
(*     every place a prompt enters model context, turn start and steering  *)
(*     join, so a bound prompt steers like a plain one.                    *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS
    First, Replacement,     \* two child ids that share one name
    MaxPrompts, MaxMentions,
    Design,                 \* "current", "A", or "B"
    Closes,                 \* the owner may close agents and start the replacement
    \* Planted bugs, each FALSE in a design config:
    ResolveAtSubmit,        \* the reference is resolved when submitted, not delivered
    BindByName,             \* a binding resolves to whoever holds its name
    ResendOnUnavailable,    \* an unavailable reference sends the prompt again
    PasteBinds,             \* pasted text makes a binding
    SelectMessages,         \* picking a row sends the agent a message
    DropUnavailable,        \* an unavailable reference is cut from the text
    RestoreUnbinds          \* a prompt restored after a crash keeps only its text

Ids == {First, Replacement}
NoId == "none"

ASSUME Design \in {"current", "A", "B"}
ASSUME First # Replacement /\ MaxPrompts \in Nat /\ MaxMentions \in Nat

VARIABLES
    alive,          \* [Ids -> BOOLEAN]
    started,        \* [Ids -> BOOLEAN]: the replacement starts at most once
    picker,         \* ids on the rows of the open @ list
    draft,          \* the composer's mentions, in order
    queue,          \* submitted prompts the worker has not taken
    turn,           \* "idle" or "running"
    turnNo,
    history,        \* the last submitted mentions, for recall
    nextPid,
    delivered,      \* what reached model context, one record per delivery
    deliveredCount, \* [1..MaxPrompts -> Nat]
    childMail,      \* messages sent to any child by these actions
    switched,       \* whether the screen left the receiving conversation
    deferred        \* a prompt was held back from steering for its mentions

vars == <<alive, started, picker, draft, queue, turn, turnNo, history,
          nextPid, delivered, deliveredCount, childMail, switched, deferred>>

Init ==
    /\ alive = [i \in Ids |-> i = First]
    /\ started = [i \in Ids |-> i = First]
    /\ picker = {}
    /\ draft = <<>>
    /\ queue = <<>>
    /\ turn = "idle"
    /\ turnNo = 0
    /\ history = <<>>
    /\ nextPid = 1
    /\ delivered = {}
    /\ deliveredCount = [p \in 1..MaxPrompts |-> 0]
    /\ childMail = 0
    /\ switched = FALSE
    /\ deferred = FALSE

LiveIds == {i \in Ids : alive[i]}
\* At most one id holding the name is alive at a time.
LiveByName == IF LiveIds = {} THEN NoId ELSE CHOOSE i \in LiveIds : TRUE

Plain(origin) == [origin |-> origin, bound |-> FALSE, chosen |-> NoId, frozen |-> "unset"]

-----------------------------------------------------------------------------
(* The person *)

OpenList ==
    /\ picker' = LiveIds
    /\ UNCHANGED <<alive, started, draft, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

\* In "current" there is no agent row: the person types the name of the
\* agent they see, so the mention is plain text that still means that agent.
PickRow(i) ==
    /\ i \in picker
    /\ Len(draft) < MaxMentions
    /\ draft' = Append(draft, [origin |-> "picker", bound |-> Design # "current",
                               chosen |-> i, frozen |-> "unset"])
    /\ picker' = {}
    /\ childMail' = IF SelectMessages THEN childMail + 1 ELSE childMail
    /\ UNCHANGED <<alive, started, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, switched, deferred>>

TypeName ==
    /\ Len(draft) < MaxMentions
    /\ draft' = Append(draft, Plain("typed"))
    /\ UNCHANGED <<alive, started, picker, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

PasteName ==
    /\ Len(draft) < MaxMentions
    /\ draft' = Append(draft, IF PasteBinds
                              THEN [origin |-> "paste", bound |-> TRUE, chosen |-> First, frozen |-> "unset"]
                              ELSE Plain("paste"))
    /\ UNCHANGED <<alive, started, picker, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

EditInside(k) ==
    /\ k \in 1..Len(draft)
    /\ draft[k].chosen # NoId
    /\ draft' = [draft EXCEPT ![k] = Plain(draft[k].origin)]
    /\ UNCHANGED <<alive, started, picker, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

Freeze(m) ==
    IF m.bound THEN [m EXCEPT !.frozen = IF alive[m.chosen] THEN "available" ELSE "unavailable"]
    ELSE m

Submit ==
    /\ Len(draft) > 0
    /\ nextPid <= MaxPrompts
    /\ LET refs == IF ResolveAtSubmit THEN [k \in 1..Len(draft) |-> Freeze(draft[k])] ELSE draft
       IN queue' = Append(queue, [pid |-> nextPid, refs |-> refs,
                                  steer |-> turn = "running", submittedTurn |-> turnNo])
    /\ history' = draft
    /\ draft' = <<>>
    /\ picker' = {}
    /\ nextPid' = nextPid + 1
    /\ UNCHANGED <<alive, started, turn, turnNo, delivered, deliveredCount,
                   childMail, switched, deferred>>

\* A recalled or restored draft keeps the original references.
Recall ==
    /\ draft = <<>>
    /\ history # <<>>
    /\ draft' = history
    /\ UNCHANGED <<alive, started, picker, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

RECURSIVE Flatten(_)
Flatten(q) == IF q = <<>> THEN <<>> ELSE Head(q).refs \o Flatten(Tail(q))

Unbind(m) == [m EXCEPT !.bound = FALSE]

\* fx dies with prompts accepted but not delivered. The resume puts them back
\* in the box after what is there, unsent, each mention bound to the agent
\* the person picked (session_adapter.zig readAcceptedMentions,
\* app_session_runtime.zig stageAcceptedPromptRestore). A turn the crash cut
\* off is sent again as the same delivery, so it is not a new one here.
CrashRestore ==
    /\ queue # <<>>
    /\ Len(draft) + Len(Flatten(queue)) <= MaxMentions
    /\ LET kept == Flatten(queue)
       IN draft' = draft \o (IF RestoreUnbinds THEN [k \in 1..Len(kept) |-> Unbind(kept[k])] ELSE kept)
    /\ queue' = <<>>
    /\ turn' = "idle"
    /\ picker' = {}
    /\ UNCHANGED <<alive, started, turnNo, history, nextPid, delivered,
                   deliveredCount, childMail, switched, deferred>>

-----------------------------------------------------------------------------
(* The owner *)

Close(i) ==
    /\ Closes
    /\ alive[i]
    /\ alive' = [alive EXCEPT ![i] = FALSE]
    /\ UNCHANGED <<started, picker, draft, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

StartReplacement ==
    /\ Closes
    /\ ~alive[First]
    /\ ~started[Replacement]
    /\ alive' = [alive EXCEPT ![Replacement] = TRUE]
    /\ started' = [started EXCEPT ![Replacement] = TRUE]
    /\ UNCHANGED <<picker, draft, queue, turn, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

-----------------------------------------------------------------------------
(* The worker: where a prompt enters model context *)

Resolve(m) ==
    IF m.bound THEN
        LET target == IF BindByName THEN LiveByName ELSE m.chosen
            live == target # NoId /\ alive[target]
            status == IF ResolveAtSubmit THEN m.frozen
                      ELSE IF live THEN "available" ELSE "unavailable"
        IN [chosen |-> m.chosen, resolved |-> target, status |-> status, liveNow |-> live]
    ELSE IF m.chosen # NoId THEN
        \* "current": the agent reads the name and finds whoever holds it now.
        [chosen |-> m.chosen, resolved |-> LiveByName,
         status |-> IF LiveByName # NoId THEN "available" ELSE "unavailable",
         liveNow |-> LiveByName # NoId]
    ELSE [chosen |-> NoId, resolved |-> NoId, status |-> "plain", liveNow |-> FALSE]

Resolved(p) ==
    LET all == [k \in 1..Len(p.refs) |-> Resolve(p.refs[k])]
    IN IF DropUnavailable THEN SelectSeq(all, LAMBDA r : r.status # "unavailable") ELSE all

AnyUnavailable(p) == \E k \in 1..Len(p.refs) : Resolve(p.refs[k]).status = "unavailable"

Deliver(p, inTurn) ==
    /\ delivered' = delivered \cup
          {[pid |-> p.pid, refs |-> Resolved(p), count |-> Len(p.refs),
            steer |-> p.steer, submittedTurn |-> p.submittedTurn, inTurn |-> inTurn]}
    /\ deliveredCount' = [deliveredCount EXCEPT ![p.pid] = @ + 1]

Requeue(p) == IF ResendOnUnavailable /\ AnyUnavailable(p) THEN <<p>> ELSE <<>>

StartTurn ==
    /\ turn = "idle"
    /\ queue # <<>>
    /\ turn' = "running"
    /\ turnNo' = turnNo + 1
    /\ Deliver(Head(queue), turnNo + 1)
    /\ queue' = Tail(queue) \o Requeue(Head(queue))
    /\ UNCHANGED <<alive, started, picker, draft, history, nextPid, childMail,
                   switched, deferred>>

HasBinding(p) == \E k \in 1..Len(p.refs) : p.refs[k].bound
SteerEligible(p) == Design # "A" \/ ~HasBinding(p)

SteerJoin ==
    /\ turn = "running"
    /\ queue # <<>>
    /\ Head(queue).steer
    /\ Head(queue).submittedTurn = turnNo
    /\ IF SteerEligible(Head(queue))
       THEN /\ Deliver(Head(queue), turnNo)
            /\ queue' = Tail(queue) \o Requeue(Head(queue))
            /\ UNCHANGED <<turn, deferred>>
       ELSE \* A hand-off, as for a skill-bound prompt: the running turn ends
            \* and the prompt runs as its own turn
            \* (worker_runtime.zig interruptForSteeringLocked).
            /\ queue' = [queue EXCEPT ![1].steer = FALSE]
            /\ turn' = "idle"
            /\ deferred' = TRUE
            /\ UNCHANGED <<delivered, deliveredCount>>
    /\ UNCHANGED <<alive, started, picker, draft, turnNo, history, nextPid,
                   childMail, switched>>

EndTurn ==
    /\ turn = "running"
    /\ turn' = "idle"
    /\ UNCHANGED <<alive, started, picker, draft, queue, turnNo, history, nextPid,
                   delivered, deliveredCount, childMail, switched, deferred>>

Next ==
    \/ OpenList
    \/ \E i \in Ids : PickRow(i)
    \/ TypeName
    \/ PasteName
    \/ \E k \in 1..MaxMentions : EditInside(k)
    \/ Submit
    \/ Recall
    \/ CrashRestore
    \/ \E i \in Ids : Close(i)
    \/ StartReplacement
    \/ StartTurn
    \/ SteerJoin
    \/ EndTurn

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules *)

\* An available reference names the agent the person picked, never a
\* replacement that took its name.
StableIdentity ==
    \A d \in delivered : \A k \in 1..Len(d.refs) :
        (d.refs[k].status = "available" /\ d.refs[k].chosen # NoId)
            => d.refs[k].resolved = d.refs[k].chosen

\* The status the agent is told is true when the prompt reaches it.
HonestStatus ==
    \A d \in delivered : \A k \in 1..Len(d.refs) :
        /\ d.refs[k].status = "available" => d.refs[k].liveNow
        /\ d.refs[k].status = "unavailable" => ~d.refs[k].liveNow

\* A prompt reaches model context once, also when a reference is unavailable.
DeliveredOnce == \A p \in 1..MaxPrompts : deliveredCount[p] <= 1

\* Every mention the person sent stays in the text the agent gets.
TextPreserved == \A d \in delivered : Len(d.refs) = d.count

\* Picking a row sends nothing and switches nothing.
NoSideEffect == childMail = 0 /\ ~switched

\* Only a picked row makes a binding.
OnlyPickerBinds ==
    /\ \A k \in 1..Len(draft) : draft[k].bound => draft[k].origin = "picker"
    /\ \A q \in 1..Len(queue) : \A k \in 1..Len(queue[q].refs) :
          queue[q].refs[k].bound => queue[q].refs[k].origin = "picker"

\* A mention does not change when a prompt reaches a running turn.
MentionKeepsSteering == ~deferred

TypeOK ==
    /\ turn \in {"idle", "running"}
    /\ Len(draft) <= MaxMentions
    /\ nextPid \in 1..(MaxPrompts + 1)
=============================================================================
