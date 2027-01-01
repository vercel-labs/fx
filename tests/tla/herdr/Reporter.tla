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

\* Each loop pass can check one reply and start one report. A partial
\* reply leaves the socket open, but never holds the input loop.
PendingReply == /\ sending # 0 /\ Slow /\ phase = "open"
                /\ blocked' = (Mode = "wait")
                /\ UNCHANGED <<issued, pending, sending, last, phase>>

\* An unavailable listener, short write or deadline ends this attempt too.
Finish == /\ sending # 0 /\ ~blocked
          /\ last' \in (IF Slow THEN {last, sending} ELSE {sending}) /\ sending' = 0
          /\ UNCHANGED <<issued, pending, phase, blocked>>

Close == /\ phase = "open" /\ phase' = "closing"
         /\ pending' = <<>> /\ UNCHANGED <<issued, last, sending, blocked>>
CloseSocket == /\ phase = "closing" /\ (sending = 0 \/ Mode = "early")
        /\ phase' = "clearName" /\ UNCHANGED <<issued, pending, sending, last, blocked>>

\* Once the outstanding socket closes, release the pane under one deadline.
Release == /\ phase \in {"clearName", "clearAuthority", "clearLabel"}
           /\ phase' = CASE phase = "clearName" -> "clearAuthority"
                         [] phase = "clearAuthority" -> "clearLabel"
                         [] OTHER -> "released"
           /\ issued' = issued + 1 /\ last' = issued'
           /\ UNCHANGED <<pending, sending, blocked>>
Next == Post \/ Start \/ PendingReply \/ Finish \/ Close \/ CloseSocket \/ Release \/ (phase = "released" /\ UNCHANGED vars)

Responsive == ~blocked
Bounded == Len(pending) <= Capacity
Ordered == /\ (sending = 0 \/ sending > last)
           /\ \A i \in 1..Len(pending): pending[i] > last /\ pending[i] > sending
ClosedBeforeRelease == phase \notin {"open", "closing"} => (sending = 0 /\ pending = <<>>)
=============================================================================
