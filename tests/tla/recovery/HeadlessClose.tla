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
(* or ends. Every request fx sends opens at one place (`net_proxy.open`),  *)
(* so one action sends them all: the turn's next request, the same request *)
(* sent again once a refresh got a new sign-in after the gateway refused   *)
(* the first (the auth replay), and the safety review of a reply's tools.  *)
(* Every hook runs at one place too (`hooks_host` `Runtime.dispatchOn`),   *)
(* so one action runs the hooks before each send and before the tools. A   *)
(* running tool can send on its own, as web_fetch does, and a turn ends    *)
(* where every host saves its end (`session_adapter` `Session.commitTurn`).*)
(* The process ends in one of these ways:                                  *)
(* - Interrupt: SIGINT. In `fx ask` a Ctrl+C cancels the turn, as Esc      *)
(*   does. `fx acp` has no terminal of its own, so a SIGINT comes from     *)
(*   outside and is a close, as in the interactive app.                    *)
(* - Close: SIGTERM or SIGHUP, and in `fx acp` the end of its input while  *)
(*   a turn runs. The closer, which the interactive app shares, takes      *)
(*   three steps: its handler takes the signal and wakes the closer        *)
(*   thread; that thread saves every request in flight marked clean        *)
(*   (RequestRecovery.closeActive); then, after it stops fx's process      *)
(*   groups, it ends fx by the signal. Between the steps the turn's thread *)
(*   still runs: a request can start, a reply can arrive, and a running    *)
(*   tool can end. Once the save is done, the turn holds at its next send, *)
(*   hook, or tool start, so the saved records stay the last true state.   *)
(* - Kill: SIGKILL or a crash. The log stays as it was.                    *)
(* - Exit: the turn ended, or no turn ran. The host first claims the end   *)
(*   of fx (`closer.claimExit`), then fx ends normally. The claim waits    *)
(*   forever once the handler took a close signal, even before the save,   *)
(*   so only the closer ends fx then. A close signal after the claim ends  *)
(*   fx by that signal at once, as it would once the host gives the        *)
(*   signals back.                                                         *)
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
         "no_latch", "latch_skips_record_only", "replay_skips_hold",
         "exit_checks_latch_only", "eof_skips_claim", "review_skips_hold",
         "hook_skips_hold", "tool_send_skips_hold", "late_end_skips_hold"}

ASSUME /\ Host \in {"ask", "acp"}
       /\ Policy \in {"current", "design_a", "design_b"}
       /\ MaxReq \in Nat \ {0}
       /\ Bug \in Bugs
       /\ (Bug # "none" => Policy = "design_a")

VARIABLES
    phase,    \* "idle" (no turn yet), "send" (a request on the wire),
              \* "refused" (the gateway refused its sign-in, and a
              \* refresh runs), "reply" (its reply saved, tools not started),
              \* "tool" (tools run), "tooldone" (they ended), "done"
    sent,     \* requests the turn has sent
    turn,     \* the turn in the log: "none", "open", "cancelled", "done"
    rec,      \* the open turn's newest record: "none", "send", "clean"
    closed,   \* the request on the wire was closed: it writes no record
    replayed, \* the request on the wire is the auth replay, sent again
    taken,    \* "no", or the close signal the closer's handler took
    claimed,  \* the host's exit claimed the end of fx
    closing,  \* "no", or the close the closer has begun (its save is done)
    stepped,  \* the turn sent, ran a hook, or started a tool after the
              \* close's save
    hooked,   \* the hooks of the turn's coming step ran
    reviewed, \* the safety review of the reply's tools answered
    ended,    \* "no", or how the process ended
    endedIn   \* the phase the process was in when it ended

\* The steps beside the turn's sends and tools.
beside == <<hooked, reviewed>>

vars == <<phase, sent, turn, rec, closed, replayed, taken, claimed, closing,
          stepped, ended, endedIn, beside>>

Phases == {"idle", "send", "refused", "reply", "tool", "tooldone", "done"}
Ends == {"no", "int", "term", "hup", "eof", "kill", "exit"}

\* The ends a host treats as a close under this change.
CloseEnds == IF Host = "ask" THEN {"term", "hup"} ELSE {"int", "term", "hup", "eof"}

\* Whether the host saves the module's record with each send
\* (`AgentRuntimeDeps.save_recovery_record`). Only a request that keeps a
\* record registers for `closeActive`.
SavesRecords ==
    \/ Host = "ask"
    \/ Policy = "design_a" /\ Bug # "no_record"

Running == phase \in {"send", "refused", "reply", "tool", "tooldone"}
\* A request is in flight from its send until its reply is saved.
InFlight == phase \in {"send", "refused"}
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
    /\ replayed \in BOOLEAN
    /\ taken \in Ends
    /\ claimed \in BOOLEAN
    /\ closing \in Ends
    /\ stepped \in BOOLEAN
    /\ ended \in Ends
    /\ endedIn \in Phases
    /\ hooked \in BOOLEAN
    /\ reviewed \in BOOLEAN

Init ==
    /\ phase = "idle"
    /\ sent = 0
    /\ turn = "none"
    /\ rec = "none"
    /\ closed = FALSE
    /\ replayed = FALSE
    /\ taken = "no"
    /\ claimed = FALSE
    /\ closing = "no"
    /\ stepped = FALSE
    /\ ended = "no"
    /\ endedIn = "idle"
    /\ hooked = FALSE
    /\ reviewed = FALSE

\* What a send of `kind` needs: "next" is the turn's next request, and
\* "replay" the same request sent again after the gateway refused its
\* sign-in.
CanSend(kind) ==
    CASE kind = "next" -> phase \in {"idle", "tooldone"} /\ sent < MaxReq
      [] kind = "replay" -> phase = "refused"

\* The hold at the one place every send passes. replay_skips_hold plants
\* fx before the hold moved to the send, where only the next request's send
\* held; review_skips_hold plants fx before the hold moved to where every
\* request opens, where the safety review, sent from tool admission, did not
\* hold.
SendHeld(kind) ==
    /\ Held
    /\ ~(kind = "replay" /\ Bug = "replay_skips_hold")
    /\ ~(kind = "review" /\ Bug = "review_skips_hold")

\* The hold at the one place every hook runs. hook_skips_hold plants fx
\* before it, where the hooks before a send and before the tools ran after
\* the save.
HookHeld == Held /\ Bug # "hook_skips_hold"

\* Every model request leaves here. The next request's record goes in the
\* write before its send; a request that starts after the close's save is
\* closed at once under latch_skips_record_only, so it writes no record,
\* but it is still sent. The replay writes no record.
SendModel(kind) ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~SendHeld(kind)
    /\ CanSend(kind)
    /\ hooked
    /\ phase' = "send"
    /\ sent' = IF kind = "next" THEN sent + 1 ELSE sent
    /\ replayed' = (kind = "replay")
    /\ turn' = "open"
    /\ closed' = IF kind = "next" THEN Closing /\ Bug = "latch_skips_record_only" ELSE closed
    /\ rec' = IF kind = "next" /\ SavesRecords /\ ~closed' THEN "send" ELSE rec
    /\ stepped' = (stepped \/ Closing)
    /\ hooked' = FALSE
    /\ reviewed' = FALSE
    /\ UNCHANGED <<taken, claimed, closing, ended, endedIn>>

\* The hooks of the turn's coming step run: PreModelRequest before a send,
\* and PostModelRequest and PreToolUse before the reply's tools.
Hook ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~HookHeld
    /\ ~hooked
    /\ CanSend("next") \/ CanSend("replay") \/ phase = "reply"
    /\ hooked' = TRUE
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, reviewed>>

\* auto mode sends the reply's tools to the safety review, a model request
\* of its own that keeps no record, after their hooks ran.
Review ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~SendHeld("review")
    /\ phase = "reply"
    /\ hooked
    /\ ~reviewed
    /\ reviewed' = TRUE
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, hooked>>

\* The gateway refuses the request's sign-in, once for each request: a
\* refresh gets a new one, and the turn sends the same request again. The
\* request stays in flight with its record.
Refuse ==
    /\ ended = "no"
    /\ phase = "send"
    /\ ~replayed
    /\ phase' = "refused"
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside>>

\* The reply arrives, and the write that saves it clears the record, unless
\* the request was closed: then the clean record stays.
Respond ==
    /\ ended = "no"
    /\ phase = "send"
    /\ phase' = "reply"
    /\ rec' = IF closed THEN rec ELSE "none"
    /\ UNCHANGED <<sent, turn, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside>>

StartTools ==
    /\ ended = "no"
    /\ ~Held
    /\ phase = "reply"
    /\ reviewed
    /\ phase' = "tool"
    /\ stepped' = (stepped \/ Closing)
    /\ hooked' = FALSE
    /\ reviewed' = FALSE
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   ended, endedIn>>

\* A running tool sends a request of its own: web_fetch resolves and
\* connects past `net_proxy.open`, and each lookup and connect holds.
\* tool_send_skips_hold plants fx before they held.
ToolSend ==
    /\ ended = "no"
    /\ phase = "tool"
    /\ ~(Held /\ Bug # "tool_send_skips_hold")
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, beside>>

\* After the close's save, a cancel can still reach the turn, a client's
\* `session/cancel` or Esc, or the turn can fail, as an open that walked
\* away at its deadline does. The turn's end holds where every host saves
\* it, so the turn stays open for the next launch. late_end_skips_hold
\* plants fx before it, where the cancel ended the turn.
LateEnd ==
    /\ ended = "no"
    /\ Closing
    /\ Running
    /\ ~(Held /\ Bug # "late_end_skips_hold")
    /\ turn' = "cancelled"
    /\ rec' = "none"
    /\ stepped' = TRUE
    /\ UNCHANGED <<phase, sent, closed, replayed, taken, claimed, closing,
                   ended, endedIn, beside>>

\* The tools end, and their results are saved. A tool that started before
\* the close's save runs to its end: the closer's `stopAll` stops only the
\* process groups fx lists, such as a sign-in helper or git, not a running
\* shell command.
ToolsEnd ==
    /\ ended = "no"
    /\ phase = "tool"
    /\ phase' = "tooldone"
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside>>

\* The turn ends and is committed.
Finish ==
    /\ ended = "no"
    /\ phase = "tooldone"
    /\ phase' = "done"
    /\ turn' = "done"
    /\ rec' = "none"
    /\ UNCHANGED <<sent, closed, replayed, taken, claimed, closing, stepped,
                   ended, endedIn, beside>>

End(how) ==
    /\ ended' = how
    /\ endedIn' = phase
    /\ UNCHANGED <<phase, sent, closed, replayed, taken, claimed, closing, stepped,
                   beside>>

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
    /\ rec' = IF InFlight THEN "clean" ELSE rec
    /\ End(how)

\* Whether the closer takes `how`: a close end in a host that has the
\* closer. `fx acp`'s end of input closes only while a turn runs; with no
\* turn, the server just ends. int_closes plants a Ctrl+C that `fx ask`
\* closes on.
Closes(how) ==
    \/ /\ Policy # "current"
       /\ ~(Policy = "design_b" /\ Host = "ask")
       /\ how \in CloseEnds \ {"eof"}
    \/ /\ Policy # "current"
       /\ how = "eof" /\ Host = "acp" /\ Running /\ Bug # "eof_cancels"
    \/ /\ Host = "ask" /\ how = "int" /\ Running /\ Bug = "int_closes"

\* The closer's handler takes the signal and wakes the closer thread. No
\* save has happened yet, so the turn's thread still runs.
Take(how) ==
    /\ taken' = how
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, claimed, closing,
                   stepped, ended, endedIn, beside>>

\* The closer thread's first step: `closeActive` saves the request in
\* flight marked clean and closes it, and sets the latch. The turn stays
\* open.
CloseSave ==
    /\ ended = "no"
    /\ taken # "no"
    /\ closing = "no"
    /\ rec' = IF InFlight /\ SavesRecords /\ Bug # "close_skips_save"
                 THEN "clean" ELSE rec
    /\ closed' = (closed \/ InFlight)
    /\ closing' = taken
    /\ UNCHANGED <<phase, sent, turn, replayed, taken, claimed, stepped, ended,
                   endedIn, beside>>

\* The closer's last step, after `stopAll`: fx ends by the signal.
CloseExit ==
    /\ ended = "no"
    /\ Closing
    /\ ended' = closing
    /\ endedIn' = phase
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, beside>>

\* eof_skips_claim plants `fx acp` before this change: its end of input
\* closes on the reader's own thread without the closer's claim, so after
\* the handler took a signal it saves again and ends fx with status 0.
UnclaimedEofEnd ==
    /\ rec' = IF InFlight /\ SavesRecords THEN "clean" ELSE rec
    /\ UNCHANGED turn
    /\ End("eof")

\* What fx does for `how`, the signal or the end of input, while it runs.
\* Once the closer took a close, a second close, a signal or the end of
\* input, changes nothing: the end of input takes the same claim
\* (`closer.claimClose`).
Signal(how) ==
    /\ ended = "no"
    /\ (taken # "no" => how = "kill" \/ (how = "eof" /\ Bug = "eof_skips_claim"))
    /\ CASE how = "kill" -> DieEnd(how)
         [] taken # "no" -> UnclaimedEofEnd
         \* The host's exit claimed the end: the handler ends fx by the
         \* signal at once, as the signal's own action would.
         [] claimed -> DieEnd(how)
         [] Closes(how) -> Take(how)
         \* No turn runs: fx ends normally, whatever ended it.
         [] ~Running -> DieEnd(how)
         [] Policy = "current" ->
              IF Host = "ask"
              THEN IF how \in {"int", "term"} THEN CancelEnd(how) ELSE DieEnd(how)
              ELSE IF how = "eof" THEN CancelEnd(how) ELSE DieEnd(how)
         [] Host = "ask" /\ how = "int" -> CancelEnd(how)
         [] Policy = "design_b" /\ Host = "ask" -> CancelKeepingRecordEnd(how)
         [] Host = "acp" /\ how = "eof" /\ Bug = "eof_cancels" -> CancelEnd(how)

HostSignals == IF Host = "ask" THEN {"int", "term", "hup", "kill"}
               ELSE {"int", "term", "hup", "eof", "kill"}

\* The turn ended or never started: the host claims the end of fx before
\* it gives the signals back. Once the handler took a close signal the
\* claim holds the host for good, and the closer ends fx.
\* exit_checks_latch_only plants fx before this change, where the host
\* looked only at the save's latch.
ClaimExit ==
    /\ ended = "no"
    /\ ~claimed
    /\ phase \in {"idle", "done"}
    /\ IF Bug = "exit_checks_latch_only" THEN ~Closing ELSE taken = "no"
    /\ claimed' = TRUE
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, closing,
                   stepped, ended, endedIn, beside>>

\* The claim is the host's, and fx ends normally.
Exit ==
    /\ ended = "no"
    /\ claimed
    /\ DieEnd("exit")

Done ==
    /\ ended # "no"
    /\ UNCHANGED vars

Next ==
    \/ \E kind \in {"next", "replay"} : SendModel(kind)
    \/ Hook
    \/ Review
    \/ ToolSend
    \/ LateEnd
    \/ Refuse
    \/ Respond
    \/ StartTools
    \/ ToolsEnd
    \/ Finish
    \/ \E how \in HostSignals : Signal(how)
    \/ CloseSave
    \/ CloseExit
    \/ ClaimExit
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

\* Once the close has saved the turn, the turn takes no new step: no send,
\* the auth replay, the safety review, and a running tool's own included,
\* no hook, no tool start, and no end of a turn that did not complete, so
\* the next launch repeats nothing the log does not show.
NoStepAfterClose ==
    ~stepped

\* `fx ask`'s Ctrl+C cancels the turn, and nothing continues it.
InterruptCancels ==
    (Host = "ask" /\ ended = "int") => turn # "open"

\* A kill with a request in flight, before any close saved it, leaves the
\* record of that send, so the next launch counts the death and the crash
\* guard can stop a request that kills fx again and again. A kill after a
\* close's save leaves the clean record, which is the last true state.
KillCounts ==
    (ended = "kill" /\ endedIn \in {"send", "refused"} /\ ~closed) => rec = "send"

\* A turn that ended stays ended.
DoneStays ==
    endedIn = "done" => turn = "done"

\* One decision ends fx: once the closer's handler took a close signal, fx
\* ends by that signal or by a kill, never by the host's own exit, even
\* when the turn ended before the save.
OneEnd ==
    (taken # "no" /\ ended # "no") => ended \in {taken, "kill"}
=============================================================================
