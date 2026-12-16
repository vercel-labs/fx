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
(* the provider fails, fx writes its own summary and keeps no turn or step *)
(* after it, only the running turn's first message. A block one model      *)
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
(* checkpoint decides again. One whose steps the block keeps keeps its     *)
(* bytes, and its decision can be old (stale). One effort in Efforts means *)
(* no update ever. A finished turn's saved update never changes            *)
(* (FinishedUpdatesStay), so a kept turn keeps its bytes.                  *)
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
(* summary (D106). It also resumes sessions an older fx saved with a block *)
(* that its own model cannot read (TodayUnreadableBlock, FXC-4524): every  *)
(* request reads that block as fx's summary of the same turns, so a turn   *)
(* on it refolds the bound turns kept after it the same way, and no        *)
(* request sends the block (SentReadable).                                 *)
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
\* A block an older fx saved that model m cannot read back, which kept the
\* newest kept items raw after it.
UnreadableBlock(c, m, kept) == Item("unreadable", c, m, << kept >>)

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
    [] item.k = "unreadable" /\ Bug = "sends_unreadable_block" -> item
    [] item.k = "unreadable" -> FxSummary(item.n)
    [] item.k = "step" /\ item.m # m -> Item("text", item.n, item.m, <<>>)
    [] OTHER -> item

\* What model m's provider reads a sent item as.
Read(w, m) ==
  CASE w.k = "block" /\ w.m = m -> w.covers
    [] w.k = "block" -> << [a |-> "unreadable", n |-> w.n] >>
    [] w.k = "unreadable" -> << [a |-> "unreadable", n |-> w.n] >>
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
                  [] h.k \in {"fx", "unreadable"} -> 0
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
                  [] h.k \in {"fx", "unreadable"} -> 0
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
\* items unchanged, or with fx's summary and only the running turn's message.
\* fx's summary written by a model in Unbound keeps the kept items when none
\* of them is bound.
FxKeeps ==
  /\ pending.mode = "keep" /\ model \in Unbound
  /\ (Bug = "summary_keeps_bound" \/ ~HoldsBound(pending.kept))

\* What the provider read for the block: the older items, without the
\* updates when it was sent again. Planted defect resend_drops_more: the
\* resend also leaves out the first item, a message the reasoning after it
\* is bound to.
BlockCovers ==
  IF Bug = "resend_drops_more" /\ pending.resent
  THEN Body(Tail(pending.older), model)
  ELSE Body(pending.older, model)

Committed ==
  IF pending.state = "block" THEN
    << Block(compactions + 1, model, BlockCovers, RunsAt(pending.older, 0, TRUE), AnchorAt(ctx, 0)) >> \o
    (IF pending.mode = "whole" /\ Bug = "whole_forgets_task" THEN <<>> ELSE KeptAfterBlock(pending.kept, model))
  ELSE
    << FxSummary(compactions + 1) >> \o
    (IF Bug = "fallback_keeps" THEN
       (IF pending.mode = "whole" THEN SubSeq(ctx, OpenFrom, Len(ctx)) ELSE pending.kept)
     ELSE IF FxKeeps THEN pending.kept
     ELSE OpenMessage)

\* Where the running turn's message sits in s, 0 when it is not there.
OpenAt(s) ==
  IF open # 0 /\ \E i \in 1..Len(s) : s[i] = User(open)
  THEN CHOOSE i \in 1..Len(s) : s[i] = User(open)
  ELSE 0

\* Whether s holds a step of the running turn after its message.
KeepsOwnSteps(s) == OpenAt(s) # 0 /\ \E i \in (OpenAt(s) + 1)..Len(s) : s[i].k = "step"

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

Commit ==
  /\ pending.state \in {"block", "failed"}
  /\ ctx' = Committed
  /\ LET kept == IF Bug = "kept_redecide" /\ pending.state = "block"
                 THEN KeptRedecided(pending.kept, AnchorAt(ctx, 0)) ELSE updateOf
     IN updateOf' = UpdatesAfter(Committed, kept)
  /\ stale' = StaleAfter(Committed)
  /\ pending' = None
  /\ compactions' = compactions + 1
  /\ last' = "Commit"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, open, steps>>

\* fx exits before the commit: nothing was saved.
Crash ==
  /\ pending.state # "none"
  /\ pending' = None
  /\ last' = "Crash"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>

Next ==
  \/ NewTurn \/ AddStep \/ EndTurn \/ Abort \/ SwitchModel
  \/ KeepCompaction \/ WholeCompaction \/ Reply \/ Resend \/ Commit \/ Crash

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

\* An fx from before FXC-4524 took a reply that was not a whole block of its
\* model's provider, such as the other provider's block or Claude's block
\* over blank text, as the block, and kept the newest items raw after it, as
\* after any block. The model refused every request that sent it, so the
\* turn ended. The block records how many items it kept, as a resume counts
\* them from the log.
TodayUnreadableBlock ==
  /\ pending.state = "failed" /\ pending.mode = "keep" /\ Provider /\ model \notin Unbound
  /\ LET saved == << UnreadableBlock(compactions + 1, model, Len(pending.kept)) >> \o KeptAfterBlock(pending.kept, model)
     IN /\ ctx' = saved
        /\ updateOf' = UpdatesAfter(saved, updateOf)
        /\ stale' = StaleAfter(saved)
  /\ open' = 0
  /\ pending' = None
  /\ compactions' = compactions + 1
  /\ last' = "TodayUnreadableBlock"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, steps>>

\* The items the newest summary kept, when it says how many: every commit
\* replaces the whole prefix, so the summary is the first item. An aborted
\* turn can leave fewer items than it counted. Requests read a block its
\* model cannot read as fx's summary (`src/core/agent/runtime/orchestrator.zig`
\* readableProviderBlocks); planted defect sends_unreadable_block sends it
\* as it was saved.
ReadsAsFxSummary(item) ==
  item.k = "fx" \/ (item.k = "unreadable" /\ Bug # "sends_unreadable_block")

KeptBySummary ==
  IF Len(ctx) > 0 /\ ReadsAsFxSummary(ctx[1]) /\ ctx[1].covers # <<>>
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
\* comes first, and a summary between turns on a model in Unbound keeps no
\* bound turn (FxKeeps), as the refold does. A PreCompact hook can block the
\* refold: the turn then ends before its first request (Abort) and sends
\* nothing (`src/core/agent/runtime/orchestrator.zig`,
\* CompactionBlockedByHook). Planted defect blocked_refold_sends sends the
\* step anyway.
RefoldNext ==
  \/ NewTurn \/ (AddStep /\ (~NeedsRefold \/ Bug = "blocked_refold_sends")) \/ EndTurn \/ Abort \/ SwitchModel
  \/ (KeepCompaction \/ WholeCompaction) /\ ~HoldsBound(KeptBySummary)
  \/ Reply \/ Resend \/ Commit \/ TodayCommit \/ TodayUnreadableBlock \/ Refold \/ Crash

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

\* No request sends a block that its own model cannot read.
SentReadable ==
  [][(last' = "AddStep") => \A i \in 1..Len(ctx) : Wire(ctx[i], model).k # "unreadable"]_vars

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
