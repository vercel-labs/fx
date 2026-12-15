----------------------------- MODULE Reporter -----------------------------
EXTENDS Naturals, Sequences
CONSTANTS Mode, Capacity, Limit, Slow
VARIABLES issued, pending, sending, last, phase, blocked
vars == <<issued, pending, sending, last, phase, blocked>>

Init == /\ issued = 0 /\ pending = <<>> /\ sending = 0 /\ last = 0
        /\ phase = "open" /\ blocked = FALSE

Post == /\ phase = "open" /\ issued < Limit
        /\ issued' = issued + 1
        /\ pending' = IF Len(pending) < Capacity THEN Append(pending, issued')
                       ELSE IF Mode = "replace" THEN Append(Tail(pending), issued') ELSE pending
        /\ UNCHANGED <<sending, last, phase, blocked>>

Start == /\ phase = "open" /\ sending = 0 /\ pending # <<>>
         /\ sending' = IF Mode = "reverse" THEN pending[Len(pending)] ELSE Head(pending)
         /\ pending' = IF Mode = "reverse" THEN SubSeq(pending, 1, Len(pending)-1) ELSE Tail(pending)
         /\ blocked' = (Mode = "inline" /\ Slow)
         /\ UNCHANGED <<issued, last, phase>>

\* An unavailable listener, short write or deadline ends this attempt too.
Finish == /\ sending # 0 /\ ~blocked
          /\ last' \in (IF Slow THEN {last, sending} ELSE {sending}) /\ sending' = 0
          /\ UNCHANGED <<issued, pending, phase, blocked>>

Close == /\ phase = "open" /\ phase' = "closing"
         /\ pending' = <<>> /\ UNCHANGED <<issued, last, sending, blocked>>
Join == /\ phase = "closing" /\ (sending = 0 \/ Mode = "early")
        /\ phase' = "clearName" /\ UNCHANGED <<issued, pending, sending, last, blocked>>

\* The caller, not the stopped sender, makes three final best-effort writes.
Release == /\ phase \in {"clearName", "clearAuthority", "clearLabel"}
           /\ phase' = CASE phase = "clearName" -> "clearAuthority"
                         [] phase = "clearAuthority" -> "clearLabel"
                         [] OTHER -> "released"
           /\ issued' = issued + 1 /\ last' = issued'
           /\ UNCHANGED <<pending, sending, blocked>>
Next == Post \/ Start \/ Finish \/ Close \/ Join \/ Release \/ (phase = "released" /\ UNCHANGED vars)

Responsive == ~blocked
Bounded == Len(pending) <= Capacity
Ordered == /\ (sending = 0 \/ sending > last)
           /\ \A i \in 1..Len(pending): pending[i] > last /\ pending[i] > sending
Joined == phase \notin {"open", "closing"} => (sending = 0 /\ pending = <<>>)
=============================================================================
