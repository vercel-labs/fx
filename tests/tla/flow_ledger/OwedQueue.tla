---------------------------- MODULE OwedQueue ----------------------------
\* The bytes fx owes a busy terminal (`src/ui/transcript/io.zig` OwedBytes):
\* what the one tty writer (`writeFrameBytes`, `writeControlBytes`) wrote but
\* the terminal did not take yet. FlowLedger counts the rows a cut frame
\* wrote; this model checks the bytes around the cut.
\*
\* A frame is a split character (a lead byte and its continuation byte) and a
\* last byte. A busy terminal takes any number of bytes of each write. The
\* writer first sends what is owed, from the front, and sends a frame's bytes
\* only once nothing is owed. A frame cut after some of its bytes owes the
\* rest of the split character and a cleanup (CAN) after what it already
\* owes; a frame that took none of its bytes owes nothing. A control write
\* (an event) goes straight to the terminal once nothing is owed, and only
\* the rest the terminal did not take is queued. A state report (OSC 9;4
\* progress, the terminal title) that waits whole gives way to a newer one of
\* its kind; one the terminal took part of finishes first. Owed bytes drain whenever the terminal takes bytes, with no frame
\* needed (`drainOwedBytes`): a busy terminal eventually reads again
\* (fairness on DrainWrite), and then nothing stays owed (OwedDrains).
\*
\* Variant:
\*   "design"                    the queue above
\*   "mutant_replace"            a cut frame's cleanup replaces what is owed,
\*                               as `OwedBytes.replace` did before this design
\*   "mutant_progress_appends"   every progress report is queued, so a long
\*                               stall fills the queue with stale copies
\*   "mutant_title_appends"      every title is queued, as an event would be
\*   "mutant_drain_needs_frame"  owed bytes go out only with a frame, as before
\*                               this design: once nothing changes on screen,
\*                               they stay owed
EXTENDS Naturals, Sequences

CONSTANTS MaxSteps, Variant

VARIABLES
    tty,       \* the bytes the terminal took, in order
    q,         \* the owed bytes, each <<byte, segment>>
    intended,  \* the bytes fx meant the terminal to get, in order
    steps

vars == <<tty, q, intended, steps>>

Min2(a, b) == IF a < b THEN a ELSE b

Lead(n) == <<"lead", n>>
Cont(n) == <<"cont", n>>
Last(n) == <<"last", n>>
Can(n) == <<"can", n>>
State(k, n, i) == <<k, n, i>>
StateKinds == {"prog", "title"}
Event(n) == <<"event", n>>
FrameBytes(n) == <<Lead(n), Cont(n), Last(n)>>

Bytes(s) == [i \in 1..Len(s) |-> s[i][1]]
Tag(s, seg) == [i \in 1..Len(s) |-> <<s[i], seg>>]

Init ==
    /\ tty = <<>>
    /\ q = <<>>
    /\ intended = <<>>
    /\ steps = 0

\* The terminal takes `take` bytes of a frame write: owed bytes first, then,
\* once nothing is owed, the frame's.
FrameWrite(take) ==
    LET n == steps + 1
        fromQ == Min2(take, Len(q))
        q1 == SubSeq(q, fromQ + 1, Len(q))
        taken == IF q1 = <<>> THEN Min2(take - fromQ, 3) ELSE 0
        rest == IF taken = 1 THEN <<Cont(n)>> ELSE <<>>
        cut == taken > 0 /\ taken < 3
        cleanup == rest \o <<Can(n)>>
        owes == IF Variant = "mutant_replace" THEN taken < 3 ELSE cut
    IN /\ steps < MaxSteps
       /\ steps' = n
       /\ tty' = tty \o Bytes(SubSeq(q, 1, fromQ)) \o SubSeq(FrameBytes(n), 1, taken)
       /\ q' = IF ~owes THEN q1
               ELSE IF Variant = "mutant_replace" THEN Tag(cleanup, n)
               ELSE q1 \o Tag(cleanup, n)
       /\ intended' = intended \o SubSeq(FrameBytes(n), 1, taken) \o
                      (IF owes THEN cleanup ELSE <<>>)

\* A state report of two bytes, so the terminal can take half of it: a
\* progress report or a title.
StateWrite(k) ==
    LET n == steps + 1
        queued == {q[i][2] : i \in {i \in 1..Len(q) : q[i][1][1] = k}}
        started == {tty[j][2] : j \in {j \in 1..Len(tty) : tty[j][1] = k}}
        waiting == queued \ started
        appends == \/ (k = "prog" /\ Variant = "mutant_progress_appends")
                   \/ (k = "title" /\ Variant = "mutant_title_appends")
        replace == ~appends /\ waiting # {}
        stale == IF replace THEN CHOOSE s \in waiting : TRUE ELSE 0
        keepOwed(e) == ~(replace /\ e[1][1] = k /\ e[2] = stale)
        keepMeant(b) == ~(replace /\ b[1] = k /\ b[2] = stale)
    IN /\ steps < MaxSteps
       /\ steps' = n
       /\ q' = SelectSeq(q, keepOwed) \o Tag(<<State(k, n, 1), State(k, n, 2)>>, n)
       /\ intended' = SelectSeq(intended, keepMeant) \o <<State(k, n, 1), State(k, n, 2)>>
       /\ UNCHANGED tty

\* An event of two bytes, written straight to the terminal once what is owed
\* went out; only the rest the terminal did not take is queued.
EventWrite(take) ==
    LET n == steps + 1
        fromQ == Min2(take, Len(q))
        q1 == SubSeq(q, fromQ + 1, Len(q))
        event == <<Event(n), Event(n)>>
        taken == IF q1 = <<>> THEN Min2(take - fromQ, 2) ELSE 0
    IN /\ steps < MaxSteps
       /\ steps' = n
       /\ tty' = tty \o Bytes(SubSeq(q, 1, fromQ)) \o SubSeq(event, 1, taken)
       /\ q' = q1 \o Tag(SubSeq(event, taken + 1, 2), n)
       /\ intended' = intended \o event

\* The terminal reads again and takes owed bytes, with no frame: the loop
\* wakes on POLLOUT and drains (`drainOwedBytes`). In the mutant only a
\* frame drains, and frames come only while something changes.
DrainWrite(take) ==
    /\ Variant # "mutant_drain_needs_frame"
    /\ q # <<>>
    /\ tty' = tty \o Bytes(SubSeq(q, 1, Min2(take, Len(q))))
    /\ q' = SubSeq(q, Min2(take, Len(q)) + 1, Len(q))
    /\ UNCHANGED <<intended, steps>>

Drain == \E take \in 1..3 : DrainWrite(take)

Next ==
    \/ \E take \in 0..4 : FrameWrite(take)
    \/ \E k \in StateKinds : StateWrite(k)
    \/ \E take \in 0..3 : EventWrite(take)
    \/ Drain

Spec == Init /\ [][Next]_vars

\* A busy terminal reads again sooner or later.
FairSpec == Spec /\ WF_vars(Drain)

\* Nothing owed is lost or sent out of order: what the terminal took, then
\* what is owed, is what fx meant it to get.
OwedInOrder == tty \o Bytes(q) = intended

\* The terminal never gets a character's lead byte without the byte that
\* finishes it right after, now or as the next byte owed.
CharactersWhole == \A i \in 1..Len(tty) :
    tty[i][1] = "lead" =>
        IF i < Len(tty) THEN tty[i + 1] = Cont(tty[i][2])
        ELSE q # <<>> /\ q[1][1] = Cont(tty[i][2])

\* However long the terminal stays busy, at most two progress reports are
\* owed: one the terminal took part of, and the newest.
ProgressBounded == Len(SelectSeq(q, LAMBDA e : e[1][1] = "prog" /\ e[1][3] = 2)) <= 2

\* The same for titles (`OwedKind.terminal_title`).
TitleBounded == Len(SelectSeq(q, LAMBDA e : e[1][1] = "title" /\ e[1][3] = 2)) <= 2

\* Owed bytes never wait for a frame: once fx stops writing, the terminal
\* gets everything it was owed.
OwedDrains == <>[](q = <<>>)

TypeOK == steps \in 0..MaxSteps
=============================================================================
