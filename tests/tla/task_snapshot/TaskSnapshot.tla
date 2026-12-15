---------------------------- MODULE TaskSnapshot ----------------------------
(***************************************************************************)
(* The facts the Fast Talker reads about the running task                  *)
(* (src/core/task_snapshot/task_snapshot.zig).                              *)
(*                                                                         *)
(* Each conversation keeps one board. Sources outside it, the worker's     *)
(* tool calls, the commands fx runs, and the subagents, see a fact change  *)
(* and stamp a report with a number larger than any before it. Reports     *)
(* reach the boards in any order, and a host bug can hand one to the wrong *)
(* board. A board holds at most MaxFacts facts: when a new one comes and   *)
(* it is full, it drops the oldest fact that ended, or else the oldest,    *)
(* and counts it as omitted. A turn's end marks its open tool calls        *)
(* unknown, never confirmed.                                               *)
(*                                                                         *)
(* A board's copy goes to live steering with its revision                  *)
(* (src/core/live_steering/live_steering.zig `observe`), which refuses a   *)
(* revision no newer than the last. A Talker request reads its own copy of *)
(* the published facts.                                                     *)
(*                                                                         *)
(* `act` and `err` are the last step and its outcome, which the driver     *)
(* compares with the module's (tests/tla/drivers/task_snapshot/driver.ts). *)
(*                                                                         *)
(* Faults = FALSE leaves out the host's mistakes: a report handed to the   *)
(* wrong board and an old copy published again.                            *)
(*                                                                         *)
(* Bug plants one defect for check.sh:                                     *)
(*   "silence_passes"  a turn's end marks an open tool call confirmed      *)
(*   "no_owner_check"  a board takes another conversation's report         *)
(*   "older_wins"      an older report replaces a newer fact               *)
(*   "no_floor"        a late report revives a dropped fact's old result   *)
(*   "silent_drop"     a full board drops a fact without counting it       *)
(*   "no_drop"         a full board takes one more fact                    *)
(*   "full_waits"      a report waits while the board is full of open      *)
(*                     facts                                               *)
(*   "stale_publish"   an old copy replaces a newer published one          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Keys, Owner, KindOf, MaxFacts, MaxAt, Faults, Bug

\* The layouts the configs pick with `<-`. Small: c1 has a tool call `a` and
\* a command `b`, c2 a command `x`. Wide, for the random simulations: c1
\* also has a subagent `s`, and c2 a tool call `y`.
SmallKeys == {"a", "b", "x"}
WideKeys == {"a", "b", "s", "x", "y"}
OwnerOf == [k \in WideKeys |-> IF k \in {"x", "y"} THEN "c2" ELSE "c1"]
KindOfKey == [k \in WideKeys |->
                CASE k \in {"a", "y"} -> "tool" [] k = "s" -> "subagent" [] OTHER -> "command"]

Convs == {"c1", "c2"}
None == "none"
Results == {"proposed", "running", "unknown", "confirmed", "failed"}
Final == {"confirmed", "failed"}
Ended == {"unknown", "confirmed", "failed"}
Open == {"proposed", "running"}

Rank(r) == CASE r = None -> 0 [] r = "proposed" -> 1 [] r = "running" -> 2
              [] r = "unknown" -> 3 [] OTHER -> 4

NoFact == [r |-> None, at |-> 0]
NoFacts == [k \in Keys |-> NoFact]
EmptyView == [facts |-> NoFacts, omitted |-> 0, rev |-> 0]

VARIABLES
    truth,   \* each fact as its source knows it, or "none"
    sent,    \* stamped reports no board has read yet
    clock,   \* the last stamp
    newest,  \* per key, the newest stamp its own board read, or 0
    board,   \* per conversation: facts, floor, omitted, rev
    pub,     \* per conversation, the copy live steering holds
    best,    \* per conversation, the newest revision ever published
    held,    \* per conversation, the copy the last Talker request read
    act,     \* the last step: its name, conversation, key, result, stamp
    err      \* "none", "stale", or "foreign"

vars == <<truth, sent, clock, newest, board, pub, best, held, act, err>>

View(b) == [facts |-> b.facts, omitted |-> b.omitted, rev |-> b.rev]
Present(b) == {k \in Keys : b.facts[k].r # None}
Max(a, b) == IF a > b THEN a ELSE b
Other(c) == IF c = "c1" THEN "c2" ELSE "c1"
Act(name, c, k, r, at) == [name |-> name, c |-> c, k |-> k, r |-> r, at |-> at]

\* The oldest fact of `S`. Stamps of present facts differ, except that a
\* turn's end gives one stamp to every tool call it marks; the configs keep
\* one tool call per conversation, so no tie reaches CHOOSE.
Oldest(b, S) == CHOOSE k \in S : \A j \in S : b.facts[k].at <= b.facts[j].at

\* What a full board drops: the oldest fact that ended, or else the oldest.
Victim(b) ==
    LET ended == {k \in Present(b) : b.facts[k].r \in Ended}
    IN IF ended # {} THEN Oldest(b, ended) ELSE Oldest(b, Present(b))

Init ==
    /\ truth = [k \in Keys |-> None]
    /\ sent = {}
    /\ clock = 0
    /\ newest = [k \in Keys |-> 0]
    /\ board = [c \in Convs |-> [facts |-> NoFacts, floor |-> 0, omitted |-> 0, rev |-> 0]]
    /\ pub = [c \in Convs |-> EmptyView]
    /\ best = [c \in Convs |-> 0]
    /\ held = [c \in Convs |-> EmptyView]
    /\ act = Act("Init", "c1", None, None, 0)
    /\ err = "none"

-----------------------------------------------------------------------------
(* Sources *)

\* A source sees its fact change, or a running fact print more, and stamps
\* a report. Only a tool call is proposed before it runs, and only a fact
\* that ran ends confirmed or failed.
Change(k, r) ==
    /\ clock < MaxAt
    /\ \/ /\ Rank(r) > Rank(truth[k])
          /\ r = "proposed" => KindOf[k] = "tool"
          /\ r \in Final => truth[k] \in {"running", "unknown"}
       \/ r = "running" /\ truth[k] = "running"
    /\ truth' = [truth EXCEPT ![k] = r]
    /\ clock' = clock + 1
    /\ sent' = sent \cup {[k |-> k, r |-> r, at |-> clock + 1]}
    /\ act' = Act("Change", Owner[k], k, r, clock + 1)
    /\ err' = "none"
    /\ UNCHANGED <<newest, board, pub, best, held>>

-----------------------------------------------------------------------------
(* The board *)

\* Board `c` reads report `m`. A final result is the source's last word, so
\* it wins over any open or unknown fact; otherwise the newer stamp wins.
\* A report about a fact the board does not hold, no newer than the newest
\* fact it dropped, may be older than what it dropped, so the board leaves
\* it out and counts it. A full board never waits: it drops a fact.
Read(c, m) ==
    LET b == board[c]
        f == b.facts[m.k]
        Put(bb) == [bb EXCEPT !.facts[m.k] = [r |-> m.r, at |-> m.at], !.rev = @ + 1]
    IN /\ newest' = [newest EXCEPT ![m.k] = Max(@, m.at)]
       /\ IF f.r # None THEN
             IF f.r \in Final
                \/ (m.r \notin Final /\ m.at <= f.at /\ Bug # "older_wins")
             THEN err' = "stale" /\ UNCHANGED board
             ELSE err' = "none" /\ board' = [board EXCEPT ![c] = Put(b)]
          ELSE IF m.r \notin Final /\ m.at <= b.floor /\ Bug # "no_floor" THEN
             /\ err' = "stale"
             /\ board' = [board EXCEPT ![c] = [b EXCEPT !.omitted = @ + 1, !.rev = @ + 1]]
          ELSE IF Cardinality(Present(b)) < MaxFacts \/ Bug = "no_drop" THEN
             err' = "none" /\ board' = [board EXCEPT ![c] = Put(b)]
          ELSE
             LET v == Victim(b)
                 dropped == [b EXCEPT !.facts[v] = NoFact,
                                      !.floor = Max(@, b.facts[v].at),
                                      !.omitted = IF Bug = "silent_drop" THEN @ ELSE @ + 1]
             IN err' = "none" /\ board' = [board EXCEPT ![c] = Put(dropped)]

\* Full of open facts, the planted bug makes a new report wait.
Waits(m) ==
    LET b == board[Owner[m.k]]
    IN /\ Bug = "full_waits"
       /\ b.facts[m.k].r = None
       /\ Cardinality(Present(b)) >= MaxFacts
       /\ \A k \in Present(b) : b.facts[k].r \in Open

Deliver(m) ==
    /\ m \in sent
    /\ ~Waits(m)
    /\ Read(Owner[m.k], m)
    /\ sent' = sent \ {m}
    /\ act' = Act("Deliver", Owner[m.k], m.k, m.r, m.at)
    /\ UNCHANGED <<truth, clock, pub, best, held>>

\* A host bug hands a report to the other conversation's board, which
\* refuses it; the report stays for its own board.
Misroute(m) ==
    /\ Faults
    /\ m \in sent
    /\ IF Bug = "no_owner_check"
       THEN Read(Other(Owner[m.k]), m)
       ELSE err' = "foreign" /\ UNCHANGED <<board, newest>>
    /\ act' = Act("Misroute", Other(Owner[m.k]), m.k, m.r, m.at)
    /\ UNCHANGED <<truth, sent, clock, pub, best, held>>

\* The turn ends: its open tool calls get a stamp and become unknown. No
\* silence makes a result confirmed.
EndTurn(c) ==
    /\ clock < MaxAt
    /\ LET t == clock + 1
           b == board[c]
           hit == {k \in Keys : Owner[k] = c /\ KindOf[k] = "tool" /\ b.facts[k].r \in Open}
           to == IF Bug = "silence_passes" THEN "confirmed" ELSE "unknown"
       IN /\ clock' = t
          /\ newest' = [k \in Keys |-> IF k \in hit THEN t ELSE newest[k]]
          /\ board' = IF hit = {} THEN board
                      ELSE [board EXCEPT ![c] = [b EXCEPT
                               !.facts = [k \in Keys |-> IF k \in hit THEN [r |-> to, at |-> t] ELSE b.facts[k]],
                               !.rev = @ + 1]]
          /\ act' = Act("EndTurn", c, None, None, t)
    /\ err' = "none"
    /\ UNCHANGED <<truth, sent, pub, best, held>>

-----------------------------------------------------------------------------
(* Publishing through live steering *)

\* The host copies the board and reports the copy's revision to live
\* steering, which takes only a newer one.
Publish(c) ==
    /\ IF board[c].rev > pub[c].rev
       THEN /\ pub' = [pub EXCEPT ![c] = View(board[c])]
            /\ best' = [best EXCEPT ![c] = Max(@, board[c].rev)]
            /\ err' = "none"
       ELSE err' = "stale" /\ UNCHANGED <<pub, best>>
    /\ act' = Act("Publish", c, None, None, 0)
    /\ UNCHANGED <<truth, sent, clock, newest, board, held>>

\* A Talker request starts and reads its own copy of the published facts.
Consult(c) ==
    /\ held' = [held EXCEPT ![c] = pub[c]]
    /\ act' = Act("Consult", c, None, None, 0)
    /\ err' = "none"
    /\ UNCHANGED <<truth, sent, clock, newest, board, pub, best>>

\* A host bug publishes the copy a Talker request read once more.
PublishHeld(c) ==
    /\ Faults
    /\ IF held[c].rev > pub[c].rev \/ Bug = "stale_publish"
       THEN pub' = [pub EXCEPT ![c] = held[c]] /\ err' = "none"
       ELSE err' = "stale" /\ UNCHANGED pub
    /\ act' = Act("PublishHeld", c, None, None, 0)
    /\ UNCHANGED <<truth, sent, clock, newest, board, best, held>>

Next ==
    \/ \E k \in Keys, r \in Results : Change(k, r)
    \/ \E m \in sent : Deliver(m) \/ Misroute(m)
    \/ \E c \in Convs : EndTurn(c) \/ Publish(c) \/ Consult(c) \/ PublishHeld(c)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules *)

Fact == [r : Results \cup {None}, at : 0..MaxAt]
ViewType == [facts : [Keys -> Fact], omitted : Nat, rev : Nat]

TypeOK ==
    /\ truth \in [Keys -> Results \cup {None}]
    /\ clock \in 0..MaxAt
    /\ newest \in [Keys -> 0..MaxAt]
    /\ \A c \in Convs : board[c].facts \in [Keys -> Fact]
    /\ pub \in [Convs -> ViewType]
    /\ held \in [Convs -> ViewType]
    /\ err \in {"none", "stale", "foreign"}

\* A board never holds more facts than its cap.
Bounded == \A c \in Convs : Cardinality(Present(board[c])) <= MaxFacts

\* A board, its published copy, and a Talker's copy hold only their own
\* conversation's facts.
NoMix ==
    \A c \in Convs, k \in Keys :
        (board[c].facts[k].r # None \/ pub[c].facts[k].r # None \/ held[c].facts[k].r # None)
            => Owner[k] = c

\* A confirmed or failed fact is what its source reported: never from
\* silence, a turn's end, or a running report.
Faithful ==
    \A c \in Convs, k \in Keys :
        /\ board[c].facts[k].r \in Final => truth[k] = board[c].facts[k].r
        /\ pub[c].facts[k].r \in Final => truth[k] = pub[c].facts[k].r
        /\ held[c].facts[k].r \in Final => truth[k] = held[c].facts[k].r

\* An open or unknown fact is the newest report its board read about it:
\* an older report never replaces a newer one.
NewestWins ==
    \A k \in Keys :
        LET f == board[Owner[k]].facts[k]
        IN (f.r # None /\ f.r \notin Final) => f.at = newest[k]

\* A fact its board read about and no longer holds is counted, so a copy
\* that leaves facts out says so.
LeftOutCounted ==
    \A k \in Keys :
        (newest[k] > 0 /\ board[Owner[k]].facts[k].r = None) => board[Owner[k]].omitted > 0

\* The published copy is the newest ever published.
PublishedNewest == \A c \in Convs : pub[c].rev = best[c]

\* A report never waits for room.
ReadNeverWaits == \A m \in sent : ENABLED Deliver(m)
=============================================================================
