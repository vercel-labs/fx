--------------------------- MODULE AcpHistoryPages ---------------------------
(***************************************************************************)
(* History pages over ACP (`src/acp/history_pages.zig`).                    *)
(*                                                                         *)
(* Two actors share one session log. fx appends lines while the chat goes  *)
(* on, and can rewrite the log, which keeps a prefix of its lines and      *)
(* drops the rest; lines written later get new seqs, because a seq only    *)
(* grows. A client loads the session with `historyPages` and gets the      *)
(* newest page of the replay, then asks for the page above its cursor      *)
(* (`_fx/session/history`) until it reaches the top.                       *)
(*                                                                         *)
(* A page is the replay of the lines from a page start to the page's end:  *)
(* a turn start that replay carries nothing across. Replay started at any  *)
(* other line sends different updates (tag "cut"). A page holds at most    *)
(* Limit updates; when the oldest region it read holds more, the cursor    *)
(* names that region's start and how many of its updates are still above  *)
(* (`part`). Every cursor names the log's newest line at the load, by      *)
(* position and seq, and its start line, and fx answers "damaged" when the *)
(* log no longer holds them.                                               *)
(*                                                                         *)
(* Rules:                                                                  *)
(*  - What the client holds is always the end of the replay the log had    *)
(*    at its load, update for update (PagesAreTheReplay).                  *)
(*  - At the top it holds that whole replay (TopIsWhole).                  *)
(*  - A page holds at most Limit updates, and a page that leaves a cursor  *)
(*    holds at least one (PagesBounded, PagesMove).                        *)
(*                                                                         *)
(* Bug plants one design error: "none" is the design; "no_seq_check" takes  *)
(* a cursor whose lines the log no longer holds; "any_start" starts a page  *)
(* at any line; "part_plus_one" keeps one update too many of the region     *)
(* the newer page split; "cut_lost" leaves out the split region's updates  *)
(* above the page.                                                         *)
(***************************************************************************)
EXTENDS Integers, Sequences

CONSTANTS MaxLen, MaxSeq, Limit, Bug

ASSUME Bug \in {"none", "no_seq_check", "any_start", "part_plus_one", "cut_lost"}

VARIABLES
    log,     \* Seq([seq, start, ups]): the session log's lines
    next,    \* the seq the next line gets
    client,  \* what the client holds
    last     \* the last page fx sent: [size, moved]

vars == <<log, next, client, last>>

NoCursor == [ok |-> FALSE, s |-> 0, sseq |-> 0, part |-> 0, e |-> 0, eseq |-> 0]

-----------------------------------------------------------------------------
(* The replay *)

\* A clean page start: a turn start that replay carries nothing across.
IsStart(l, i) == IF Bug = "any_start" THEN TRUE ELSE i = 1 \/ l[i].start

\* The updates line i sends. Replay started at a line that isn't a clean
\* start sends them differently.
LineUps(l, i, first) ==
    [j \in 1..l[i].ups |-> <<l[i].seq, j, IF first /\ ~(i = 1 \/ l[i].start) THEN "cut" ELSE "whole">>]

RECURSIVE ReplayRest(_, _, _)
ReplayRest(l, i, b) == IF i >= b THEN <<>> ELSE LineUps(l, i, FALSE) \o ReplayRest(l, i + 1, b)

\* The replay of lines a .. b-1, started at line a.
Replay(l, a, b) == IF a >= b THEN <<>> ELSE LineUps(l, a, TRUE) \o ReplayRest(l, a + 1, b)

Max(S) == CHOOSE x \in S : \A y \in S : y <= x

\* The nearest page start above line b (b >= 2).
PrevStart(l, b) == Max({i \in 1..(b - 1) : IsStart(l, i)})

-----------------------------------------------------------------------------
(* A page *)

\* Regions above `stop`, newest first, until the page holds Limit updates or
\* reaches the top: the updates, oldest first, and the oldest region's start.
RECURSIVE Gather(_, _, _)
Gather(l, stop, acc) ==
    IF stop = 1 \/ Len(acc) >= Limit THEN [ups |-> acc, top |-> stop]
    ELSE LET s == PrevStart(l, stop) IN Gather(l, s, Replay(l, s, stop) \o acc)

Cur(l, s, p, e) == [ok |-> TRUE, s |-> s, sseq |-> l[s].seq, part |-> p, e |-> e, eseq |-> l[e].seq]

\* The page that ends at `stop`, after `acc`, for a load whose newest line is e.
Page(l, e, stop, acc) ==
    LET g == Gather(l, stop, acc)
        cut == IF Len(g.ups) > Limit THEN Len(g.ups) - Limit ELSE 0
        above == IF cut > 0 /\ Bug # "cut_lost" THEN Cur(l, g.top, cut, e)
                 ELSE IF g.top > 1 THEN Cur(l, g.top, 0, e)
                 ELSE NoCursor
    IN [ups |-> SubSeq(g.ups, cut + 1, Len(g.ups)), above |-> above]

\* Whether the log still holds the lines cursor c names.
Valid(l, c) ==
    /\ c.e <= Len(l)
    /\ c.s <= c.e
    /\ Bug = "no_seq_check" \/ l[c.e].seq = c.eseq
    /\ c.s = 1 \/ Bug = "no_seq_check" \/ (l[c.s].seq = c.sseq /\ IsStart(l, c.s))

Kept(c) == IF Bug = "part_plus_one" THEN c.part + 1 ELSE c.part

\* The page above cursor c: first the updates of its split region still
\* above the newer page, then the regions above that.
Older(l, c) ==
    LET region == Replay(l, c.s, c.e + 1) IN
    IF c.part > 0 /\ Len(region) < Kept(c) THEN [damaged |-> TRUE]
    ELSE LET p == Page(l, c.e, c.s, IF c.part > 0 THEN SubSeq(region, 1, Kept(c)) ELSE <<>>)
         IN [damaged |-> FALSE, ups |-> p.ups, above |-> p.above]

-----------------------------------------------------------------------------
(* The actors *)

Init ==
    /\ log = <<>>
    /\ next = 1
    /\ client = [has |-> <<>>, cur |-> NoCursor, want |-> <<>>, phase |-> "none"]
    /\ last = [size |-> 0, moved |-> TRUE]

\* fx writes a line.
Write(start, ups) ==
    /\ Len(log) < MaxLen /\ next <= MaxSeq
    /\ log' = Append(log, [seq |-> next, start |-> start, ups |-> ups])
    /\ next' = next + 1
    /\ UNCHANGED <<client, last>>

\* fx rewrites the log: it keeps its first k lines.
Rewrite(k) ==
    /\ k < Len(log)
    /\ log' = SubSeq(log, 1, k)
    /\ UNCHANGED <<next, client, last>>

\* The client loads the session and gets the newest page. `want` is the
\* replay the log has now, which the pages must add up to.
Load ==
    LET e == Len(log)
        p == Page(log, e, e + 1, <<>>)
    IN /\ client' = [has |-> p.ups, cur |-> p.above, want |-> Replay(log, 1, e + 1),
                     phase |-> IF p.above.ok THEN "paging" ELSE "top"]
       /\ last' = [size |-> Len(p.ups), moved |-> ~p.above.ok \/ Len(p.ups) > 0]
       /\ UNCHANGED <<log, next>>

\* The client asks for the page above its cursor.
AskOlder ==
    /\ client.phase = "paging"
    /\ LET c == client.cur IN
       IF ~Valid(log, c) \/ Older(log, c).damaged
       THEN /\ client' = [client EXCEPT !.cur = NoCursor, !.phase = "damaged"]
            /\ last' = [size |-> 0, moved |-> TRUE]
       ELSE LET p == Older(log, c) IN
            /\ client' = [client EXCEPT !.has = p.ups \o @, !.cur = p.above,
                                        !.phase = IF p.above.ok THEN "paging" ELSE "top"]
            /\ last' = [size |-> Len(p.ups), moved |-> ~p.above.ok \/ Len(p.ups) > 0]
    /\ UNCHANGED <<log, next>>

Next ==
    \/ \E start \in BOOLEAN, ups \in {1, 2} : Write(start, ups)
    \/ \E k \in 0..MaxLen : Rewrite(k)
    \/ Load
    \/ AskOlder

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Invariants *)

IsSuffix(a, b) == Len(a) <= Len(b) /\ SubSeq(b, Len(b) - Len(a) + 1, Len(b)) = a

PagesAreTheReplay == IsSuffix(client.has, client.want)

TopIsWhole == client.phase = "top" => client.has = client.want

PagesBounded == last.size <= Limit

PagesMove == last.moved
=============================================================================
