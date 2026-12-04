--------------------------- MODULE HistoryReadBack ---------------------------
(***************************************************************************)
(* The history fx sends, live and after a reload, after any mix of turns,  *)
(* tool steps, compactions, crashes, continuations, give-ups, and failed   *)
(* turns (`src/core/session/session_adapter.zig`: `commitCompaction`,      *)
(* `setContinuesYielded`, `endFailedContinuation`, `restoreFrom`,          *)
(* `replay`; `src/acp/prompt.zig` `returnStoppedTurn`).                    *)
(*                                                                         *)
(* fx builds the history twice: in memory while the session runs, and from *)
(* the log on a reload. A compaction line says where the history starts    *)
(* after its summary: the first kept turn (`keep_from_turn`) and how many  *)
(* of its steps the summary covers (`keep_tool_steps`, D87). fx gives up a *)
(* continuation of a stopped turn when its save fails or it ends in an     *)
(* error: the continuation drops out, and the stopped turn comes back as   *)
(* fx took it. After a compaction inside the continuation, that moves the  *)
(* history start with no new compaction.                                   *)
(*                                                                         *)
(* A step is one finished tool step, named by a number. A history turn is  *)
(* the number fx gives it (an extends chain's first turn, RULES R1.8), its *)
(* steps as fx's history holds them, and whether it stopped. A summary is  *)
(* named by its compaction line.                                           *)
(*                                                                         *)
(* Design selects how the history start after a give-up is kept:          *)
(*   "current"    fx at #3382: memory drops its cut when a compaction cut  *)
(*                the chain, the reader works out the stopped turn from    *)
(*                the log (`givenUpStoppedTurn`), and a continuation joins *)
(*                whatever turn the reader holds, which the next turn's    *)
(*                first piece ends, even in a turn fx then drops           *)
(*   "a"          the give-up writes the start fx's history now has into   *)
(*                the given-up turn, in the write that closes it; memory   *)
(*                takes back the cut it had when the continuation began,   *)
(*                and the reader takes the start from that line when the   *)
(*                turn that holds the newest compaction has one. A turn    *)
(*                that continues nothing ends the reader's wait for a      *)
(*                stopped turn only at its own end when it stays, so a     *)
(*                turn fx drops, and a compaction line, leave the stopped  *)
(*                turn waiting, as fx's history does                       *)
(*   "a_restated" the give-up writes that start as a new compaction line   *)
(*                with the same summary, after the close                   *)
(*   "b"          memory reads its history back from the log after a       *)
(*                give-up, and the reader works out the stopped chain and  *)
(*                the cut it had before the continuation from the log      *)
(* and the rest are planted bugs.                                          *)
(*                                                                         *)
(* IdleCompactAfterStop lets a compaction run between turns while the      *)
(* newest turn is a stopped one, before it is continued. FailedRequests    *)
(* lets a turn's model request fail and write its `model_call` record, as *)
(* every request does, before fx drops the turn.                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS MaxTurns, MaxSteps, MaxCompactions, CompactOutside, IdleCompactAfterStop,
          FailedRequests, StaleCloses, Rewrites, Design

Designs == {"current", "a", "a_restated", "b",
            "a_no_pre_cut", "a_log_number", "a_no_pending", "a_by_number",
            "a_number_only", "a_pieces_only", "a_one_turn", "b_no_pre_cut",
            "a_hold_unflushed", "a_inner_sinks"}
ASSUME Design \in Designs
ASSUME {CompactOutside, IdleCompactAfterStop, FailedRequests, StaleCloses, Rewrites} \subseteq BOOLEAN

DesignA == Design \in {"a", "a_no_pre_cut", "a_log_number", "a_no_pending", "a_by_number",
                       "a_number_only", "a_pieces_only", "a_one_turn",
                       "a_hold_unflushed", "a_inner_sinks"}
DesignB == Design \in {"b", "b_no_pre_cut"}
(* A continuation's marker names the turn it continues, and the reader     *)
(* joins only the held turn of that number. fx does not: with the wait     *)
(* below, joining whatever turn is held reaches the same states.           *)
ByNumber == Design \in {"a_by_number", "a_number_only"}
(* A turn that continues nothing ends the reader's wait only when it ends  *)
(* and stays, as it joins fx's history only then: a turn fx drops, and a   *)
(* compaction line, leave the stopped turn waiting, as fx's history keeps  *)
(* it. The replay fix is the same for designs A and B.                     *)
Deferred == Design \in {"a", "a_no_pre_cut", "a_log_number", "a_no_pending", "a_by_number",
                        "a_one_turn", "b", "b_no_pre_cut", "a_hold_unflushed", "a_inner_sinks"}
DeferPieces == Deferred \/ Design = "a_pieces_only"

NoTrim == [keep |-> 0, cut |-> 0]
NoTurn == [num |-> 0, steps |-> <<>>, stopped |-> FALSE]
NoOpen == [t |-> 0, cont |-> "none", num |-> 0]
NoGiveUp == [turn |-> NoTurn, chainCut |-> FALSE, preCut |-> FALSE, hops |-> 0]

Line(k, t, cont, s, how, keep, cut, of) ==
  [k |-> k, t |-> t, cont |-> cont, s |-> s, how |-> how, keep |-> keep, cut |-> cut, of |-> of]
Start(t, cont, of) == Line("start", t, cont, 0, "", 0, 0, of)
StepLine(t, s) == Line("step", t, "", s, "", 0, 0, 0)
RecordLine(t) == Line("record", t, "", 0, "", 0, 0, 0)
End(t, how) == Line("end", t, "", 0, how, 0, 0, 0)
Compacted(t, keep, cut) == Line("compacted", t, "", 0, "", keep, cut, 0)
GivenUp(t, keep, cut) == Line("givenup", t, "", 0, "", keep, cut, 0)

VARIABLES
  log,         \* the session log
  live,        \* fx's history in memory: summary, turns, and its cut (`trim`)
  open,        \* the open log turn, its format, and its number in the history
  view,        \* the open turn's steps as fx's history holds them
  taken,       \* while continuing: the stopped turn fx took out of its history
  from,        \* while continuing: the number of the chain it continues (`continuation.from`)
  pre,         \* while continuing: fx's cut when the continuation began (`continuation.trim`)
  cutChain,    \* while continuing: a compaction cut its chain (the old `continued_cut`, for the current-* configs)
  stale,       \* a give-up's close did not reach the log; the next write closes it
  pending,     \* the lines that close writes
  turns,       \* log turns started
  steps,       \* steps run
  compactions, \* compactions run
  gaveUp       \* the give-up the last action made, for the checks

vars == <<log, live, open, view, taken, from, pre, cutChain, stale, pending,
          turns, steps, compactions, gaveUp>>

Last(s) == s[Len(s)]
DropFirst(s, c) == SubSeq(s, c + 1, Len(s))

(* A cut applies only to the first kept turn. *)
Eff(trim, ts) == IF Len(ts) > 0 /\ trim.keep = ts[1].num /\ trim.cut > 0 THEN trim ELSE NoTrim

HasStart(lg, t) == \E i \in 1..Len(lg) : lg[i].k = "start" /\ lg[i].t = t
StartIdx(lg, t) ==
  IF HasStart(lg, t) THEN CHOOSE i \in 1..Len(lg) : lg[i].k = "start" /\ lg[i].t = t ELSE 0
EndHow(lg, t) ==
  IF \E i \in 1..Len(lg) : lg[i].k = "end" /\ lg[i].t = t
  THEN lg[CHOOSE i \in 1..Len(lg) : lg[i].k = "end" /\ lg[i].t = t].how
  ELSE "open"

CompactedLines(lg) == {i \in 1..Len(lg) : lg[i].k = "compacted"}
NewestCompaction(lg) ==
  IF CompactedLines(lg) = {} THEN 0
  ELSE CHOOSE i \in CompactedLines(lg) : \A j \in CompactedLines(lg) : j <= i

(* `givenUpStoppedTurn`, back from a turn's start: the newest end of a turn *)
(* that was not superseded, when a crash made it.                          *)
EndsBefore(lg, x) == {i \in 1..(x - 1) : lg[i].k = "end" /\ lg[i].how # "superseded"}
StoppedBefore(lg, x) ==
  IF EndsBefore(lg, x) = {} THEN 0
  ELSE LET i == CHOOSE i \in EndsBefore(lg, x) : \A j \in EndsBefore(lg, x) : j <= i
       IN IF lg[i].how = "crash" THEN lg[i].t ELSE 0

GaveUpTurn(lg, t) ==
  /\ t # 0
  /\ HasStart(lg, t)
  /\ EndHow(lg, t) = "superseded"
  /\ lg[StartIdx(lg, t)].cont # "none"

(* Design B's reader: the chain a stopped log turn belongs to. *)
RECURSIVE ChainRoot(_, _)
ChainRoot(lg, s) ==
  IF s = 0 THEN 0
  ELSE IF lg[StartIdx(lg, s)].cont = "extends"
       THEN LET r == ChainRoot(lg, StoppedBefore(lg, StartIdx(lg, s))) IN IF r = 0 THEN s ELSE r
       ELSE s

BaseStart(lg) ==
  LET l == NewestCompaction(lg)
  IN IF l = 0 THEN NoTrim ELSE [keep |-> lg[l].keep, cut |-> lg[l].cut]

(* Design B's reader: the start of the log before the given-up turn began. *)
RECURSIVE StartB(_)
StartB(lg) ==
  LET l == NewestCompaction(lg)
      base == BaseStart(lg)
  IN IF l = 0 THEN base
     ELSE LET t == lg[l].t
          IN IF ~GaveUpTurn(lg, t) THEN base
             ELSE LET r == ChainRoot(lg, StoppedBefore(lg, StartIdx(lg, t)))
                      p == StartB(SubSeq(lg, 1, StartIdx(lg, t) - 1))
                  IN IF r # 0 /\ base.keep \in {0, t, r}
                     THEN [keep |-> r, cut |-> IF Design = "b" /\ p.keep = r THEN p.cut ELSE 0]
                     ELSE base

(* The log turn that ends continuation t: a turn that closed as          *)
(* superseded with no start, followed by a turn that opens with the        *)
(* marker, goes on in that turn, as a write that read back changed writes  *)
(* it again (`Rewrite`) and as replay joins it (`Source.givenUpStart`).    *)
NextStart(lg, i) ==
  LET later == {j \in (i + 1)..Len(lg) : lg[j].k = "start"}
  IN IF later = {} THEN 0 ELSE CHOOSE j \in later : \A x \in later : j <= x
RECURSIVE Carried(_, _, _)
Carried(lg, t, d) ==
  LET ends == {i \in 1..Len(lg) : lg[i].k = "end" /\ lg[i].t = t /\ lg[i].how = "superseded"}
      e == IF ends = {} THEN 0 ELSE CHOOSE i \in ends : TRUE
      n == IF e = 0 THEN 0 ELSE NextStart(lg, e)
  IN IF d = 0 \/ n = 0 \/ lg[n].cont = "none" \/ \E j \in 1..Len(lg) : lg[j].k = "givenup" /\ lg[j].t = t
     THEN t ELSE Carried(lg, lg[n].t, d - 1)

(* Planted defect a_one_turn: the read looks for the give-up only in the   *)
(* compaction line's own log turn.                                         *)
FactsOf(lg, l) ==
  LET t == IF Design = "a_one_turn" THEN lg[l].t ELSE Carried(lg, lg[l].t, MaxTurns)
  IN {j \in (l + 1)..Len(lg) : lg[j].k = "givenup" /\ lg[j].t = t}

(* Where the reader starts the history after the summary. *)
ReadStart(lg) ==
  LET l == NewestCompaction(lg)
      base == BaseStart(lg)
  IN IF l = 0 THEN base
     ELSE IF DesignA
          THEN IF lg[l].t # 0 /\ FactsOf(lg, l) # {}
               THEN LET j == CHOOSE j \in FactsOf(lg, l) : TRUE
                    IN [keep |-> lg[j].keep, cut |-> lg[j].cut]
               ELSE base
          ELSE IF DesignB THEN StartB(lg)
          ELSE IF Design = "a_restated" THEN base
          ELSE LET t == lg[l].t
                   s == StoppedBefore(lg, StartIdx(lg, t))
               IN IF GaveUpTurn(lg, t) /\ s # 0 /\ base.keep \in {0, t, s}
                  THEN [keep |-> s, cut |-> 0] ELSE base

(* `replay` into `RestoreSink`. A turn a crash ended is held for a later  *)
(* continuation: an extends continuation joins it, a copy replaces it     *)
(* until the copy is superseded, and any other turn, or a compaction line *)
(* between turns, ends the wait.                                          *)
NoHeld == [num |-> 0, steps |-> <<>>]
NoCur == [t |-> 0, cont |-> "none", joins |-> FALSE, steps |-> <<>>]
Acc0 == [hist |-> <<>>, held |-> NoHeld, cur |-> NoCur, replaced |-> NoHeld]
AsStopped(h) == [num |-> h.num, steps |-> h.steps, stopped |-> TRUE]
Sunk(a) == IF a.held # NoHeld THEN Append(a.hist, AsStopped(a.held)) ELSE a.hist

Joined(a, t) ==
  IF a.cur.cont = "extends" /\ a.cur.joins /\ a.held # NoHeld
  THEN [num |-> a.held.num, steps |-> a.held.steps \o a.cur.steps]
  ELSE [num |-> t, steps |-> a.cur.steps]

(* The open turn in the read continues nothing that is held. *)
Fresh(a) == a.cur.cont = "none" \/ ~a.cur.joins
Released(a) == IF Fresh(a) THEN Sunk(a) ELSE a.hist
(* A piece of a turn that continues nothing ends the wait at once, unless *)
(* the wait ends only at the turn's end.                                  *)
ReleasedByPiece(a) == IF Fresh(a) /\ ~DeferPieces THEN Sunk(a) ELSE a.hist
HeldAfterPiece(a) == IF Fresh(a) /\ ~DeferPieces THEN NoHeld ELSE a.held

(* Whether a continuation's start joins the held turn: by the number its  *)
(* marker names, or whatever is held.                                     *)
Joins(a, l) == a.held # NoHeld /\ (~ByNumber \/ a.held.num = l.of)

Read1(a, l) ==
  CASE l.k = "start" ->
         LET joins == l.cont # "none" /\ Joins(a, l)
         IN [a EXCEPT !.cur = [t |-> l.t, cont |-> l.cont, joins |-> joins, steps |-> <<>>],
                      !.replaced = IF l.cont = "copy" /\ joins THEN a.held ELSE NoHeld,
                      !.held = IF l.cont = "copy" /\ joins THEN NoHeld ELSE a.held]
    [] l.k \in {"step", "record"} /\ l.t = a.cur.t ->
         [a EXCEPT !.hist = ReleasedByPiece(a),
                   !.held = HeldAfterPiece(a),
                   !.cur.steps = IF l.k = "step" THEN Append(@, l.s) ELSE @]
    [] l.k = "end" /\ l.t = a.cur.t /\ l.how = "commit" ->
         LET j == Joined(a, l.t)
         IN [hist |-> Append(Released(a), [num |-> j.num, steps |-> j.steps, stopped |-> FALSE]),
             held |-> NoHeld, cur |-> NoCur, replaced |-> NoHeld]
    [] l.k = "end" /\ l.t = a.cur.t /\ l.how = "crash" ->
         [hist |-> Released(a), held |-> Joined(a, l.t), cur |-> NoCur, replaced |-> NoHeld]
    [] l.k = "end" /\ l.t = a.cur.t /\ l.how = "superseded" ->
         [a EXCEPT !.cur = NoCur,
                   !.held = IF a.cur.cont = "copy" /\ a.cur.joins THEN a.replaced ELSE a.held,
                   !.replaced = NoHeld]
    [] l.k = "compacted" /\ ~(a.cur.cont = "extends" /\ a.cur.joins) /\ ~Deferred ->
         [a EXCEPT !.hist = Sunk(a), !.held = NoHeld]
    [] OTHER -> a

(* The newest compaction line is where the read starts the summary, so    *)
(* the replay passes it by (`skip_offset`).                               *)
RECURSIVE Fold(_, _, _, _)
Fold(lg, i, a, skip) ==
  IF i > Len(lg) THEN a
  ELSE Fold(lg, i + 1, IF i = skip THEN a ELSE Read1(a, lg[i]), skip)

(* `restoreFrom`: the newest summary, every turn from the kept one on, and *)
(* the cut taken out of the first kept turn.                               *)
Reader(lg) ==
  LET l == NewestCompaction(lg)
      st == ReadStart(lg)
      first == IF st.keep # 0 /\ HasStart(lg, st.keep) THEN StartIdx(lg, st.keep)
               ELSE IF l = 0 THEN 1 ELSE l + 1
      hist == Sunk(Fold(lg, first, Acc0, l))
      trims == Len(hist) > 0 /\ hist[1].num = st.keep /\ st.cut > 0
  IN [summary |-> l,
      turns |-> IF trims THEN [hist EXCEPT ![1].steps = DropFirst(@, st.cut)] ELSE hist,
      trim |-> IF trims THEN st ELSE NoTrim]

(***************************************************************************)
(* `replay` into `DetailSink`, the listing `fx session` and an ACP load    *)
(* read: every turn and every summary, from the log's start. A summary     *)
(* counts the turns listed before it as removed (`removed_turn_count`), so *)
(* the listing keeps log order: each entry sits at the line where it ends, *)
(* a summary at its compaction line and a turn at the end of its last part *)
(* that stays (a held turn joined to its continuation ends with the        *)
(* continuation). A summary read while a stopped turn is held, or while    *)
(* its continuation runs, waits; every end of a turn that stays places     *)
(* them (`endStayingTurn`): a held turn it does not continue first, then   *)
(* the waiting summaries, then the turn, or the turn waits as the new held *)
(* turn. A continuation fx gives up leaves the held turn and its waiting   *)
(* summaries as they were. Planted bugs:                                   *)
(*   "a_hold_unflushed" a crash or a close of a continuation holds the     *)
(*                      joined turn and leaves the summaries waiting       *)
(*                      behind it, as fx before this fix did               *)
(*   "a_inner_sinks"    a summary read inside a continuation goes to the   *)
(*                      listing at once, as fx before this fix did         *)
(***************************************************************************)
NoHeldD == [num |-> 0, at |-> 0]
DAcc0 == [list |-> <<>>, held |-> NoHeldD, cur |-> NoCur, replaced |-> NoHeldD, waiting |-> <<>>]
TurnAt(n, i) == [k |-> "turn", num |-> n, at |-> i]
SummaryAt(i) == [k |-> "summary", num |-> 0, at |-> i]
Summaries(ws) == [x \in 1..Len(ws) |-> SummaryAt(ws[x])]
(* The held turn, if any, then the summaries that waited behind it. *)
DRelease(a) ==
  (IF a.held # NoHeldD THEN Append(a.list, TurnAt(a.held.num, a.held.at)) ELSE a.list)
  \o Summaries(a.waiting)
DContinues(a) == a.cur.cont = "extends" /\ a.cur.joins /\ a.held # NoHeldD

DRead1(a, l, i) ==
  CASE l.k = "start" ->
         LET joins == l.cont # "none" /\ a.held # NoHeldD /\ (~ByNumber \/ a.held.num = l.of)
         IN [a EXCEPT !.cur = [t |-> l.t, cont |-> l.cont, joins |-> joins, steps |-> <<>>],
                      !.replaced = IF l.cont = "copy" /\ joins THEN a.held ELSE NoHeldD,
                      !.held = IF l.cont = "copy" /\ joins THEN NoHeldD ELSE a.held]
    [] l.k = "end" /\ l.t = a.cur.t /\ l.how \in {"commit", "crash"} ->
         LET num == IF DContinues(a) THEN a.held.num ELSE l.t
             (* A held turn this one does not continue ended first. *)
             before == IF DContinues(a) THEN a.list
                       ELSE IF a.held # NoHeldD THEN Append(a.list, TurnAt(a.held.num, a.held.at))
                       ELSE a.list
         IN IF l.how = "commit"
            THEN [list |-> Append(before \o Summaries(a.waiting), TurnAt(num, i)),
                  held |-> NoHeldD, cur |-> NoCur, replaced |-> NoHeldD, waiting |-> <<>>]
            ELSE IF Design = "a_hold_unflushed" /\ DContinues(a)
            THEN [list |-> before, held |-> [num |-> num, at |-> i], cur |-> NoCur,
                  replaced |-> NoHeldD, waiting |-> a.waiting]
            ELSE [list |-> before \o Summaries(a.waiting), held |-> [num |-> num, at |-> i],
                  cur |-> NoCur, replaced |-> NoHeldD, waiting |-> <<>>]
    [] l.k = "end" /\ l.t = a.cur.t /\ l.how = "superseded" ->
         [a EXCEPT !.cur = NoCur,
                   !.held = IF a.cur.cont = "copy" /\ a.cur.joins THEN a.replaced ELSE a.held,
                   !.replaced = NoHeldD]
    [] l.k = "compacted" ->
         LET waits == IF Design = "a_inner_sinks"
                      THEN Len(a.waiting) > 0 \/ (a.held # NoHeldD /\ ~DContinues(a))
                      ELSE Len(a.waiting) > 0 \/ a.held # NoHeldD \/ a.replaced # NoHeldD
         IN IF waits THEN [a EXCEPT !.waiting = Append(@, i)]
            ELSE [a EXCEPT !.list = Append(@, SummaryAt(i))]
    [] OTHER -> a

RECURSIVE DFold(_, _, _)
DFold(lg, i, a) == IF i > Len(lg) THEN a ELSE DFold(lg, i + 1, DRead1(a, lg[i], i))

Detail(lg) == DRelease(DFold(lg, 1, DAcc0))

Init ==
  /\ log = <<>>
  /\ live = [summary |-> 0, turns |-> <<>>, trim |-> NoTrim]
  /\ open = NoOpen
  /\ view = <<>>
  /\ taken = NoTurn
  /\ from = 0
  /\ pre = NoTrim
  /\ cutChain = FALSE
  /\ stale = FALSE
  /\ pending = <<>>
  /\ turns = 0
  /\ steps = 0
  /\ compactions = 0
  /\ gaveUp = NoGiveUp

Idle == open = NoOpen

EndContinuation ==
  /\ taken' = NoTurn
  /\ from' = 0
  /\ pre' = NoTrim
  /\ cutChain' = FALSE

(* A new prompt opens a turn. *)
NewTurn ==
  /\ Idle
  /\ turns < MaxTurns
  /\ turns' = turns + 1
  /\ log' = Append(log, Start(turns + 1, "none", 0))
  /\ open' = [t |-> turns + 1, cont |-> "none", num |-> turns + 1]
  /\ view' = <<>>
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, taken, from, pre, cutChain, stale, pending, steps, compactions>>

(* `fx -c`, `/resume`, or ACP `continueRecovery` continues the stopped     *)
(* turn: fx takes it out of its history (`takeNewestTurn`,                 *)
(* `setContinuesYielded`). With finished steps the log turn extends the    *)
(* chain; with none it is a copy that numbers itself.                      *)
Continue ==
  /\ Idle
  /\ turns < MaxTurns
  /\ Len(live.turns) > 0
  /\ Last(live.turns).stopped
  /\ LET t == Last(live.turns)
         n == turns + 1
         cont == IF Len(t.steps) > 0 THEN "extends" ELSE "copy"
     IN /\ log' = Append(log, Start(n, cont, IF ByNumber THEN t.num ELSE 0))
        /\ open' = [t |-> n, cont |-> cont, num |-> IF cont = "extends" THEN t.num ELSE n]
        /\ view' = t.steps
        /\ taken' = t
        /\ from' = t.num
        /\ pre' = live.trim
        /\ live' = [live EXCEPT !.turns = SubSeq(@, 1, Len(@) - 1)]
  /\ turns' = turns + 1
  /\ cutChain' = FALSE
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<stale, pending, steps, compactions>>

Step ==
  /\ ~Idle
  /\ ~stale
  /\ steps < MaxSteps
  /\ steps' = steps + 1
  /\ log' = Append(log, StepLine(open.t, steps + 1))
  /\ view' = Append(view, steps + 1)
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, open, taken, from, pre, cutChain, stale, pending, turns, compactions>>

Commit ==
  /\ ~Idle
  /\ ~stale
  /\ log' = Append(log, End(open.t, "commit"))
  /\ live' = [live EXCEPT !.turns = Append(@, [num |-> open.num, steps |-> view, stopped |-> FALSE])]
  /\ open' = NoOpen
  /\ view' = <<>>
  /\ EndContinuation
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<stale, pending, turns, steps, compactions>>

(* fx dies; the session manager ends the open turn as a crash, and the    *)
(* next fx reads its history back from the log.                           *)
Crash ==
  /\ ~Idle
  /\ log' = Append(log, End(open.t, "crash"))
  /\ live' = Reader(log')
  /\ open' = NoOpen
  /\ view' = <<>>
  /\ EndContinuation
  /\ stale' = FALSE
  /\ pending' = <<>>
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<turns, steps, compactions>>

(* A turn that is not a continuation fails, and fx leaves it out          *)
(* (`dropFailedV2Turn`, `dropRefusedV2Turn`).                             *)
(* A turn that ran a step is kept, so only one with none is dropped.      *)
Drop ==
  /\ ~Idle
  /\ ~stale
  /\ open.cont = "none"
  /\ view = <<>>
  /\ log' = Append(log, End(open.t, "superseded"))
  /\ open' = NoOpen
  /\ view' = <<>>
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, taken, from, pre, cutChain, stale, pending, turns, steps, compactions>>

(* A model request of the open turn fails, and its `model_call` record    *)
(* reaches the log, as every request's does.                              *)
RequestFails ==
  /\ FailedRequests
  /\ ~Idle
  /\ ~stale
  /\ open.cont = "none"
  /\ ~\E i \in 1..Len(log) : log[i].k = "record" /\ log[i].t = open.t
  /\ log' = Append(log, RecordLine(open.t))
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, open, view, taken, from, pre, cutChain, stale, pending, turns, steps, compactions>>

(* A compaction keeps history turn i on, the summary covering c of its     *)
(* steps; i one past the history keeps only the open turn, cutting c of    *)
(* its steps. A second cut of the same turn counts from its start (D87).   *)
Compact(i, c) ==
  /\ compactions < MaxCompactions
  /\ ~stale
  /\ \/ ~Idle /\ open.cont # "none"
     \/ CompactOutside /\ ~Idle
     \/ CompactOutside /\ Idle /\ IdleCompactAfterStop
     \/ CompactOutside /\ Idle /\ Len(live.turns) = 0
     \/ CompactOutside /\ Idle /\ Len(live.turns) > 0 /\ ~Last(live.turns).stopped
  /\ i \in 1..(Len(live.turns) + 1)
  /\ LET activeKept == i = Len(live.turns) + 1
         keepNum == IF ~activeKept THEN live.turns[i].num ELSE open.num
         room == IF ~activeKept THEN Len(live.turns[i].steps) ELSE Len(view)
         abs == IF keepNum # 0 /\ live.trim.keep = keepNum THEN live.trim.cut + c ELSE c
     IN /\ c \in 0..room
        /\ log' = Append(log, Compacted(open.t, keepNum, abs))
        /\ live' = [summary |-> Len(log) + 1,
                    turns |-> IF ~activeKept
                              THEN <<[live.turns[i] EXCEPT !.steps = DropFirst(@, c)]>>
                                   \o SubSeq(live.turns, i + 1, Len(live.turns))
                              ELSE <<>>,
                    trim |-> IF abs > 0 THEN [keep |-> keepNum, cut |-> abs] ELSE NoTrim]
        /\ view' = IF activeKept THEN DropFirst(view, c) ELSE view
        /\ cutChain' = (cutChain \/ (activeKept /\ ~Idle /\ open.cont # "none"))
  /\ compactions' = compactions + 1
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<open, taken, from, pre, stale, pending, turns, steps>>

(* The history after a give-up: the stopped turn back after what is kept   *)
(* (`restoreTakenTurn`), and the cut that applies to it.                   *)
Restored == Append(live.turns, taken)

TrimAfterGiveUp ==
  IF Design \in {"current", "a_no_pre_cut"}
  THEN IF cutChain THEN NoTrim ELSE live.trim
  ELSE IF Restored[1].num = from
       THEN IF pre.keep = from THEN pre ELSE NoTrim
       ELSE live.trim

(* Design A's line: the start the history now has. *)
Fact ==
  LET tr == Eff(TrimAfterGiveUp, Restored)
      keep == IF Design = "a_log_number" THEN StoppedBefore(log, StartIdx(log, open.t))
              ELSE Restored[1].num
  IN GivenUp(open.t, keep, IF tr.keep = Restored[1].num THEN tr.cut ELSE 0)

GiveUpLive == [summary |-> live.summary, turns |-> Restored, trim |-> TrimAfterGiveUp]

Hops ==
  1 + Cardinality({j \in (StartIdx(log, from) + 1)..(StartIdx(log, open.t) - 1) :
                     /\ log[j].k = "start"
                     /\ log[j].cont = "extends"
                     /\ EndHow(log, log[j].t) = "crash"})

GiveUpRecord ==
  [turn |-> taken, chainCut |-> cutChain, preCut |-> pre.keep = from /\ pre.cut > 0, hops |-> Hops]

(* `returnStoppedTurn`: fx gives up the open continuation, and the log     *)
(* closes it as superseded.                                                *)
GiveUp ==
  /\ ~Idle
  /\ ~stale
  /\ open.cont # "none"
  /\ LET close == <<End(open.t, "superseded")>>
         restated == Compacted(0, Fact.keep, Fact.cut)
     IN log' = IF DesignA THEN log \o <<Fact>> \o close
               ELSE IF Design = "a_restated" /\ cutChain THEN log \o close \o <<restated>>
               ELSE log \o close
  /\ live' = IF DesignB THEN Reader(log')
             ELSE IF Design = "a_restated" /\ cutChain THEN [GiveUpLive EXCEPT !.summary = Len(log) + 2]
             ELSE GiveUpLive
  /\ open' = NoOpen
  /\ view' = <<>>
  /\ gaveUp' = GiveUpRecord
  /\ EndContinuation
  /\ UNCHANGED <<stale, pending, turns, steps, compactions>>

(* A write that reads back changed, as a turn that decided its effort     *)
(* again after a compaction inside it does (D106), closes the open         *)
(* continuation's log turn as superseded and writes it again in full, as a *)
(* copy with the next number (`streamedPrefix`). fx's history and the      *)
(* continuation stay as they are.                                          *)
Rewrite ==
  /\ Rewrites
  /\ ~Idle
  /\ ~stale
  /\ open.cont # "none"
  /\ turns < MaxTurns
  /\ LET n == turns + 1
     IN /\ log' = log \o <<End(open.t, "superseded"), Start(n, "copy", IF ByNumber THEN from ELSE 0)>>
                       \o [i \in 1..Len(view) |-> StepLine(n, view[i])]
        /\ open' = [t |-> n, cont |-> "copy", num |-> n]
        /\ turns' = n
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, view, taken, from, pre, cutChain, stale, pending, steps, compactions>>

(* The write that closes the given-up continuation fails, as on a full     *)
(* disk: the turn stays open and stale, and fx's history goes on without   *)
(* it (D98).                                                               *)
GiveUpStale ==
  /\ StaleCloses
  /\ Design # "a_restated"
  /\ ~Idle
  /\ ~stale
  /\ open.cont # "none"
  /\ live' = GiveUpLive
  /\ stale' = TRUE
  /\ pending' = IF DesignA /\ Design # "a_no_pending" THEN <<Fact>> ELSE <<>>
  /\ gaveUp' = GiveUpRecord
  /\ EndContinuation
  /\ UNCHANGED <<log, open, view, turns, steps, compactions>>

(* The next write closes the stale turn first, with what its close holds. *)
CloseStale ==
  /\ stale
  /\ log' = log \o pending \o <<End(open.t, "superseded")>>
  /\ stale' = FALSE
  /\ pending' = <<>>
  /\ open' = NoOpen
  /\ view' = <<>>
  /\ gaveUp' = NoGiveUp
  /\ UNCHANGED <<live, taken, from, pre, cutChain, turns, steps, compactions>>

Next ==
  \/ NewTurn
  \/ Continue
  \/ Step
  \/ Commit
  \/ Crash
  \/ Drop
  \/ RequestFails
  \/ \E i \in 1..(MaxTurns + 1), c \in 0..MaxSteps : Compact(i, c)
  \/ GiveUp
  \/ GiveUpStale
  \/ CloseStale
  \/ Rewrite

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
Norm(h) == [summary |-> h.summary, turns |-> h.turns, trim |-> Eff(h.trim, h.turns)]

(* Between turns, the history fx holds is the one a reload reads: the same *)
(* summary, the same turns with the same steps, and the same cut.          *)
LiveIsReload == Idle => Norm(live) = Norm(Reader(log))

(* Between turns, the listing of every turn and summary keeps log order:   *)
(* each entry ends after the one before it, whatever ended a held turn's   *)
(* continuation.                                                           *)
DetailInLogOrder ==
  Idle => LET d == Detail(log)
          IN \A x, y \in 1..Len(d) : x < y => d[x].at < d[y].at

(* A give-up puts the stopped turn back as fx took it. *)
GiveUpKeepsStopped ==
  gaveUp.turn # NoTurn => Len(live.turns) > 0 /\ Last(live.turns) = gaveUp.turn

TypeOK ==
  /\ log \in Seq([k : {"start", "step", "record", "end", "compacted", "givenup"},
                  t : 0..MaxTurns, cont : {"none", "extends", "copy", ""},
                  s : 0..MaxSteps, how : {"commit", "crash", "superseded", ""},
                  keep : 0..MaxTurns, cut : 0..(MaxSteps * MaxCompactions),
                  of : 0..MaxTurns])
  /\ stale => ~Idle
  /\ stale => taken = NoTurn
  /\ ~Idle /\ open.cont # "none" /\ ~stale => taken # NoTurn

(* Witnesses: each must be violated, which shows the state is reachable. *)
NeverGiveUpMultiHopCut == ~(gaveUp.chainCut /\ gaveUp.hops >= 2)
NeverGiveUpPreCut == ~(gaveUp.chainCut /\ gaveUp.preCut)
NeverGiveUpCopyCut == ~(gaveUp.chainCut /\ gaveUp.turn # NoTurn /\ Len(gaveUp.turn.steps) = 0)
NeverStale == ~stale
NeverContinuedAfterDrop ==
  ~(\E i, j \in 1..Len(log) :
      /\ i < j
      /\ log[i].k = "record"
      /\ EndHow(log, log[i].t) = "superseded"
      /\ log[j].k = "end" /\ log[j].how = "commit"
      /\ log[StartIdx(log, log[j].t)].cont # "none"
      /\ StartIdx(log, log[j].t) > i)
NeverRetriedAfterGiveUp ==
  ~(\E i, j \in 1..Len(log) :
      /\ i < j
      /\ log[i].k = "end" /\ log[i].how = "superseded"
      /\ log[j].k = "end" /\ log[j].how = "commit"
      /\ GaveUpTurn(log, log[i].t)
      /\ log[StartIdx(log, log[j].t)].cont = "extends"
      /\ StartIdx(log, log[j].t) > i)
=============================================================================
