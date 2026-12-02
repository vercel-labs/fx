---------------------------- MODULE HeadlessClose ----------------------------
(***************************************************************************)
(* How `fx ask` and `fx acp` end when a signal, or the end of the client's *)
(* input, reaches them in the middle of a turn, and what the next launch   *)
(* can do with that turn.                                                  *)
(*                                                                         *)
(* Resume.tla models the interactive app across its exits. This model     *)
(* takes its launch rule as given and checks the headless hosts' ends. A   *)
(* launch, `fx --resume` or an ACP prompt with `continueRecovery`,         *)
(* continues a turn the log left open. The turn's newest record decides    *)
(* whether that end counts as a death: a record saved with its send counts *)
(* (the crash guard asks the user after two), and one marked clean by a    *)
(* close does not. A turn ended `cancel` is never continued.               *)
(*                                                                         *)
(* One process runs one turn, which sends up to MaxReq requests. Each      *)
(* reply is saved, its tools start and end, and then the turn sends again  *)
(* or ends. The process ends in one of these ways:                         *)
(* - Interrupt: SIGINT. In `fx ask` a Ctrl+C cancels the turn, as Esc      *)
(*   does. `fx acp` has no terminal of its own, so a SIGINT comes from     *)
(*   outside and is a close, as in the interactive app.                    *)
(* - Close: SIGTERM or SIGHUP, and in `fx acp` the end of its input while  *)
(*   a turn runs. The closer, which the interactive app shares, takes two  *)
(*   steps: it saves every request in flight marked clean                  *)
(*   (RequestRecovery.closeActive), then, after it stops fx's process      *)
(*   groups, it ends fx by the signal. Between the two steps the turn's    *)
(*   thread still runs: a reply can arrive and a killed tool can end. Once *)
(*   the save is done, the turn holds at its next send or tool start, so   *)
(*   the saved records stay the last true state.                           *)
(* - Kill: SIGKILL or a crash. The log stays as it was.                    *)
(* - Exit: the turn ended, or no turn ran, and fx ends normally.           *)
(*                                                                         *)
(* Policy selects fx's behavior:                                           *)
(* - "current", fx before this change. `fx ask` cancels on SIGTERM, as on  *)
(*   SIGINT, and dies on SIGHUP. `fx acp` dies on every signal once it has *)
(*   stopped its hook groups, and the end of its input cancels the running *)
(*   turn. `fx acp` saves no record, so the crash guard never sees its     *)
(*   deaths.                                                               *)
(* - "design_a", this change: both hosts close on their close signals     *)
(*   through the closer, `fx acp` closes on the end of its input while a   *)
(*   turn runs, and `fx acp` saves the record with each send.              *)
(* - "design_b", the smaller change: `fx ask` keeps its cancel path on     *)
(*   SIGTERM and SIGHUP and only keeps the record, marked clean; `fx acp`  *)
(*   gets the closer and closes on the end of input, but saves no record.  *)
(*                                                                         *)
(* `fx acp`'s part of "design_a" has not landed yet: today `fx acp` is     *)
(* "current" (headless-close-acp-current-*.cfg).                          *)
(*                                                                         *)
(* Bug plants one defect in "design_a". Each config names the one rule     *)
(* that must catch it.                                                     *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    Host,    \* "ask" or "acp"
    Policy,  \* "current", "design_a", or "design_b"
    MaxReq,  \* requests the turn may send
    Bug      \* "none", or the name of one planted defect

Bugs == {"none", "int_closes", "close_skips_save", "eof_cancels", "no_record",
         "no_latch", "latch_skips_record_only"}

ASSUME /\ Host \in {"ask", "acp"}
       /\ Policy \in {"current", "design_a", "design_b"}
       /\ MaxReq \in Nat \ {0}
       /\ Bug \in Bugs
       /\ (Bug # "none" => Policy = "design_a")

VARIABLES
    phase,    \* "idle" (no turn yet), "send" (a request on the wire),
              \* "reply" (its reply saved, tools not started),
              \* "tool" (tools run), "tooldone" (they ended), "done"
    sent,     \* requests the turn has sent
    turn,     \* the turn in the log: "none", "open", "cancelled", "done"
    rec,      \* the open turn's newest record: "none", "send", "clean"
    closed,   \* the request on the wire was closed: it writes no record
    closing,  \* "no", or the close the closer has begun (its save is done)
    stepped,  \* the turn sent or started a tool after the close's save
    ended,    \* "no", or how the process ended
    endedIn   \* the phase the process was in when it ended

vars == <<phase, sent, turn, rec, closed, closing, stepped, ended, endedIn>>

Phases == {"idle", "send", "reply", "tool", "tooldone", "done"}
Ends == {"no", "int", "term", "hup", "eof", "kill", "exit"}

\* The ends a host treats as a close under this change.
CloseEnds == IF Host = "ask" THEN {"term", "hup"} ELSE {"int", "term", "hup", "eof"}

\* Whether the host saves the module's record with each send
\* (`AgentRuntimeDeps.save_recovery_record`). Only a request that keeps a
\* record registers for `closeActive`.
SavesRecords ==
    \/ Host = "ask"
    \/ Policy = "design_a" /\ Bug # "no_record"

Running == phase \in {"send", "reply", "tool", "tooldone"}
Closing == closing # "no"

\* The latch: once the close's save is done, the turn neither sends nor
\* starts a tool.
Held == Closing /\ Bug \notin {"no_latch", "latch_skips_record_only"}

TypeOK ==
    /\ phase \in Phases
    /\ sent \in 0..MaxReq
    /\ turn \in {"none", "open", "cancelled", "done"}
    /\ rec \in {"none", "send", "clean"}
    /\ closed \in BOOLEAN
    /\ closing \in Ends
    /\ stepped \in BOOLEAN
    /\ ended \in Ends
    /\ endedIn \in Phases

Init ==
    /\ phase = "idle"
    /\ sent = 0
    /\ turn = "none"
    /\ rec = "none"
    /\ closed = FALSE
    /\ closing = "no"
    /\ stepped = FALSE
    /\ ended = "no"
    /\ endedIn = "idle"

\* The turn's next request: its record goes in the write before the send.
\* A request that starts after the close's save is closed at once under
\* latch_skips_record_only, so it writes no record, but it is still sent.
Send ==
    /\ ended = "no"
    /\ ~Held
    /\ phase \in {"idle", "tooldone"}
    /\ sent < MaxReq
    /\ phase' = "send"
    /\ sent' = sent + 1
    /\ turn' = "open"
    /\ closed' = (Closing /\ Bug = "latch_skips_record_only")
    /\ rec' = IF SavesRecords /\ ~closed' THEN "send" ELSE rec
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<closing, ended, endedIn>>

\* The reply arrives, and the write that saves it clears the record, unless
\* the request was closed: then the clean record stays.
Respond ==
    /\ ended = "no"
    /\ phase = "send"
    /\ phase' = "reply"
    /\ rec' = IF closed THEN rec ELSE "none"
    /\ UNCHANGED <<sent, turn, closed, closing, stepped, ended, endedIn>>

StartTools ==
    /\ ended = "no"
    /\ ~Held
    /\ phase = "reply"
    /\ phase' = "tool"
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<sent, turn, rec, closed, closing, ended, endedIn>>

\* The tools end, or the closer's `stopAll` kills them, and their results
\* are saved.
ToolsEnd ==
    /\ ended = "no"
    /\ phase = "tool"
    /\ phase' = "tooldone"
    /\ UNCHANGED <<sent, turn, rec, closed, closing, stepped, ended, endedIn>>

\* The turn ends and is committed.
Finish ==
    /\ ended = "no"
    /\ phase = "tooldone"
    /\ phase' = "done"
    /\ turn' = "done"
    /\ rec' = "none"
    /\ UNCHANGED <<sent, closed, closing, stepped, ended, endedIn>>

End(how) ==
    /\ ended' = how
    /\ endedIn' = phase
    /\ UNCHANGED <<phase, sent, closed, closing, stepped>>

\* The running turn is cancelled, as Esc does: it is committed `cancel`
\* and its record is cleared.
CancelEnd(how) ==
    /\ turn' = IF Running THEN "cancelled" ELSE turn
    /\ rec' = IF Running THEN "none" ELSE rec
    /\ End(how)

\* The process dies: the log stays as it was.
DieEnd(how) ==
    /\ UNCHANGED <<turn, rec>>
    /\ End(how)

\* design_b's `fx ask`: the cancel path, keeping the record marked clean.
CancelKeepingRecordEnd(how) ==
    /\ turn' = IF Running THEN "cancelled" ELSE turn
    /\ rec' = IF phase = "send" THEN "clean" ELSE rec
    /\ End(how)

\* The closer's first step: `closeActive` saves the request in flight marked
\* clean and closes it. The turn stays open.
CloseSave(how) ==
    /\ rec' = IF phase = "send" /\ SavesRecords /\ Bug # "close_skips_save"
                 THEN "clean" ELSE rec
    /\ closed' = (closed \/ phase = "send")
    /\ closing' = how
    /\ UNCHANGED <<phase, sent, turn, stepped, ended, endedIn>>

\* The closer's last step, after `stopAll`: fx ends by the signal.
CloseExit ==
    /\ ended = "no"
    /\ Closing
    /\ ended' = closing
    /\ endedIn' = phase
    /\ UNCHANGED <<phase, sent, turn, rec, closed, closing, stepped>>

\* What fx does for `how`, the signal or the end of input, while it runs.
\* A second close signal while the closer runs changes nothing.
Signal(how) ==
    /\ ended = "no"
    /\ (Closing => how = "kill")
    /\ \/ /\ ~Running
          \* No turn runs: fx ends normally, whatever ended it.
          /\ DieEnd(how)
       \/ /\ Running
          /\ CASE how = "kill" -> DieEnd(how)
               [] Policy = "current" ->
                    IF Host = "ask"
                    THEN IF how \in {"int", "term"} THEN CancelEnd(how) ELSE DieEnd(how)
                    ELSE IF how = "eof" THEN CancelEnd(how) ELSE DieEnd(how)
               [] Host = "ask" /\ how = "int" ->
                    IF Bug = "int_closes" THEN CloseSave(how) ELSE CancelEnd(how)
               [] Policy = "design_b" /\ Host = "ask" -> CancelKeepingRecordEnd(how)
               [] Host = "acp" /\ how = "eof" /\ Bug = "eof_cancels" -> CancelEnd(how)
               [] OTHER -> CloseSave(how)

HostSignals == IF Host = "ask" THEN {"int", "term", "hup", "kill"}
               ELSE {"int", "term", "hup", "eof", "kill"}

\* The turn ended or never started, and fx ends normally.
Exit ==
    /\ ended = "no"
    /\ ~Closing
    /\ phase \in {"idle", "done"}
    /\ DieEnd("exit")

Done ==
    /\ ended # "no"
    /\ UNCHANGED vars

Next ==
    \/ Send
    \/ Respond
    \/ StartTools
    \/ ToolsEnd
    \/ Finish
    \/ \E how \in HostSignals : Signal(how)
    \/ CloseExit
    \/ Exit
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules, read after the process ended.                                    *)

\* A close in the middle of a turn leaves it for the next launch to continue.
CloseResumes ==
    (ended \in CloseEnds /\ endedIn # "done" /\ endedIn # "idle") => turn = "open"

\* A close is never counted as a death, so it never brings the crash
\* guard's question.
NoFalseCrash ==
    ended \in CloseEnds => rec # "send"

\* Once the close has saved the turn, the turn takes no new step: no send
\* and no tool start, so the next launch repeats nothing the log does not
\* show.
NoStepAfterClose ==
    ~stepped

\* `fx ask`'s Ctrl+C cancels the turn, and nothing continues it.
InterruptCancels ==
    (Host = "ask" /\ ended = "int") => turn # "open"

\* A kill with a request on the wire, before any close saved it, leaves the
\* record of that send, so the next launch counts the death and the crash
\* guard can stop a request that kills fx again and again. A kill after a
\* close's save leaves the clean record, which is the last true state.
KillCounts ==
    (ended = "kill" /\ endedIn = "send" /\ ~closed) => rec = "send"

\* A turn that ended stays ended.
DoneStays ==
    endedIn = "done" => turn = "done"
=============================================================================
