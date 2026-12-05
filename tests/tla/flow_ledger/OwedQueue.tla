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
\* (an event, or a progress report) is queued whole, then drained. A progress
\* report that waits whole gives way to a newer one; one the terminal took
\* part of finishes first.
\*
\* Variant:
\*   "design"                    the queue above
\*   "mutant_replace"            a cut frame's cleanup replaces what is owed,
\*                               as `OwedBytes.replace` did before this design
\*   "mutant_progress_appends"   every progress report is queued, so a long
\*                               stall fills the queue with stale copies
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
Prog(n, i) == <<"prog", n, i>>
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

\* A progress report of two bytes, so the terminal can take half of it.
ProgressWrite ==
    LET n == steps + 1
        queued == {q[i][2] : i \in {i \in 1..Len(q) : q[i][1][1] = "prog"}}
        started == {tty[j][2] : j \in {j \in 1..Len(tty) : tty[j][1] = "prog"}}
        waiting == queued \ started
        replace == Variant # "mutant_progress_appends" /\ waiting # {}
        stale == IF replace THEN CHOOSE s \in waiting : TRUE ELSE 0
        keepOwed(e) == ~(replace /\ e[1][1] = "prog" /\ e[2] = stale)
        keepMeant(b) == ~(replace /\ b[1] = "prog" /\ b[2] = stale)
    IN /\ steps < MaxSteps
       /\ steps' = n
       /\ q' = SelectSeq(q, keepOwed) \o Tag(<<Prog(n, 1), Prog(n, 2)>>, n)
       /\ intended' = SelectSeq(intended, keepMeant) \o <<Prog(n, 1), Prog(n, 2)>>
       /\ UNCHANGED tty

EventWrite ==
    LET n == steps + 1
    IN /\ steps < MaxSteps
       /\ steps' = n
       /\ q' = q \o Tag(<<Event(n)>>, n)
       /\ intended' = intended \o <<Event(n)>>
       /\ UNCHANGED tty

\* A write that sends only owed bytes, as the drain after a control write.
DrainWrite(take) ==
    /\ q # <<>>
    /\ tty' = tty \o Bytes(SubSeq(q, 1, Min2(take, Len(q))))
    /\ q' = SubSeq(q, Min2(take, Len(q)) + 1, Len(q))
    /\ UNCHANGED <<intended, steps>>

Next ==
    \/ \E take \in 0..4 : FrameWrite(take)
    \/ ProgressWrite
    \/ EventWrite
    \/ \E take \in 1..3 : DrainWrite(take)

Spec == Init /\ [][Next]_vars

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

TypeOK == steps \in 0..MaxSteps
=============================================================================
