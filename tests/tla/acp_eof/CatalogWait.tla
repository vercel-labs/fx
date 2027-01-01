---------------------------- MODULE CatalogWait ----------------------------
(***************************************************************************)
(* A request on the ACP reader's thread waits for the model catalog's     *)
(* load (`awaitFirstCatalogLoad`, `resolveSelectedModelCapabilities`,     *)
(* `refreshModelCatalogForOptions`, and the fetch of a provider switch in  *)
(* `handleSetConfigOption`, src/acp/server.zig) while the client goes on   *)
(* sending lines, a cancel of that request, or EOF. The load may never     *)
(* end.                                                                    *)
(*                                                                         *)
(* Designs:                                                                *)
(*   "current" - nothing reads the input during the wait, so the reader   *)
(*               sees EOF or the cancel only once the load ends.           *)
(*   "watch"   - a watch thread reads the input for the length of the     *)
(*               wait (src/acp/input_watch.zig). It first checks the lines *)
(*               the reader read with the request, then reads the pipe     *)
(*               into the reader's buffer. EOF, or a cancel of the waiting *)
(*               request, sets the wait's cancel flag. The reader stops    *)
(*               the watch and joins it before it answers and reads again, *)
(*               then handles the buffered lines in order. After EOF it    *)
(*               never reads again. Input that is ready in the same poll   *)
(*               as the stop is read once more first, and a flag the       *)
(*               watch set answers the request as cancelled, also when     *)
(*               the load ended first.                                     *)
(*                                                                         *)
(* The buffer here has no limit. In the code a read ahead grows to one     *)
(* frame's limit, 8 MiB (`Reader.read_ahead_limit`); past it the watch     *)
(* stops and the wait goes on as in "current". The model leaves that out.  *)
(*                                                                         *)
(* Mutants of "watch":                                                     *)
(*   "eof-ignored"       - EOF during a catalog wait doesn't end the       *)
(*                         request: the watch reads EOF, sets no flag.     *)
(*   "skip-buffered"     - the watch checks only lines it reads itself, so *)
(*                         a cancel sent with the request is missed.       *)
(*   "no-join"           - the reader reads again before the watch ended.  *)
(*   "drop-buffered"     - the reader drops the lines the watch read.      *)
(*   "any-cancel"        - a cancel of another request ends the wait.      *)
(*   "reread-after-end"  - the reader reads again after the watch read     *)
(*                         EOF, as a terminal, which reports EOF once,     *)
(*                         then blocks.                                    *)
(*   "result-after-flag" - a load that ended just after the watch saw a    *)
(*                         cancel or EOF answers with its result (fx       *)
(*                         before `stopWatchAfterWait`).                   *)
(*   "stop-skips-input"  - the watch ends on the stop and leaves input     *)
(*                         that was ready in the same poll unread (fx      *)
(*                         before its last read).                          *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Design,    \* "current" | "watch"
          Mutant,    \* "none" | "eof-ignored" | "skip-buffered" | "no-join"
                     \* | "drop-buffered" | "any-cancel" | "reread-after-end"
                     \* | "result-after-flag" | "stop-skips-input"
          MaxLines   \* how many lines the client sends after the request

Kinds == {"line", "cancel", "cancel_other"}
EOF == 0

VARIABLES sent,      \* the kinds of the lines the client sent, in order
          eofSent,   \* the client closed its input
          pipe,      \* what the client sent that nobody read: line numbers, EOF last
          buf,       \* lines read into the reader's buffer, not handled yet
          endedBy,   \* "none" | "reader" | "watch": which thread read EOF (reader.ended)
          handled,   \* the line numbers the reader handled, in order
          load,      \* "running" | "ended"
          rphase,    \* "start_wait" | "waiting" | "stopping" | "joining"
                     \* | "answer" | "reading" | "exited"
          watch,     \* "off" | "checking" | "watching" | "done"
          stopSignal,
          flag,      \* the wait's cancel flag
          outcome,   \* "none" | "result" | "cancelled"
          replied,   \* the answer to the waiting request, once written
          atStop     \* a cancel or EOF had reached the input when the stop came

vars == <<sent, eofSent, pipe, buf, endedBy, handled, load, rphase, watch,
          stopSignal, flag, outcome, replied, atStop>>

TypeOK ==
    /\ sent \in Seq(Kinds) /\ Len(sent) <= MaxLines
    /\ eofSent \in BOOLEAN
    /\ pipe \in Seq(0..MaxLines)
    /\ buf \in Seq(1..MaxLines)
    /\ endedBy \in {"none", "reader", "watch"}
    /\ handled \in Seq(1..MaxLines)
    /\ load \in {"running", "ended"}
    /\ rphase \in {"start_wait", "waiting", "stopping", "joining", "answer", "reading", "exited"}
    /\ watch \in {"off", "checking", "watching", "done"}
    /\ stopSignal \in BOOLEAN
    /\ flag \in BOOLEAN
    /\ outcome \in {"none", "result", "cancelled"}
    /\ replied \in {"none", "result", "cancelled"}
    /\ atStop \in BOOLEAN

Init ==
    /\ sent = <<>>
    /\ eofSent = FALSE
    /\ pipe = <<>>
    /\ buf = <<>>
    /\ endedBy = "none"
    /\ handled = <<>>
    /\ load = "running"
    /\ rphase = "start_wait"
    /\ watch = "off"
    /\ stopSignal = FALSE
    /\ flag = FALSE
    /\ outcome = "none"
    /\ replied = "none"
    /\ atStop = FALSE

\* Whether line `n` ends the wait: a cancel of the waiting request, or with
\* "any-cancel" also a cancel of another one.
EndsWait(n) ==
    \/ sent[n] = "cancel"
    \/ Mutant = "any-cancel" /\ sent[n] = "cancel_other"

-----------------------------------------------------------------------------
(* The client and the load. Neither is fair: the client may stop sending, *)
(* and the load may never end.                                            *)

Send(k) ==
    /\ ~eofSent
    /\ Len(sent) < MaxLines
    /\ sent' = Append(sent, k)
    /\ pipe' = Append(pipe, Len(sent) + 1)
    /\ UNCHANGED <<eofSent, buf, endedBy, handled, load, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

Close ==
    /\ ~eofSent
    /\ eofSent' = TRUE
    /\ pipe' = Append(pipe, EOF)
    /\ UNCHANGED <<sent, buf, endedBy, handled, load, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

LoadEnds ==
    /\ load = "running"
    /\ load' = "ended"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

-----------------------------------------------------------------------------
(* The reader's thread. *)

\* The read that took the request took the lines after it too.
ReadWithRequest ==
    /\ rphase = "start_wait"
    /\ pipe /= <<>>
    /\ Head(pipe) /= EOF
    /\ buf' = Append(buf, Head(pipe))
    /\ pipe' = Tail(pipe)
    /\ UNCHANGED <<sent, eofSent, endedBy, handled, load, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

\* `Watch.start`: after EOF only the flag; otherwise the thread.
StartWait ==
    /\ rphase = "start_wait"
    /\ rphase' = "waiting"
    /\ IF Design = "watch" /\ endedBy /= "none"
       THEN /\ flag' = TRUE
            /\ watch' = watch
       ELSE /\ flag' = flag
            /\ watch' = IF Design = "watch" THEN "checking" ELSE "off"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, stopSignal, outcome, replied, atStop>>

WaitEndsWithLoad ==
    /\ rphase = "waiting"
    /\ load = "ended"
    /\ rphase' = "stopping"
    /\ outcome' = "result"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, watch, stopSignal, flag, replied, atStop>>

WaitEndsWithFlag ==
    /\ rphase = "waiting"
    /\ flag
    /\ rphase' = "stopping"
    /\ outcome' = "cancelled"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, watch, stopSignal, flag, replied, atStop>>

\* `Watch.stop` writes to the stop pipe, then joins.
Stop ==
    /\ rphase = "stopping"
    /\ stopSignal' = TRUE
    /\ rphase' = IF Mutant = "no-join" THEN "answer" ELSE "joining"
    /\ atStop' = (watch \in {"checking", "watching"} /\ \E i \in 1..Len(pipe) : pipe[i] = EOF \/ EndsWait(pipe[i]))
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, watch, flag, outcome, replied>>

Join ==
    /\ rphase = "joining"
    /\ watch \in {"off", "done"}
    /\ rphase' = "answer"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, watch, stopSignal, flag, outcome, replied, atStop>>

\* `stopWatchAfterWait`: after the join, a flag the watch set answers the
\* request as cancelled, also when the load ended first. With
\* "result-after-flag" the answer is the wait's own end.
Answer ==
    /\ rphase = "answer"
    /\ replied' = IF flag /\ Mutant /= "result-after-flag" THEN "cancelled" ELSE outcome
    /\ rphase' = "reading"
    /\ buf' = IF Mutant = "drop-buffered" THEN <<>> ELSE buf
    /\ UNCHANGED <<sent, eofSent, pipe, endedBy, handled, load, watch, stopSignal, flag, outcome, atStop>>

\* `readLine`: a buffered line first, then a read, but none after the end
\* (`reader.ended`). With "reread-after-end" the reader reads again after the
\* watch read EOF, and the read blocks for input that never comes.
HandleBuffered ==
    /\ rphase = "reading"
    /\ buf /= <<>>
    /\ handled' = Append(handled, Head(buf))
    /\ buf' = Tail(buf)
    /\ UNCHANGED <<sent, eofSent, pipe, endedBy, load, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

ReadPipe ==
    /\ rphase = "reading"
    /\ buf = <<>>
    /\ endedBy = "none" \/ (endedBy = "watch" /\ Mutant = "reread-after-end")
    /\ pipe /= <<>>
    /\ IF Head(pipe) = EOF
       THEN /\ endedBy' = "reader"
            /\ handled' = handled
       ELSE /\ endedBy' = endedBy
            /\ handled' = Append(handled, Head(pipe))
    /\ pipe' = Tail(pipe)
    /\ UNCHANGED <<sent, eofSent, buf, load, rphase, watch, stopSignal, flag, outcome, replied, atStop>>

\* `endOfInput`, then fx exits.
Exit ==
    /\ rphase = "reading"
    /\ buf = <<>>
    /\ endedBy = "reader" \/ (endedBy = "watch" /\ Mutant /= "reread-after-end")
    /\ rphase' = "exited"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, watch, stopSignal, flag, outcome, replied, atStop>>

-----------------------------------------------------------------------------
(* The watch thread. *)

\* It checks the lines the reader read with the request before it reads.
WatchCheckBuffered ==
    /\ watch = "checking"
    /\ IF Mutant /= "skip-buffered" /\ \E i \in 1..Len(buf) : EndsWait(buf[i])
       THEN /\ flag' = TRUE
            /\ watch' = "done"
       ELSE /\ flag' = flag
            /\ watch' = "watching"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, rphase, stopSignal, outcome, replied, atStop>>

WatchRead ==
    /\ watch = "watching"
    /\ ~stopSignal
    /\ pipe /= <<>>
    /\ pipe' = Tail(pipe)
    /\ IF Head(pipe) = EOF
       THEN /\ endedBy' = "watch"
            /\ buf' = buf
            /\ flag' = (flag \/ Mutant /= "eof-ignored")
            /\ watch' = "done"
       ELSE /\ endedBy' = endedBy
            /\ buf' = Append(buf, Head(pipe))
            /\ flag' = (flag \/ EndsWait(Head(pipe)))
            /\ watch' = IF EndsWait(Head(pipe)) THEN "done" ELSE "watching"
    /\ UNCHANGED <<sent, eofSent, handled, load, rphase, stopSignal, outcome, replied, atStop>>

\* Input that is ready in the same poll as the stop is read once more, all
\* that has arrived, before the watch ends. With "stop-skips-input" the
\* watch ends on the stop and leaves it in the pipe.
WatchLastRead ==
    /\ watch = "watching"
    /\ stopSignal
    /\ pipe /= <<>>
    /\ Mutant /= "stop-skips-input"
    /\ LET lines == SelectSeq(pipe, LAMBDA n : n /= EOF)
           ended == \E i \in 1..Len(pipe) : pipe[i] = EOF
       IN /\ buf' = buf \o lines
          /\ endedBy' = IF ended THEN "watch" ELSE endedBy
          /\ flag' = (flag \/ (ended /\ Mutant /= "eof-ignored") \/ \E i \in 1..Len(lines) : EndsWait(lines[i]))
    /\ pipe' = <<>>
    /\ watch' = "done"
    /\ UNCHANGED <<sent, eofSent, handled, load, rphase, stopSignal, outcome, replied, atStop>>

WatchStop ==
    /\ watch \in {"checking", "watching"}
    /\ stopSignal
    /\ pipe = <<>> \/ Mutant = "stop-skips-input"
    /\ watch' = "done"
    /\ UNCHANGED <<sent, eofSent, pipe, buf, endedBy, handled, load, rphase, stopSignal, flag, outcome, replied, atStop>>

-----------------------------------------------------------------------------

Done ==
    /\ rphase = "exited"
    /\ UNCHANGED vars

Next ==
    \/ \E k \in Kinds : Send(k)
    \/ Close
    \/ LoadEnds
    \/ ReadWithRequest
    \/ StartWait
    \/ WaitEndsWithLoad
    \/ WaitEndsWithFlag
    \/ Stop
    \/ Join
    \/ Answer
    \/ HandleBuffered
    \/ ReadPipe
    \/ Exit
    \/ WatchCheckBuffered
    \/ WatchRead
    \/ WatchLastRead
    \/ WatchStop
    \/ Done

\* fx's threads are fair; the client and the load are not.
FairSpec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(StartWait)
    /\ WF_vars(WaitEndsWithLoad)
    /\ WF_vars(WaitEndsWithFlag)
    /\ WF_vars(Stop)
    /\ WF_vars(Join)
    /\ WF_vars(Answer)
    /\ WF_vars(HandleBuffered)
    /\ WF_vars(ReadPipe)
    /\ WF_vars(Exit)
    /\ WF_vars(WatchCheckBuffered)
    /\ WF_vars(WatchRead)
    /\ WF_vars(WatchLastRead)
    /\ WF_vars(WatchStop)

-----------------------------------------------------------------------------
(* Invariants & Properties *)

\* Only one thread reads the input at a time: the reader reads, answers or
\* exits only once the watch has ended.
OneReader ==
    rphase \in {"answer", "reading", "exited"} => watch \in {"off", "done"}

\* Every line the client sent is handled once, in the order it was sent.
InOrder ==
    \A i \in 1..Len(handled) : handled[i] = i

\* Only EOF or a cancel of the waiting request ends its wait early.
OnlyItsCancel ==
    flag => (eofSent \/ \E i \in 1..Len(sent) : sent[i] = "cancel")

\* EOF ends fx, though the load never ends.
EofEndsFx ==
    eofSent ~> (rphase = "exited")

\* A cancel of the waiting request gets its answer, though the load never ends.
CancelAnswered ==
    (\E i \in 1..Len(sent) : sent[i] = "cancel") ~> (replied /= "none")

\* A request whose wait the watch saw cancelled is answered cancelled, also
\* when the load ended first.
ResultOnlyWithoutFlag == replied = "result" => ~flag

\* A cancel or EOF that had reached the input when the stop came is read,
\* so the request is not answered with its result.
StopReadsArrived == replied = "result" => ~atStop

\* With neither, the request waits for the load and gets its result.
LoadAnswers ==
    (load = "ended" /\ ~eofSent /\ \A i \in 1..Len(sent) : sent[i] /= "cancel")
        ~> (replied /= "none")

=============================================================================
