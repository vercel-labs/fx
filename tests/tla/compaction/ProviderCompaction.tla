------------------------------ MODULE ProviderCompaction ------------------------------
(***************************************************************************)
(* Compaction for providers that bind each reply's reasoning to everything *)
(* sent before it: Claude 4.6 and later and OpenAI GPT-6 and later         *)
(* (`src/core/compactor/compactor.zig`, the provider path).                *)
(*                                                                         *)
(* A session holds items: a user message, a step (one reply with its       *)
(* reasoning, written by one model), the provider's own summary block, or  *)
(* fx's own summary. Each request sends the session to the current model.  *)
(* fx sends a block only to the model that wrote it and fx's exact summary *)
(* of the same turns to any other model, and another model's steps go      *)
(* without their reasoning. A provider reads its own block as the items it *)
(* stands for.                                                             *)
(*                                                                         *)
(* A compaction keeps up to Keep of the newest turns, the running one      *)
(* included, after the block (KeepCompaction). When the running turn alone *)
(* does not fit, the block takes everything fx was about to send, and the  *)
(* running turn's first message follows it again (WholeCompaction). When   *)
(* the provider fails, fx writes its own summary and keeps the same turns, *)
(* each step whose reasoning a provider binds as text, or, when the running *)
(* turn alone did not fit, its first message and a suffix of its newest    *)
(* steps as text. A block one model                                        *)
(* writes keeps another model's steps after it only as text: that model    *)
(* reads fx's summary in place of the block, so the steps' reasoning would *)
(* follow a prefix it was never written after. A crash before the commit   *)
(* saves no summary, so the resumed session sends what it sent before,     *)
(* and the running turn's message, saved as the turn started, stays with   *)
(* the notes that say the turn ended early.                                *)
(*                                                                         *)
(* Each turn asks for one of Efforts (D106). Every request names the       *)
(* session's first effort, the anchor; a block keeps it and fx's own       *)
(* summary starts it again. A turn decides once, when it starts, whether   *)
(* to send an update right before its message, and saves that decision;   *)
(* the request writer sends saved updates as they are                      *)
(* (src/gateway/vercel_protocol.zig). Measured live, the model runs at the *)
(* request's effort and the updates sent after the newest block: a block   *)
(* does not keep the effort its turns set. So the turn decides against the *)
(* anchor and the saved updates after the newest checkpoint, and a turn    *)
(* whose first request compacts with none of its own steps after the      *)
(* checkpoint decides again, and so does one whose refused request goes on *)
(* on a model the person picks with an effort (PickBeforeReply). One whose *)
(* steps the block keeps keeps its bytes, and its decision can be old      *)
(* (stale). One effort in Efforts means no update ever. A finished turn's  *)
(* saved update never changes (FinishedUpdatesStay), so a kept turn keeps  *)
(* its bytes.                                                              *)
(*                                                                         *)
(* An update message binds no reasoning: GPT-6 kept an earlier turn's      *)
(* reasoning usable with the update before it removed, and read it at the  *)
(* request's own effort (measured live, round 12, seq 294-299). So what a  *)
(* step's reasoning is bound to (Canon) leaves the updates out. When the   *)
(* model's own provider fails, the AI Gateway's fallback may refuse a      *)
(* request with updates (refused); fx sends that compaction request once   *)
(* more without them and with the same effort, so the block it writes      *)
(* stands for the same turns (src/core/agent/runtime/text_completion.zig   *)
(* compactWithProvider).                                                   *)
(*                                                                         *)
(* A model in Unbound, such as Gemini, keeps no reasoning bound to what    *)
(* came before it and writes no block: its compactions are fx's summary,   *)
(* which keeps the newest turns raw after it, unless one of them holds a   *)
(* reply of a model outside Unbound. Then it keeps no turn, as a binding   *)
(* model's fallback does (`src/core/compactor/compactor.zig`               *)
(* boundReasoningModel).                                                   *)
(*                                                                         *)
(* RefoldSpec resumes sessions an older fx saved (TodayCommit): its own    *)
(* summary kept bound turns raw, the steps of the turn running then among  *)
(* them, and records how many items it kept. A turn that starts on such a  *)
(* session writes fx's summary again before its first request, keeping     *)
(* only the turn's first message (Refold,                                  *)
(* `src/core/compactor/compactor.zig` keptReasoningToRefold). Items        *)
(* written after the old summary are not kept ones. The summarized turns'  *)
(* updates go with them, and the turn decides its effort again after the   *)
(* summary (D106).                                                         *)
(*                                                                         *)
(* NoDroppedReasoning: every step the current model reads with its         *)
(* reasoning sits after exactly what that model read before it when it     *)
(* wrote the reasoning, the request's effort included, so no provider     *)
(* drops it. RunsAsAsked: the running turn's model runs at the effort the  *)
(* turn asked for, unless its decision is stale.                           *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  MaxTurns,        \* turns in one behavior
  MaxSteps,        \* replies in one turn
  Keep,            \* newest turns a compaction keeps after the provider's block
  MaxCompactions,
  Models,          \* models the session can switch between
  Unbound,         \* models whose reasoning is not bound and that write no block
  Provider,        \* TRUE: fx asks the provider for its block; FALSE: today
  Efforts,         \* the reasoning efforts a turn can ask for, as numbers from 1
  Bug              \* "none" or a planted defect, see check.sh

\* eff and anchor are set only on a block: the effort the model ran at where
\* it ends, which only the "ignores_block" defect reads, and the session's
\* first effort.
Item(k, n, m, cov) == [k |-> k, n |-> n, m |-> m, covers |-> cov, eff |-> 0, anchor |-> 0]
User(t) == Item("user", t, "none", <<>>)
Step(s, m) == Item("step", s, m, <<>>)
FxSummary(c) == Item("fx", c, "none", <<>>)
Block(c, m, cov, eff, anchor) == [k |-> "block", n |-> c, m |-> m, covers |-> cov, eff |-> eff, anchor |-> anchor]
Note == Item("note", 0, "none", <<>>)

\* A saved reply of a model outside Unbound, with its reasoning or as the
\* text a block left: the saved turn still holds that reasoning.
Bound(item) == item.k \in {"step", "text"} /\ item.m \notin Unbound /\ item.m # "none"
HoldsBound(s) == \E i \in 1..Len(s) : Bound(s[i])

\* The kept items after model m's block: another model's steps lose their
\* reasoning and stay as their text.
KeptAfterBlock(s, m) ==
  [i \in 1..Len(s) |->
     IF s[i].k = "step" /\ s[i].m # m /\ Bug # "keeps_foreign_reasoning"
     THEN Item("text", s[i].n, s[i].m, <<>>) ELSE s[i]]

\* What fx sends for a saved item in a request to model m.
Wire(item, m) ==
  CASE item.k = "block" /\ (item.m = m \/ Bug = "switch_sends_block") -> item
    [] item.k = "block" -> FxSummary(item.n)
    [] item.k = "step" /\ item.m # m -> Item("text", item.n, item.m, <<>>)
    [] OTHER -> item

\* What model m's provider reads a sent item as.
Read(w, m) ==
  CASE w.k = "block" /\ w.m = m -> w.covers
    [] w.k = "block" -> << [a |-> "unreadable", n |-> w.n] >>
    [] OTHER -> << [a |-> w.k, n |-> w.n] >>

None == [state |-> "none", mode |-> "none", older |-> <<>>, kept |-> <<>>, resent |-> FALSE]

VARIABLES
  effortOf,     \* effortOf[t]: the effort turn t asked for
  updateOf,     \* updateOf[t]: the update turn t saved, 0 for none
  stale,        \* the running turn kept its steps across a compaction, so its decision is old
  ctx,          \* the saved session
  model,        \* the model every request goes to
  bound,        \* bound[s]: what step s's model read before its reasoning
  nextTurn,
  nextStep,
  open,         \* the running turn, 0 between turns
  steps,        \* replies the running turn has so far
  pending,      \* the compaction in flight, held in memory only
  compactions,
  last          \* the action that led here, for the drivers

vars == <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, pending, compactions, last>>

\* The session's first effort in s: a block keeps the one it saved, fx's
\* summary drops it, and the next user message sets it. 0 for none yet.
RECURSIVE AnchorAt(_, _)
AnchorAt(s, a) ==
  IF s = <<>> THEN a ELSE
    LET h == Head(s)
        next == CASE h.k = "block" -> h.anchor
                  [] h.k = "fx" -> 0
                  [] h.k = "user" /\ a = 0 -> effortOf[h.n]
                  [] OTHER -> a
    IN AnchorAt(Tail(s), next)

\* The effort the model runs at after s, when it ran at eff before it. After
\* a block it runs at the request's effort, the block's anchor, and after
\* fx's summary at that of the next user message; a saved update sets it.
\* trustsBlock reads a block as keeping the effort its turns set.
RECURSIVE RunsAt(_, _, _)
RunsAt(s, eff, trustsBlock) ==
  IF s = <<>> THEN eff ELSE
    LET h == Head(s)
        next == CASE h.k = "block" -> IF trustsBlock THEN h.eff ELSE h.anchor
                  [] h.k = "fx" -> 0
                  [] h.k = "user" /\ (updateOf[h.n] # 0 \/ eff = 0) -> effortOf[h.n]
                  [] OTHER -> eff
    IN RunsAt(Tail(s), next, trustsBlock)

\* The update a turn asking for e saves after history s: none when the model
\* already runs at e, or when the turn is the session's first.
Decide(s, e) ==
  LET runs == RunsAt(s, 0, Bug = "ignores_block") IN
  IF runs = 0 \/ runs = e THEN 0 ELSE e

\* What model m's provider reads for s, as far as reasoning is bound to it:
\* every item as the request writer sends it, without the update messages
\* before user messages, which bind no reasoning (round 12).
RECURSIVE Body(_, _)
Body(s, m) ==
  IF s = <<>> THEN <<>> ELSE Read(Wire(Head(s), m), m) \o Body(Tail(s), m)

\* What a step's reasoning is bound to: the request's own effort first.
Canon(s, m) == << [a |-> "effort", n |-> AnchorAt(s, 0)] >> \o Body(s, m)

\* s holds a turn whose request carries its update.
CarriesUpdates(s) == \E i \in 1..Len(s) : s[i].k = "user" /\ updateOf[s[i].n] # 0

Init ==
  /\ effortOf = [t \in 1..MaxTurns |-> 1]
  /\ updateOf = [t \in 1..MaxTurns |-> 0]
  /\ stale = FALSE
  /\ ctx = <<>>
  /\ model \in Models
  /\ bound = [s \in 1..(MaxTurns * MaxSteps) |-> <<>>]
  /\ nextTurn = 1
  /\ nextStep = 1
  /\ open = 0
  /\ steps = 0
  /\ pending = None
  /\ compactions = 0
  /\ last = "Init"

Idle == pending.state = "none"

NewTurn ==
  /\ Idle /\ open = 0 /\ nextTurn <= MaxTurns
  /\ \E e \in Efforts :
       /\ effortOf' = [effortOf EXCEPT ![nextTurn] = e]
       /\ updateOf' = [updateOf EXCEPT ![nextTurn] = Decide(ctx, e)]
  /\ stale' = FALSE
  /\ ctx' = Append(ctx, User(nextTurn))
  /\ open' = nextTurn
  /\ nextTurn' = nextTurn + 1
  /\ steps' = 0
  /\ last' = "NewTurn"
  /\ UNCHANGED <<model, bound, nextStep, pending, compactions>>

\* One request and its reply: the reasoning is written after all of it.
AddStep ==
  /\ Idle /\ open # 0 /\ steps < MaxSteps
  /\ bound' = [bound EXCEPT ![nextStep] = Canon(ctx, model)]
  /\ ctx' = Append(ctx, Step(nextStep, model))
  /\ nextStep' = nextStep + 1
  /\ steps' = steps + 1
  /\ last' = "AddStep"
  /\ UNCHANGED <<effortOf, updateOf, stale, model, nextTurn, open, pending, compactions>>

EndTurn ==
  /\ Idle /\ open # 0 /\ steps > 0
  /\ open' = 0
  /\ last' = "EndTurn"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, steps, pending, compactions>>

\* The turn ends without its final reply: fx was stopped or crashed. fx's
\* interrupted-turn projection changes only the end of what it sends, which
\* no finished request has sent: its last step goes as text, and two notes
\* that say the turn ended early follow. A turn with no step keeps its
\* message, which fx saved as the turn started
\* (`tests/tla/compaction/CompactionCancel.tla` PromptKept).
Abort ==
  /\ Idle /\ open # 0
  /\ ctx' = LET tail == ctx[Len(ctx)] IN
            IF tail.k = "user" THEN ctx \o << Note, Note >>
            ELSE SubSeq(ctx, 1, Len(ctx) - 1) \o << Item("text", tail.n, tail.m, <<>>), Note, Note >>
  /\ open' = 0
  /\ last' = "Abort"
  /\ UNCHANGED <<effortOf, updateOf, stale, model, bound, nextTurn, nextStep, steps, pending, compactions>>

SwitchModel ==
  /\ Idle /\ open = 0
  /\ \E m \in Models \ {model} : model' = m
  /\ last' = "SwitchModel"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, bound, nextTurn, nextStep, open, steps, pending, compactions>>

\* The window keeps the turns from a user message on (never part of a turn),
\* at most Keep of them, or nothing between turns, and sends the older items
\* exactly as saved, with the provider's compaction option.
KeepCompaction ==
  /\ Idle /\ compactions < MaxCompactions
  /\ \E i \in 2..(Len(ctx) + 1) :
       /\ IF i = Len(ctx) + 1 THEN open = 0 ELSE ctx[i].k = "user"
       /\ Cardinality({j \in i..Len(ctx) : ctx[j].k = "user"}) <= Keep
       /\ pending' = [state |-> "asked", mode |-> "keep",
                      older |-> SubSeq(ctx, 1, i - 1), kept |-> SubSeq(ctx, i, Len(ctx)), resent |-> FALSE]
  /\ last' = "KeepCompaction"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

\* The running turn alone does not fit: the provider gets everything fx was
\* about to send, and the turn's first message follows the block.
WholeCompaction ==
  /\ Idle /\ compactions < MaxCompactions /\ open # 0 /\ steps > 0
  /\ pending' = [state |-> "asked", mode |-> "whole", older |-> ctx, kept |-> << User(open) >>, resent |-> FALSE]
  /\ last' = "WholeCompaction"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

\* The provider answers with its block, or fails: down, refused, an empty or
\* wrong-kind reply, an oversized block, a cut-off stream. Without the
\* provider path every compaction is fx's. A request with updates that was
\* not sent again yet may also meet a fallback that refuses them (refused).
Reply ==
  /\ pending.state = "asked"
  /\ \E s \in (IF Provider /\ model \notin Unbound
               THEN {"block", "failed"} \cup (IF CarriesUpdates(pending.older) /\ ~pending.resent THEN {"refused"} ELSE {})
               ELSE {"failed"}) :
       pending' = [pending EXCEPT !.state = s]
  /\ last' = "Reply"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

\* fx sends the refused request once more, without the updates and with the
\* same effort (text_completion.zig compactWithProvider). It is the same
\* request for every step's reasoning, since the updates bind none.
Resend ==
  /\ pending.state = "refused"
  /\ pending' = [pending EXCEPT !.state = "asked", !.resent = TRUE]
  /\ last' = "Resend"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

\* Where the running turn starts in the saved session.
OpenFrom ==
  IF open = 0 \/ ~\E i \in 1..Len(ctx) : ctx[i] = User(open) THEN Len(ctx) + 1
  ELSE CHOOSE i \in 1..Len(ctx) : ctx[i] = User(open) /\ \A j \in (i + 1)..Len(ctx) : ctx[j] # User(open)

OpenMessage == IF open = 0 THEN <<>> ELSE << User(open) >>

\* Each kept turn's update, decided again against the block: the
\* "kept_redecide" defect.
KeptRedecided(kept, anchor) ==
  [u \in 1..MaxTurns |->
     IF \E j \in 1..Len(kept) : kept[j] = User(u) /\ u # open
     THEN LET earlier == {j \in 1..Len(kept) : kept[j].k = "user" /\ kept[j].n < u}
              before == IF earlier = {} THEN anchor
                        ELSE effortOf[kept[CHOOSE j \in earlier : \A i \in earlier : i <= j].n]
          IN IF before = effortOf[u] THEN 0 ELSE effortOf[u]
     ELSE updateOf[u]]

\* One commit replaces the older items: with the provider's block and the kept
\* items unchanged, or with fx's summary and the kept items, each step whose
\* reasoning a provider binds sent as text, as another model's step is: its
\* reasoning would follow a summary its model never read. When the running
\* turn alone did not fit (whole), fx keeps its message and a suffix of its
\* newest steps as text.
AsText(s) ==
  [i \in 1..Len(s) |->
     IF s[i].k = "step" /\ s[i].m \notin Unbound /\ Bug # "summary_keeps_bound"
     THEN Item("text", s[i].n, s[i].m, <<>>) ELSE s[i]]

FxKeptChoices ==
  IF pending.state = "block" THEN { <<>> }
  ELSE IF pending.mode = "whole"
  THEN IF open # 0 /\ OpenFrom < Len(ctx)
       THEN IF OpenFrom + 1 = Len(ctx)
            THEN { OpenMessage \o << ctx[Len(ctx)] >> }
            ELSE { OpenMessage \o SubSeq(ctx, k, Len(ctx)) : k \in (OpenFrom + 2)..Len(ctx) }
       ELSE { OpenMessage }
  ELSE { pending.kept }

\* What the provider read for the block: the older items, without the
\* updates when it was sent again. Planted defect resend_drops_more: the
\* resend also leaves out the first item, a message the reasoning after it
\* is bound to.
BlockCovers ==
  IF Bug = "resend_drops_more" /\ pending.resent
  THEN Body(Tail(pending.older), model)
  ELSE Body(pending.older, model)

CommittedWith(fxKept) ==
  IF pending.state = "block" THEN
    << Block(compactions + 1, model, BlockCovers, RunsAt(pending.older, 0, TRUE), AnchorAt(ctx, 0)) >> \o
    (IF pending.mode = "whole" /\ Bug = "whole_forgets_task" THEN <<>> ELSE KeptAfterBlock(pending.kept, model))
  ELSE
    << FxSummary(compactions + 1) >> \o
    (IF Bug = "fallback_keeps" THEN
       (IF pending.mode = "whole" THEN SubSeq(ctx, OpenFrom, Len(ctx)) ELSE pending.kept)
     ELSE AsText(fxKept))

\* Where the running turn's message sits in s, 0 when it is not there.
OpenAt(s) ==
  IF open # 0 /\ \E i \in 1..Len(s) : s[i] = User(open)
  THEN CHOOSE i \in 1..Len(s) : s[i] = User(open)
  ELSE 0

\* Whether s holds a step of the running turn after its message.
KeepsOwnSteps(s) == OpenAt(s) # 0 /\ \E i \in (OpenAt(s) + 1)..Len(s) : s[i].k \in {"step", "text"}

\* After a checkpoint that leaves s, a running turn with none of its own
\* steps after it decides again against what comes before its message; one
\* whose steps stay after it keeps its bytes, and its decision is stale.
\* The turns the checkpoint removed take their updates with them.
Redecides(s) == OpenAt(s) # 0 /\ ~KeepsOwnSteps(s)

UpdatesAfter(s, kept) ==
  IF Redecides(s)
  THEN [kept EXCEPT ![open] = Decide(SubSeq(s, 1, OpenAt(s) - 1), effortOf[open])]
  ELSE kept

StaleAfter(s) == IF Redecides(s) THEN FALSE ELSE stale \/ KeepsOwnSteps(s)

\* The old model refused the running turn's request, and the person picks
\* another model with an effort for it. While none of the turn's own steps
\* is in the session, the turn decides again against what comes before its
\* message, as after a checkpoint (Redecides; orchestrator.zig
\* processQueuedPromptLoop). Planted defect pick_keeps_decision: the turn
\* keeps the update it decided for the effort the pick replaced.
PickBeforeReply ==
  /\ Idle /\ Redecides(ctx)
  /\ \E m \in Models \ {model}, e \in Efforts :
       /\ model' = m
       /\ effortOf' = [effortOf EXCEPT ![open] = e]
       /\ updateOf' = IF Bug = "pick_keeps_decision" THEN updateOf
                      ELSE [updateOf EXCEPT ![open] = Decide(SubSeq(ctx, 1, OpenAt(ctx) - 1), e)]
  /\ stale' = FALSE
  /\ last' = "PickBeforeReply"
  /\ UNCHANGED <<ctx, bound, nextTurn, nextStep, open, steps, pending, compactions>>

Commit ==
  /\ pending.state \in {"block", "failed"}
  /\ \E fxKept \in FxKeptChoices :
       LET next == CommittedWith(fxKept)
           kept == IF Bug = "kept_redecide" /\ pending.state = "block"
                   THEN KeptRedecided(pending.kept, AnchorAt(ctx, 0)) ELSE updateOf
       IN /\ ctx' = next
          /\ updateOf' = UpdatesAfter(next, kept)
          /\ stale' = StaleAfter(next)
  /\ pending' = None
  /\ compactions' = compactions + 1
  /\ last' = "Commit"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, open, steps>>

\* A request of the running turn carries the block its model wrote, and the
\* provider refuses it: a route that cannot read the block, such as an AI
\* Gateway fallback without on-demand compaction. fx drops the block for its
\* own exact text of the same turns, which it keeps beside the block, so no
\* model is asked and nothing can fail. Every item after it stays, each step
\* whose reasoning a provider binds sent as text, as after fx's own summary
\* (AsText). fx saves that like any compaction and the request goes again
\* (`src/core/compactor/compactor.zig`, Request.drop_block). Planted defect
\* drop_keeps_kept: fx swaps only the block for its text and keeps the items
\* after it with their reasoning.
DropBlock ==
  /\ Idle /\ open # 0 /\ compactions < MaxCompactions
  /\ Len(ctx) > 0 /\ ctx[1].k = "block" /\ ctx[1].m = model
  /\ LET dropped == << FxSummary(compactions + 1) >> \o
                    (IF Bug = "drop_keeps_kept" THEN Tail(ctx) ELSE AsText(Tail(ctx)))
     IN /\ ctx' = dropped
        /\ updateOf' = UpdatesAfter(dropped, updateOf)
        /\ stale' = StaleAfter(dropped)
  /\ compactions' = compactions + 1
  /\ last' = "DropBlock"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, open, steps, pending>>

\* fx exits before the commit: nothing was saved.
Crash ==
  /\ pending.state # "none"
  /\ pending' = None
  /\ last' = "Crash"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

Next ==
  \/ NewTurn \/ AddStep \/ EndTurn \/ Abort \/ SwitchModel \/ PickBeforeReply
  \/ KeepCompaction \/ WholeCompaction \/ Reply \/ Resend \/ Commit \/ Crash
  \/ DropBlock

Spec == Init /\ [][Next]_vars /\ WF_vars(Reply) /\ WF_vars(Resend) /\ WF_vars(Commit)

\* The items of the running turn among `kept`, the newest items of ctx.
OpenKept(kept) == IF open = 0 \/ OpenFrom > Len(ctx) THEN 0 ELSE Len(ctx) - OpenFrom + 1

\* An older fx's commit of fx's own summary, on any model: it kept the kept
\* items whatever they held, the running turn's steps among them. The
\* summary records how many items it kept, as a resume counts them from the
\* log: every item saved before the summary's line, the running turn's too
\* (`src/core/session/session_adapter.zig` KeptTurns). A running turn on a
\* model that binds goes on in that older fx, whose later steps follow the
\* summary they were written after; the model ends it there, so the next
\* request is the resumed fx's.
TodayCommit ==
  /\ pending.state = "failed" /\ pending.mode = "keep"
  /\ LET kept == << Item("fx", compactions + 1, "none",
                         << Len(pending.kept) - (IF Bug = "count_misses_open_turn" THEN OpenKept(pending.kept) ELSE 0) >>) >>
                 \o pending.kept
     IN /\ ctx' = kept
        /\ updateOf' = UpdatesAfter(kept, updateOf)
        /\ stale' = StaleAfter(kept)
  /\ open' = IF model \in Unbound THEN open ELSE 0
  /\ pending' = None
  /\ compactions' = compactions + 1
  /\ last' = "TodayCommit"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, steps>>

\* The items the newest summary kept, when it says how many: every commit
\* replaces the whole prefix, so the summary is the first item. An aborted
\* turn can leave fewer items than it counted.
KeptBySummary ==
  IF Len(ctx) > 0 /\ ctx[1].k = "fx" /\ ctx[1].covers # <<>>
  THEN SubSeq(ctx, 2, IF 1 + ctx[1].covers[1] < Len(ctx) THEN 1 + ctx[1].covers[1] ELSE Len(ctx))
  ELSE <<>>

NeedsRefold == open # 0 /\ steps = 0 /\ HoldsBound(KeptBySummary)

\* A turn on such a session writes fx's summary again before its first
\* request: no turn stays after it, only the running turn's first message.
\* The summarized turns' updates go with them, and the turn decides again
\* after the summary, as after any of fx's summaries (D106).
Refold ==
  /\ Idle /\ NeedsRefold /\ compactions < MaxCompactions
  /\ LET refolded == << FxSummary(compactions + 1) >> \o
                     (IF Bug = "refold_keeps_bound" THEN SubSeq(ctx, 2, Len(ctx)) ELSE OpenMessage)
     IN /\ ctx' = refolded
        /\ updateOf' = UpdatesAfter(refolded, updateOf)
        /\ stale' = StaleAfter(refolded)
  /\ compactions' = compactions + 1
  /\ last' = "Refold"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, open, steps, pending>>

\* No other compaction starts on such a session before the refold: a model
\* that binds compacts only at a turn's first request, where the refold
\* comes first, and fx's summary keeps no bound step raw (AsText), as the
\* refold does not either. A PreCompact hook can block the
\* refold: the turn then ends before its first request (Abort) and sends
\* nothing (`src/core/agent/runtime/orchestrator.zig`,
\* CompactionBlockedByHook). Planted defect blocked_refold_sends sends the
\* step anyway.
RefoldNext ==
  \/ NewTurn \/ (AddStep /\ (~NeedsRefold \/ Bug = "blocked_refold_sends")) \/ EndTurn \/ Abort \/ SwitchModel
  \/ (KeepCompaction \/ WholeCompaction) /\ ~HoldsBound(KeptBySummary)
  \/ Reply \/ Resend \/ Commit \/ TodayCommit \/ Refold \/ Crash

RefoldSpec == Init /\ [][RefoldNext]_vars /\ WF_vars(Reply) /\ WF_vars(Resend) /\ WF_vars(Commit) /\ WF_vars(Refold)

\* The behaviors tests/tla/drivers/compaction/provider.test.ts forces on a
\* built fx. A compaction that keeps turns starts at a turn's first request
\* and cuts right after a step, which the driver makes large. A whole-turn
\* compaction follows a step the driver makes large. A turn ends on its final
\* reply. A crash happens while the provider writes its block, and that turn
\* then ends.
DriveNext ==
  \/ NewTurn
  \/ AddStep /\ last # "Crash"
  \/ EndTurn /\ last = "AddStep"
  \/ Abort /\ last = "Crash"
  \/ SwitchModel
  \/ KeepCompaction /\ last = "NewTurn" /\ open # 0 /\ steps = 0
       /\ pending'.older # <<>> /\ pending'.older[Len(pending'.older)].k = "step"
  \/ WholeCompaction /\ last = "AddStep"
  \/ Reply
  \/ Commit
  \/ Crash /\ pending.state = "asked"

DriveSpec == Init /\ [][DriveNext]_vars

TypeOK ==
  /\ model \in Models
  /\ Unbound \subseteq Models
  /\ nextTurn \in 1..(MaxTurns + 1)
  /\ nextStep \in 1..(MaxTurns * MaxSteps + 1)
  /\ open \in 0..MaxTurns
  /\ compactions \in 0..MaxCompactions
  /\ pending.state \in {"none", "asked", "refused", "block", "failed"}

NoDroppedReasoning ==
  \A i \in 1..Len(ctx) :
    (ctx[i].k = "step" /\ ctx[i].m = model /\ model \notin Unbound) =>
      Canon(SubSeq(ctx, 1, i - 1), model) = bound[ctx[i].n]

\* A finished turn's saved update never changes, so every later request
\* sends that turn with the bytes it went out with (D106).
FinishedUpdatesStay ==
  [][\A t \in 1..MaxTurns : (t < nextTurn /\ t # open) => updateOf'[t] = updateOf[t]]_vars

\* Every request sends each step the model reads with its reasoning after
\* exactly what it read before writing it. A session an older fx saved can
\* break NoDroppedReasoning between requests; only what is sent counts.
SentAfterRead == [][(last' = "AddStep") => NoDroppedReasoning]_vars

\* No request sends a block to a model that did not write it.
Readable ==
  \A i \in 1..Len(ctx) : LET w == Wire(ctx[i], model) IN w.k = "block" => w.m = model

\* The running turn's model runs at the effort it asked for, unless the
\* turn kept its steps across a compaction (stale).
RunsAsAsked ==
  (open # 0 /\ pending.state = "none" /\ ~stale /\ \E i \in 1..Len(ctx) : ctx[i] = User(open)) =>
    RunsAt(ctx, 0, FALSE) = effortOf[open]

\* The running turn's first message stays in what fx sends.
TaskKept ==
  (open # 0 /\ pending.state = "none") => \E i \in 1..Len(ctx) : ctx[i] = User(open)

\* Every compaction that starts ends: committed, or dropped by a crash.
CompactionFinishes == (pending.state # "none") ~> (pending.state = "none")
=============================================================================
