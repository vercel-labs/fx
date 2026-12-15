------------------------------ MODULE RefusedBlock ------------------------------
(***************************************************************************)
(* A provider refuses a compaction block that it wrote, at any later       *)
(* request: the block went bad (`compaction_signature_invalid`, or a block *)
(* the provider no longer reads), FXC-4525. Today the turn fails, and      *)
(* every later request to that model sends the same block and fails too:   *)
(* after a restart, and after a switch back from another model, which reads *)
(* fx's text in place of the block.                                        *)
(*                                                                         *)
(* fx heals the session by itself, with no question for the person: when   *)
(* the provider refuses a request that carries a block, fx writes its own  *)
(* summary in place of everything before the running turn, once for the    *)
(* request, saves it like any compaction, and sends the request again      *)
(* (`src/core/agent/runtime/orchestrator.zig`, the step's recovery). The   *)
(* summary keeps only the running turn's first message after it, as fx's   *)
(* own summary on a model that binds its reasoning always does, so no      *)
(* step's reasoning follows a prefix its model never read. Tools that ran  *)
(* do not run again: a refused request wrote no step, and the resend is    *)
(* the same request.                                                       *)
(*                                                                         *)
(* Recovery picks the design: "none" is fx today, "any" (design a) heals   *)
(* after any refusal of a request that carries a block, and "known"        *)
(* (design b) only after a refusal fx can tell names the block, which      *)
(* needs a provider whose error fx reads (Tells). Other adds refusals that *)
(* have nothing to do with the block: design a then writes one summary it  *)
(* did not need, and the resend fails as the request did, once.            *)
(*                                                                         *)
(* HealsBlock: a refusal of a bad block never ends the turn before fx      *)
(* heals it once, unless fx crashes. NeverSendsHandled: no request sends a *)
(* block fx healed from, across turns, crashes and model switches.         *)
(* BoundedRecovery: one healing per request. SentAfterRead and TaskKept    *)
(* from ProviderCompaction still hold.                                     *)
(***************************************************************************)
EXTENDS ProviderCompaction

CONSTANTS
  Recovery,  \* "none" (today), "any" (design a), or "known" (design b)
  Tells,     \* the provider's refusal names the block in a form fx reads
  Other      \* a request can also be refused for a reason unrelated to blocks

VARIABLES
  bad,         \* blocks the provider refuses from now on
  refusal,     \* "none", "block", or "other": the newest request was refused (memory)
  recovered,   \* the running request was healed once already (memory)
  recoveries,  \* healings of the running request, for BoundedRecovery
  handled,     \* blocks fx healed from and saved
  skip         \* blocks planted defect memory_only leaves out of requests (memory)

newVars == <<bad, refusal, recovered, recoveries, handled, skip>>
allVars == <<vars, newVars>>

\* What fx sends for a saved item: the defect memory_only drops a healed
\* block from the requests of the same process only.
WireR(item, m) == IF item.k = "block" /\ item.n \in skip THEN FxSummary(item.n) ELSE Wire(item, m)

\* The blocks a request to the current model sends.
SentBlocks == {ctx[i].n : i \in {j \in 1..Len(ctx) : WireR(ctx[j], model).k = "block"}}
SendsBlock == SentBlocks # {}
SendsBad == SentBlocks \cap bad # {}

\* A compaction request sends the older items as saved, so the provider
\* refuses it too when they hold a bad block of its own.
OlderSendsBad ==
  \E i \in 1..Len(pending.older) :
    pending.older[i].k = "block" /\ pending.older[i].m = model /\ pending.older[i].n \in bad

RInit ==
  /\ Init
  /\ bad = {}
  /\ refusal = "none"
  /\ recovered = FALSE
  /\ recoveries = 0
  /\ handled = {}
  /\ skip = {}

\* The provider stops reading a block that it wrote.
BlockGoesBad ==
  /\ \E i \in 1..Len(ctx) : ctx[i].k = "block" /\ ctx[i].n \notin bad /\ bad' = bad \cup {ctx[i].n}
  /\ last' = "BlockGoesBad"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, pending, compactions>>
  /\ UNCHANGED <<refusal, recovered, recoveries, handled, skip>>

\* A request the provider answers: one step.
RStep ==
  /\ refusal = "none" /\ ~SendsBad
  /\ AddStep
  /\ recovered' = FALSE /\ recoveries' = 0
  /\ UNCHANGED <<bad, refusal, handled, skip>>

\* A request the provider refuses: it sends a bad block, or (Other) the
\* request is refused for another reason. No step is written.
Refused ==
  /\ Idle /\ open # 0 /\ steps < MaxSteps /\ refusal = "none"
  /\ \/ SendsBad /\ refusal' = "block"
     \/ Other /\ refusal' = "other"
  /\ last' = "Refused"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, pending, compactions>>
  /\ UNCHANGED <<bad, recovered, recoveries, handled, skip>>

\* Whether fx heals this refusal. Planted defect recover_again heals every
\* refusal, the same request's again too, with or without a block.
CanRecover ==
  /\ refusal # "none"
  /\ IF Bug = "recover_again" THEN TRUE
     ELSE /\ ~recovered
          /\ CASE Recovery = "any" -> SendsBlock
               [] Recovery = "known" -> refusal = "block" /\ Tells
               [] OTHER -> FALSE

\* fx's own summary in place of everything before the running turn, saved,
\* with only the turn's first message after it. Planted defects:
\* recover_keeps_kept keeps the items after the block raw, recover_forgets_task
\* drops the turn's message, and memory_only leaves the session as saved and
\* only drops the block from this process's requests.
Healed ==
  << FxSummary(compactions + 1) >> \o
  (IF Bug = "recover_keeps_kept" /\ Len(ctx) > 0 /\ ctx[1].k = "block" THEN Tail(ctx)
   ELSE IF Bug = "recover_forgets_task" THEN << >>
   ELSE OpenMessage)

Recover ==
  /\ CanRecover
  /\ IF Bug = "memory_only"
     THEN /\ skip' = skip \cup SentBlocks
          /\ UNCHANGED <<ctx, updateOf, stale, compactions>>
     ELSE /\ ctx' = Healed
          /\ updateOf' = UpdatesAfter(Healed, updateOf)
          /\ stale' = StaleAfter(Healed)
          /\ compactions' = compactions + 1
          /\ UNCHANGED skip
  /\ handled' = handled \cup SentBlocks
  /\ refusal' = "none" /\ recovered' = TRUE /\ recoveries' = recoveries + 1
  /\ last' = "Recover"
  /\ UNCHANGED <<effortOf, model, bound, nextTurn, nextStep, open, steps, pending, bad>>

\* fx cannot heal the refusal, or healed this request once already: the turn
\* ends as a failed turn does, with the notes that say it ended early.
FailTurn ==
  /\ refusal # "none" /\ ~CanRecover
  /\ ctx' = LET tail == ctx[Len(ctx)] IN
            IF tail.k = "user" THEN ctx \o << Note, Note >>
            ELSE SubSeq(ctx, 1, Len(ctx) - 1) \o << Item("text", tail.n, tail.m, <<>>), Note, Note >>
  /\ open' = 0
  /\ refusal' = "none" /\ recovered' = FALSE /\ recoveries' = 0
  /\ last' = "FailTurn"
  /\ UNCHANGED <<effortOf, updateOf, stale, model, bound, nextTurn, nextStep, steps, pending, compactions>>
  /\ UNCHANGED <<bad, handled, skip>>

\* fx exits: what it held in memory is gone, what it saved stays.
CrashR ==
  /\ (pending.state # "none" \/ refusal # "none")
  /\ pending' = None
  /\ refusal' = "none" /\ recovered' = FALSE /\ recoveries' = 0 /\ skip' = {}
  /\ last' = "Crash"
  /\ UNCHANGED <<effortOf, updateOf, stale, ctx, model, bound, nextTurn, nextStep, open, steps, compactions>>
  /\ UNCHANGED <<bad, handled>>

\* The provider writes no block over a bad block of its own.
ReplyR == Reply /\ (pending'.state = "block" => ~OlderSendsBad)

RNext ==
  \/ (NewTurn \/ EndTurn \/ Abort \/ SwitchModel \/ KeepCompaction \/ WholeCompaction \/ Resend \/ Commit)
       /\ refusal = "none" /\ UNCHANGED newVars
  \/ ReplyR /\ UNCHANGED newVars
  \/ RStep \/ Refused \/ Recover \/ FailTurn \/ BlockGoesBad \/ CrashR

RSpec == RInit /\ [][RNext]_allVars

\* The behaviors tests/tla/drivers/compaction/refused.test.ts forces on a
\* built fx: a compaction that keeps turns starts at a turn's first request
\* and cuts right after a step, the provider writes its block, the block goes
\* bad only between turns, and fx crashes only while it writes the summary
\* that heals a refusal; that turn then ends.
RDriveNext ==
  \/ NewTurn /\ refusal = "none" /\ UNCHANGED newVars
  \/ RStep /\ last # "Crash"
  \/ EndTurn /\ last = "AddStep" /\ refusal = "none" /\ UNCHANGED newVars
  \/ Abort /\ last = "Crash" /\ UNCHANGED newVars
  \/ SwitchModel /\ refusal = "none" /\ UNCHANGED newVars
  \/ KeepCompaction /\ last = "NewTurn" /\ open # 0 /\ steps = 0
       /\ pending'.older # <<>> /\ pending'.older[Len(pending'.older)].k = "step"
       /\ refusal = "none" /\ UNCHANGED newVars
  \/ ReplyR /\ pending'.state = "block" /\ UNCHANGED newVars
  \/ Commit /\ refusal = "none" /\ UNCHANGED newVars
  \/ BlockGoesBad /\ open = 0
  \/ Refused /\ last # "Crash"
  \/ Recover \/ FailTurn
  \/ CrashR /\ refusal # "none"

RDriveSpec == RInit /\ [][RDriveNext]_allVars

HealsBlock == [][(refusal = "block" /\ ~recovered) => (last' \in {"Recover", "Crash"})]_allVars

NeverSendsHandled == [][(last' \in {"AddStep", "Refused"}) => (SentBlocks \cap handled = {})]_allVars

BoundedRecovery == recoveries <= 1
=============================================================================
