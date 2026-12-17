------------------------- MODULE BearerFile -------------------------
EXTENDS Naturals, Sequences
CONSTANTS Design, Fault, Ideal
VARIABLES phase, disk, held, route, sent, safe, reason
vars == <<phase, disk, held, route, sent, safe, reason>>
Valid == {"old", "new"}
Bad == {"empty", "over", "huge", "bytes", "permissions", "link", "missing"}
Init == /\ phase = "load" /\ disk = "old" /\ held = "none" /\ sent = <<>>
        /\ route = "chosen" /\ safe = TRUE /\ reason = "none"
Finish(why) == /\ phase' = "done" /\ reason' = why
               /\ UNCHANGED <<disk, held, route, sent, safe>>
Change == /\ phase \in {"ready", "pending", "refused"}
          /\ disk' \in IF Ideal THEN {"new"} ELSE Bad \cup Valid
          /\ UNCHANGED <<phase, held, route, sent, safe, reason>>
Load == /\ phase = "load"
        /\ IF Design = "current" THEN Finish("unsupported") ELSE
             /\ held' = IF Design = "cache" THEN disk ELSE "none"
             /\ phase' = "ready" /\ UNCHANGED <<disk, route, sent, safe, reason>>
Send(token) == /\ sent' = Append(sent, <<route, token, disk>>)
               /\ held' = token /\ phase' = "pending"
               /\ UNCHANGED <<disk, route, safe, reason>>
First == /\ phase = "ready"
         /\ LET token == IF Design = "cache" THEN held ELSE disk IN
              IF route # "chosen" THEN Finish("conflict") ELSE IF token \in Valid THEN Send(token) ELSE Finish("file")
Reply == /\ phase = "pending"
         /\ \/ Finish("accepted")
            \/ /\ phase' = "refused" /\ UNCHANGED <<disk, held, route, sent, safe, reason>>
            \/ /\ ~Ideal /\ safe' = FALSE /\ phase' = "refused"
               /\ UNCHANGED <<disk, held, route, sent, reason>>
            \/ /\ ~Ideal /\ Finish("redirect")
Retry == /\ phase = "refused"
         /\ IF safe /\ Len(sent) = 1 /\ disk \in Valid /\ (disk # held \/ Fault = "same")
            THEN Send(disk) ELSE Finish("rejected")
Stop == /\ ~Ideal /\ phase # "done"
        /\ \E why \in {"cancel", "timeout", "crash", "full", "conflict"}: Finish(why)
Conflict == /\ ~Ideal /\ phase = "ready" /\ route' = "other"
            /\ UNCHANGED <<disk, held, phase, sent, safe, reason>>
Next == Conflict \/ Load \/ Change \/ First \/ Reply \/ Retry \/ Stop \/ (phase = "done" /\ UNCHANGED vars)
Spec == Init /\ [][Next]_vars
Supported == reason # "unsupported"
Private == \A i \in 1..Len(sent): sent[i][1] = "chosen" /\ sent[i][2] \in Valid
Changed == Len(sent) < 2 \/ sent[1][2] # sent[2][2]
Bounded == Len(sent) <= 2
Fresh == \A i \in 1..Len(sent): sent[i][2] = sent[i][3]
SafeRetry == [][(~safe => UNCHANGED sent)]_vars
=====================================================================
