---------------------------- MODULE HeadlessClose ----------------------------
(***************************************************************************)
(* How `fx ask` and `fx acp` end when a signal, or the end of the client's *)
(* input, reaches them in the middle of a turn, and what the next launch   *)
(* can do with that turn.                                                  *)
(*                                                                         *)
(* Resume.tla models the interactive app across its exits. This model      *)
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
(* Every child fx starts goes through one door (`process_group.spawn`),    *)
(* hooks included, and a step's matching hooks start as a group, each      *)
(* start through the hold, so one action starts the next hook before each  *)
(* send and before the tools. A running tool can send on its own, as       *)
(* web_fetch does, and a turn ends where every host saves its end          *)
(* (`session_adapter` `Session.commitTurn`).                               *)
(* The door lists each child with its owner, the turn whose hooks started  *)
(* it or fx itself, and with how it stops. A terminal (a tty command's     *)
(* shell, which runs on beside the turn) belongs to fx and stops by its    *)
(* own stop: hang-up, grace, kill, record marked lost, and only then its   *)
(* launcher. A launcher killed first loses its terminal, and nothing ends  *)
(* the command. When fx dies, the launcher's watchdog kills the shell's    *)
(* group. A start takes its slot in one step with the check that no        *)
(* stop began, and the stop waits for the starts that took a slot. One     *)
(* helper stands for the children fx starts beside the turn: git, a        *)
(* sign-in helper, a server.                                               *)
(* The process ends in one of these ways:                                  *)
(* - Interrupt: SIGINT. In `fx ask` a Ctrl+C cancels the turn, as Esc      *)
(*   does. `fx acp` has no terminal of its own, so a SIGINT comes from     *)
(*   outside and is a close, as in the interactive app.                    *)
(* - Close: SIGTERM or SIGHUP, and in `fx acp` the end of its input while  *)
(*   a turn runs. The closer, which the interactive app shares, takes      *)
(*   five steps: its handler takes the signal and wakes the closer         *)
(*   thread; that thread saves every request in flight marked clean        *)
(*   (RequestRecovery.closeActive); it marks each open session's turn      *)
(*   under that session's lock (Session.markClosing); it stops every       *)
(*   process fx started, the running tools' commands included, and waits   *)
(*   for them; then it ends fx by the signal. Between the steps the turn's *)
(*   thread still runs: a request can start, a reply can arrive, a running *)
(*   tool can end, and the turn can end. Once the save is done, the turn   *)
(*   holds at its next send, hook, or tool start, and once the closer      *)
(*   marked the session, the session refuses the end of a turn that did    *)
(*   not complete, so the saved records stay the last true state. A tool   *)
(*   whose command the close stopped holds too and saves no end.           *)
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
(* - "design_a", this change: both hosts close on their close signals      *)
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
         "hook_skips_hold", "tool_send_skips_hold", "late_end_skips_hold",
         "close_skips_stop", "stopped_tool_saves", "group_skips_hold",
         "check_then_lock", "failed_end_skips_check",
         "no_cancel_mark", "close_ignores_cancel", "ack_before_durable",
         "mark_not_synced", "late_cancel_marks", "late_cancel_acked",
         "close_kills_launcher",
         "cancel_stops_process_entry", "reserve_then_check",
         "wait_skips_reserved"}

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
    stepped,  \* the turn sent, started a hook, or started a tool after the
              \* close's save
    hooked,   \* how many hooks of the turn's coming step have started, of Group
    reviewed, \* the safety review of the reply's tools answered
    ended,    \* "no", or how the process ended
    endedIn,  \* the phase the process was in when it ended
    procs,    \* the running tools' processes, such as a shell command:
              \* "none", "running", or "stopped" by the close
    stopRan,  \* the close stopped every process fx started
    term,     \* a terminal's command, which belongs to fx: "none", "running",
              \* "stopped" by the terminal's own stop or its watchdog, or
              \* "lost": its launcher ended first, and the command runs on
    helper,   \* a child fx starts beside the turn: "none", "reserved" (it
              \* took its slot and spawns), "running", "stopped", "ended"
    helperChecked, \* reserve_then_check only: the start passed its check and
                   \* has not taken its slot yet
    flagged,  \* the closer marked the session (`Session.markClosing`): from
              \* then on the session refuses every end of a turn that did not
              \* complete, but the closer's own
    earlyEnd, \* a turn end took the session's lock before the closer marked
              \* it, so it came first and stands
    checked,  \* check_then_lock only: an end passed its check, outside the
              \* session's lock, and has not written yet
    \* The person's cancel of the running turn:
    \* - asked: fx has the cancel in memory (the turn's cancel flag);
    \* - mark: the turn's cancel mark in the log: "none", "written" (in the
    \*   kernel, which a kill keeps and a power loss can lose), or "synced";
    \* - acked: fx told the person that the turn is cancelled;
    \* - atSave: the cancel was asked when the close's save ran;
    \* - slow: the close could not save the mark within its shared wait;
    \* - badClean: a close wrote a clean record after the cancel was asked.
    cn

\* The steps beside the turn's sends and tools.
beside == <<hooked, reviewed>>

\* The closer's mark of the session, and the turn ends around it.
marks == <<flagged, earlyEnd, checked>>

\* The matching hooks of one step, which start as a group; TLA interleaves
\* their starts, each through the hold.
Group == 2

\* The processes fx started, and the close's stop of them.
processes == <<procs, stopRan, term, helper, helperChecked>>

OldVars == <<phase, sent, turn, rec, closed, replayed, taken, claimed, closing,
             stepped, ended, endedIn, beside, processes, marks>>
vars == <<phase, sent, turn, rec, closed, replayed, taken, claimed, closing,
          stepped, ended, endedIn, beside, processes, marks, cn>>

Phases == {"idle", "send", "refused", "reply", "tool", "tooldone", "done"}
Ends == {"no", "int", "term", "hup", "eof", "kill", "power", "exit"}
Marks == {"none", "written", "synced"}
NoCancel == [asked |-> FALSE, mark |-> "none", acked |-> FALSE, atSave |-> FALSE,
             slow |-> FALSE, badClean |-> FALSE]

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
    /\ hooked \in 0..Group
    /\ reviewed \in BOOLEAN
    /\ procs \in {"none", "running", "stopped"}
    /\ stopRan \in BOOLEAN
    /\ term \in {"none", "running", "stopped", "lost"}
    /\ helper \in {"none", "reserved", "running", "stopped", "ended"}
    /\ helperChecked \in BOOLEAN
    /\ flagged \in BOOLEAN
    /\ earlyEnd \in BOOLEAN
    /\ checked \in BOOLEAN
    /\ cn \in [asked: BOOLEAN, mark: Marks, acked: BOOLEAN, atSave: BOOLEAN,
              slow: BOOLEAN, badClean: BOOLEAN]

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
    /\ hooked = 0
    /\ reviewed = FALSE
    /\ procs = "none"
    /\ stopRan = FALSE
    /\ term = "none"
    /\ helper = "none"
    /\ helperChecked = FALSE
    /\ flagged = FALSE
    /\ earlyEnd = FALSE
    /\ checked = FALSE
    /\ cn = NoCancel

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

\* The hold at the one place every hook process starts, for each start of a
\* step's group. hook_skips_hold plants fx before the hooks held, where the
\* hooks before a send and before the tools started after the save;
\* group_skips_hold plants fx where only a group's first start held, so the
\* next hook of the group started after the save.
HookHeld ==
    /\ Held
    /\ Bug # "hook_skips_hold"
    /\ ~(Bug = "group_skips_hold" /\ hooked > 0)

\* Every model request leaves here. The next request's record goes in the
\* write before its send; a request that starts after the close's save is
\* closed at once under latch_skips_record_only, so it writes no record,
\* but it is still sent. The replay writes no record.
SendModel(kind) ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~SendHeld(kind)
    /\ ~cn.asked
    /\ CanSend(kind)
    /\ hooked = Group
    /\ phase' = "send"
    /\ sent' = IF kind = "next" THEN sent + 1 ELSE sent
    /\ replayed' = (kind = "replay")
    /\ turn' = "open"
    /\ closed' = IF kind = "next" THEN Closing /\ Bug = "latch_skips_record_only" ELSE closed
    /\ rec' = IF kind = "next" /\ SavesRecords /\ ~closed' THEN "send" ELSE rec
    /\ stepped' = (stepped \/ Closing)
    /\ hooked' = 0
    /\ reviewed' = FALSE
    /\ UNCHANGED <<taken, claimed, closing, ended, endedIn, processes, marks, cn>>

\* The next hook start of the turn's coming step: SessionStart and
\* UserPromptSubmit before the first send, Stop before a continuation send,
\* PreToolUse before the tools, and PostToolUse after them.
Hook ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~HookHeld
    /\ hooked < Group
    /\ CanSend("next") \/ CanSend("replay") \/ phase = "reply"
    /\ hooked' = hooked + 1
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, reviewed, processes, marks, cn>>

\* auto mode sends the reply's tools to the safety review, a model request
\* of its own that keeps no record, after their hook starts.
Review ==
    /\ ended = "no"
    /\ ~claimed
    /\ ~SendHeld("review")
    /\ phase = "reply"
    /\ hooked = Group
    /\ ~reviewed
    /\ reviewed' = TRUE
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, hooked, processes, marks, cn>>

\* The gateway refuses the request's sign-in, once for each request: a
\* refresh gets a new one, and the turn sends the same request again. The
\* request stays in flight with its record.
Refuse ==
    /\ ended = "no"
    /\ phase = "send"
    /\ ~replayed
    /\ phase' = "refused"
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside, processes, marks, cn>>

\* The reply arrives, and the write that saves it clears the record, unless
\* the request was closed: then the clean record stays.
Respond ==
    /\ ended = "no"
    /\ phase = "send"
    /\ phase' = "reply"
    /\ rec' = IF closed THEN rec ELSE "none"
    /\ UNCHANGED <<sent, turn, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside, processes, marks, cn>>

\* The reply's tools start. Some run a process of their own, as a shell
\* command does; others run in fx, as web_fetch does. A tty command starts a
\* terminal, which runs on beside the turn.
StartTools ==
    /\ ended = "no"
    /\ ~Held
    /\ ~cn.asked
    /\ phase = "reply"
    /\ reviewed
    /\ phase' = "tool"
    /\ stepped' = (stepped \/ Closing)
    /\ hooked' = 0
    /\ reviewed' = FALSE
    /\ procs' \in {"none", "running"}
    /\ term' \in IF term = "none" THEN {"none", "running"} ELSE {term}
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   ended, endedIn, stopRan, helper, helperChecked, marks, cn>>

\* A running tool sends a request of its own: web_fetch resolves and
\* connects past `net_proxy.open`, and each lookup and connect holds.
\* tool_send_skips_hold plants fx before they held.
ToolSend ==
    /\ ended = "no"
    /\ phase = "tool"
    /\ ~(Held /\ Bug # "tool_send_skips_hold")
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, beside, processes, marks, cn>>

\* After the close's save, a cancel can still reach the turn, a client's
\* `session/cancel` or Esc, or the turn can fail, as an open that walked
\* away at its deadline does. kind "end" commits the turn `cancel` or
\* `failed` (`Session.commitTurn`); kind "drop" closes it as superseded, as
\* a host drops a turn it leaves out and as fx drops a resumed continuation
\* that failed (`Session.dropOpenTurn`, `Session.endFailedContinuation`).
\* Each is one write, under the session's lock, that reads the closer's
\* flag there (`Session.admit`): before the closer marked the session
\* the end comes first and stands, and after it the write is refused, so
\* the turn stays open for the next launch. late_end_skips_hold plants fx
\* before any check, failed_end_skips_check plants the drop of a failed
\* continuation without one, and check_then_lock reads the flag apart from
\* the write (EndCheck, then EndWrite), as fx did when it checked before
\* it took the lock.
EndKinds == {"end", "drop"}

\* Whether an end of `kind` writes without reading the closer's flag.
SkipsFlag(kind) ==
    \/ Bug = "late_end_skips_hold"
    \/ kind = "drop" /\ Bug = "failed_end_skips_check"

\* The end's write: the turn ends, and the next launch reads no record in
\* it, because a turn's end wins over every record saved in the turn, the
\* clean one a close's save left included (`Session.interruptedRequest`).
\* An end after the closer's mark is a step after the close.
EndWrites ==
    /\ turn' = "cancelled"
    /\ rec' = "none"
    /\ earlyEnd' = ~flagged
    /\ stepped' = (stepped \/ flagged)

LateEnd(kind) ==
    /\ ended = "no"
    /\ Closing
    /\ Running
    /\ turn = "open"
    /\ Bug # "check_then_lock"
    /\ ~(flagged /\ ~SkipsFlag(kind))
    /\ EndWrites
    /\ UNCHANGED <<phase, sent, closed, replayed, taken, claimed, closing,
                   ended, endedIn, beside, processes, flagged, checked, cn>>

\* check_then_lock: the end reads the flag before it takes the session's
\* lock ...
EndCheck ==
    /\ ended = "no"
    /\ Closing
    /\ Running
    /\ turn = "open"
    /\ Bug = "check_then_lock"
    /\ ~checked
    /\ ~flagged
    /\ checked' = TRUE
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, processes, flagged,
                   earlyEnd, cn>>

\* ... and writes once it holds the lock, without reading the flag again.
EndWrite ==
    /\ ended = "no"
    /\ checked
    /\ turn = "open"
    /\ checked' = FALSE
    /\ EndWrites
    /\ UNCHANGED <<phase, sent, closed, replayed, taken, claimed, closing,
                   ended, endedIn, beside, processes, flagged, cn>>

\* The tools end, and their results are saved. A tool can end on its own
\* after the close's save, until the close stops its process. One whose
\* process the close stopped, a command or the server an MCP call waits
\* on, saves no end: its thread holds (`close_latch.holdToolEnd`), so the
\* log keeps the call running, and the next launch tells the model it may
\* have partly run. stopped_tool_saves plants a stopped command whose
\* cancelled result is saved.
ToolsEnd ==
    /\ ended = "no"
    /\ phase = "tool"
    /\ (procs # "stopped" \/ Bug = "stopped_tool_saves")
    /\ phase' = "tooldone"
    /\ procs' = IF procs = "running" THEN "none" ELSE procs
    /\ UNCHANGED <<sent, turn, rec, closed, replayed, taken, claimed, closing,
                   stepped, ended, endedIn, beside, stopRan, term, helper,
                   helperChecked, marks, cn>>

\* The turn ends and is committed. A cancel wins over a turn that has not
\* ended yet.
Finish ==
    /\ ended = "no"
    /\ ~cn.asked
    /\ phase = "tooldone"
    /\ phase' = "done"
    /\ turn' = "done"
    /\ rec' = "none"
    /\ UNCHANGED <<sent, closed, replayed, taken, claimed, closing, stepped,
                   ended, endedIn, beside, processes, marks, cn>>

\* The process ends, and its terminal with it: fx's exit ends the terminal
\* by its own stop, and when fx dies, by a signal or a kill, the end of fx
\* closes the launcher's pipe, and the launcher's watchdog kills the shell's
\* group. A job the shell runs in a group of its own and that ignores the
\* hang-up can outlive that, as `tests/tla/terminal/TerminalLifecycle.tla`
\* says of a crash; the model's command is the shell's group. A lost
\* terminal has no launcher left to end it.
Ended(t) == IF t = "running" THEN "stopped" ELSE t

\* fx's own end stops the children the door lists, by its signal forwarder
\* or its exit hook (`tests/tla/process_group/ProcessGroup.tla`); a kill
\* leaves them.
HelperAtEnd(how) ==
    IF how # "kill" /\ helper \in {"reserved", "running"} THEN "stopped" ELSE helper

End(how, t) ==
    /\ ended' = how
    /\ endedIn' = phase
    /\ term' = t
    /\ helper' = HelperAtEnd(how)
    /\ UNCHANGED <<phase, sent, closed, replayed, taken, claimed, closing, stepped,
                   beside, procs, stopRan, helperChecked, marks, cn>>

\* The running turn is cancelled, as Esc does: it is committed `cancel`
\* and its record is cleared.
CancelEnd(how) ==
    /\ turn' = IF Running THEN "cancelled" ELSE turn
    /\ rec' = IF Running THEN "none" ELSE rec
    /\ End(how, Ended(term))

\* The process dies: the log stays as it was.
DieEnd(how) ==
    /\ UNCHANGED <<turn, rec, marks>>
    /\ End(how, Ended(term))

\* design_b's `fx ask`: the cancel path, keeping the record marked clean.
CancelKeepingRecordEnd(how) ==
    /\ turn' = IF Running THEN "cancelled" ELSE turn
    /\ rec' = IF InFlight THEN "clean" ELSE rec
    /\ End(how, Ended(term))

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
                   stepped, ended, endedIn, beside, processes, marks, cn>>

\* Whether the close honors a cancel that came first. no_cancel_mark is fx
\* today, which has no cancel mark; close_ignores_cancel is a design whose
\* close saves the turn as closed anyway.
Honors == cn.asked /\ Bug \notin {"no_cancel_mark", "close_ignores_cancel"}

\* The closer thread's first step: `closeActive` saves the request in
\* flight marked clean and closes it, and sets the latch. The turn stays
\* open. For a turn the person cancelled, the close saves the cancel's mark
\* and syncs it instead, within one wait of at most a second shared by every
\* cancelled turn, and writes no clean record (Honors). A disk that does not
\* take the mark within that wait leaves it unsaved (slow).
CloseSave ==
    /\ ended = "no"
    /\ taken # "no"
    /\ closing = "no"
    /\ rec' = IF ~Honors /\ InFlight /\ SavesRecords /\ Bug # "close_skips_save"
                 THEN "clean" ELSE rec
    /\ closed' = (closed \/ InFlight)
    /\ closing' = taken
    /\ \E slow \in (IF Honors /\ turn = "open" /\ cn.mark # "synced" THEN BOOLEAN ELSE {FALSE}) :
         cn' = [cn EXCEPT !.mark = IF Honors /\ turn = "open" /\ ~slow THEN "synced" ELSE @,
                          !.slow = slow,
                          !.atSave = cn.asked,
                          !.badClean = @ \/ (cn.asked /\ rec' = "clean" /\ rec # "clean")]
    /\ UNCHANGED <<phase, sent, turn, replayed, taken, claimed, stepped, ended,
                   endedIn, beside, processes, marks>>

\* The closer's next step: it says its marks began
\* (`close_latch.beginMarks`), then under each open session's lock it
\* writes the close mark into the open turn, which stays open, and sets the
\* session's flag (`session_adapter.closeOpenTurns`, `Session.markClosing`).
\* An end reads either flag under that lock, so for the one session here
\* both are one step; a session the marks skip, busy past the close's wait,
\* refuses the end by the first. It comes after the save, which takes no
\* session's lock, so a turn end can still come between the two, and then
\* it comes first.
CloseMark ==
    /\ ended = "no"
    /\ Closing
    /\ ~flagged
    /\ flagged' = TRUE
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, processes, earlyEnd,
                   checked, cn>>

\* The closer's step after its marks: in one pass it stops every child the
\* process door lists, each by how it stops: the running tools' commands,
\* hooks, servers, and helper groups by signal, and terminals by their own
\* stop; and it waits for them to be gone (`process_group.stopEvery`). It
\* first waits for the starts that took a slot to list their child.
\* close_skips_stop plants fx where the stop reached only the
\* helper groups fx lists, and a running shell command ran on.
\* close_kills_launcher plants the pass that killed a terminal's launcher
\* by its pid before the terminal's own stop, which then found the terminal
\* lost or not, as the two raced. wait_skips_reserved plants the wait that
\* counted only listed children, so a start that took its slot was not
\* waited for.
CloseStop ==
    /\ ended = "no"
    /\ Closing
    /\ flagged
    /\ ~stopRan
    /\ (helper # "reserved" \/ Bug = "wait_skips_reserved")
    /\ stopRan' = TRUE
    /\ procs' = IF procs = "running" /\ Bug # "close_skips_stop" THEN "stopped" ELSE procs
    /\ term' \in IF term # "running" THEN {term}
                  ELSE IF Bug = "close_kills_launcher" THEN {"lost", "stopped"}
                  ELSE {"stopped"}
    /\ helper' = IF helper = "running" THEN "stopped" ELSE helper
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, helperChecked, marks, cn>>

\* The closer's last step, after the stop: fx ends by the signal.
CloseExit ==
    /\ ended = "no"
    /\ Closing
    /\ stopRan
    /\ ended' = closing
    /\ endedIn' = phase
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, beside, processes, marks, cn>>

\* eof_skips_claim plants `fx acp` before this change: its end of input
\* closes on the reader's own thread without the closer's claim, so after
\* the handler took a signal it saves again and ends fx with status 0.
UnclaimedEofEnd ==
    /\ rec' = IF InFlight /\ SavesRecords THEN "clean" ELSE rec
    /\ UNCHANGED turn
    /\ End("eof", Ended(term))

-----------------------------------------------------------------------------
(* The person's cancel, from the ask to its end (design_a).               *)

\* The person cancels: Esc, `session/cancel`, or `fx ask`'s Ctrl+C. fx has
\* it in memory only. No new step starts from here. The cancel stops what
\* the cancelled turn owns: its running tool, and its hooks end through the
\* turn's cancel flag. It leaves fx's own children to
\* fx's exit. cancel_stops_process_entry plants fx where `fx ask`'s
\* SIGINT killed every listed child, a terminal's launcher included, so the
\* terminal was lost.
CancelAsk ==
    /\ ended = "no"
    /\ Policy = "design_a"
    /\ Running
    /\ ~claimed
    /\ ~cn.asked
    /\ cn' = [cn EXCEPT !.asked = TRUE]
    /\ term' = IF term = "running" /\ Bug = "cancel_stops_process_entry" THEN "lost" ELSE term
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, procs, stopRan,
                   helper, helperChecked, marks>>

\* `session/cancel` comes on the client's input, so not after its end.
ClientCancel ==
    /\ Host = "acp"
    /\ taken # "eof"
    /\ CancelAsk

\* What fx counts as the mark being durable. mark_not_synced plants a mark
\* that fx writes as a plain line and never syncs.
Durable(m) == IF Bug = "mark_not_synced" THEN m # "none" ELSE m = "synced"

\* fx writes the cancel's mark into the open turn, as one line of its log.
\* The thread that took the cancel (the ACP reader, the TUI's input, or
\* `fx ask`'s signal handler) only sets the flag and wakes the cancel
\* marker, a thread of its own that does the write and the sync, so no
\* input path waits on the disk. It is neither a send nor a tool start, so
\* the close's latch does not stop it. A cancel that came after the close's
\* save gets no mark: the close already left the turn open for the next
\* launch (CloseResumes). late_cancel_marks plants a marker that marks it
\* anyway.
MarkWrite ==
    /\ ended = "no"
    /\ cn.asked
    /\ cn.mark = "none"
    /\ turn = "open"
    /\ Bug # "no_cancel_mark"
    /\ ~Closing \/ cn.atSave \/ Bug = "late_cancel_marks"
    /\ cn' = [cn EXCEPT !.mark = "written"]
    /\ UNCHANGED OldVars

\* The same append syncs the mark before it returns.
MarkSync ==
    /\ ended = "no"
    /\ cn.mark = "written"
    /\ Bug # "mark_not_synced"
    /\ cn' = [cn EXCEPT !.mark = "synced"]
    /\ UNCHANGED OldVars

\* fx tells the person that the turn is cancelled: only once the mark is
\* durable. ack_before_durable plants a notice that comes before it.
AckCancel ==
    /\ ended = "no"
    /\ cn.asked
    /\ ~cn.acked
    /\ turn = "open"
    /\ Bug # "no_cancel_mark"
    /\ Bug = "ack_before_durable" \/ Durable(cn.mark)
    /\ cn' = [cn EXCEPT !.acked = TRUE]
    /\ UNCHANGED OldVars

\* A `session/cancel` request that comes once the closer's handler took a
\* signal gets an error answer, ACP's -32800 for a method that a shutdown
\* aborted: fx is closing and took no cancel, so it
\* never says the turn is cancelled (`handleUserCancel`). late_cancel_acked
\* plants `fx acp` before this rule, which answered it with success.
LateCancelAck ==
    /\ Bug = "late_cancel_acked"
    /\ Host = "acp"
    /\ ended = "no"
    /\ taken \notin {"no", "eof"}
    /\ ~cn.acked
    /\ cn' = [cn EXCEPT !.acked = TRUE]
    /\ UNCHANGED OldVars

\* The turn's thread ends the turn as cancelled (`turn_interrupted` with
\* reason `cancel`, which the log syncs), after its mark. fx answers the
\* prompt `cancelled` then. The latch does not stop it: it is neither a
\* send nor a tool start.
CancelCommit ==
    /\ ended = "no"
    /\ cn.asked
    /\ Running
    /\ Bug = "no_cancel_mark" \/ Durable(cn.mark)
    \* Once the closer marked the session, the session refuses the turn's
    \* end, as it refuses every unfinished end (LateEnd); an end before that
    \* mark stands.
    /\ ~(flagged /\ ~SkipsFlag("end"))
    /\ phase' = "done"
    /\ turn' = "cancelled"
    /\ rec' = "none"
    /\ earlyEnd' = IF Closing THEN ~flagged ELSE earlyEnd
    /\ stepped' = (stepped \/ flagged)
    /\ cn' = [cn EXCEPT !.acked = TRUE]
    \* The cancel stops the turn's running tool before its end, and its hooks
    \* end through the turn's cancel flag; it leaves fx's own children
    \* (CancelScope).
    /\ procs' = IF procs = "running" THEN "none" ELSE procs
    /\ UNCHANGED <<sent, closed, replayed, taken, claimed, closing,
                   ended, endedIn, beside, stopRan, term, helper, helperChecked,
                   flagged, checked>>

\* The power goes off: fx dies, and what the log had not synced is lost. A
\* turn's end is synced when it is written; a mark only once it is synced.
\* Other unsynced lines can be lost too, which only makes a close read as a
\* death; that is outside this model's rules.
PowerEnd ==
    /\ cn' = [cn EXCEPT !.mark = IF @ = "synced" THEN "synced" ELSE "none"]
    /\ ended' = "power"
    /\ endedIn' = phase
    \* No process outlives the power, a terminal's command included.
    /\ term' = Ended(term)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, beside, procs, stopRan, helper,
                   helperChecked, marks>>

\* What fx does for `how`, the signal or the end of input, while it runs.
\* Once the closer took a close, a second close, a signal or the end of
\* input, changes nothing: the end of input takes the same claim
\* (`closer.claimClose`).
Signal(how) ==
    /\ ended = "no"
    /\ (taken # "no" => how \in {"kill", "power"} \/ (how = "eof" /\ Bug = "eof_skips_claim"))
    /\ CASE how = "kill" -> DieEnd(how)
         [] how = "power" -> PowerEnd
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
         \* `fx ask`'s Ctrl+C is the person's cancel.
         [] Host = "ask" /\ how = "int" /\ Policy = "design_a" -> CancelAsk
         [] Host = "ask" /\ how = "int" -> CancelEnd(how)
         [] Policy = "design_b" /\ Host = "ask" -> CancelKeepingRecordEnd(how)
         [] Host = "acp" /\ how = "eof" /\ Bug = "eof_cancels" -> CancelEnd(how)

HostSignals == IF Host = "ask" THEN {"int", "term", "hup", "kill", "power"}
               ELSE {"int", "term", "hup", "eof", "kill", "power"}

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
                   stepped, ended, endedIn, beside, processes, marks, cn>>

\* The claim is the host's, and fx ends normally.
Exit ==
    /\ ended = "no"
    /\ claimed
    /\ DieEnd("exit")

\* A terminal's command ends on its own.
TermEnd ==
    /\ ended = "no"
    /\ term = "running"
    /\ term' = "none"
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, procs, stopRan,
                   helper, helperChecked, marks, cn>>

\* A start takes its slot in the door's list in one step with its checks:
\* it holds from the close's save, and is refused once a stop began, so
\* nothing spawns after either (`process_group.spawn`). reserve_then_check
\* plants fx where the start checked first (HelperCheck) and
\* took its slot later without a second look.
HelperCheck ==
    /\ ended = "no"
    /\ Bug = "reserve_then_check"
    /\ helper = "none"
    /\ ~helperChecked
    /\ ~Held
    /\ ~stopRan
    /\ helperChecked' = TRUE
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, procs, stopRan,
                   term, helper, marks, cn>>

HelperStart ==
    /\ ended = "no"
    /\ helper = "none"
    /\ IF Bug = "reserve_then_check" THEN helperChecked ELSE ~Held /\ ~stopRan
    /\ helper' = "reserved"
    /\ helperChecked' = FALSE
    /\ stepped' = (stepped \/ Closing)
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, ended, endedIn, beside, procs, stopRan, term, marks, cn>>

\* The spawned child is listed. One listed once a stop began is stopped at
\* once: the stop may have passed it.
HelperList ==
    /\ ended = "no"
    /\ helper = "reserved"
    /\ helper' = IF stopRan THEN "stopped" ELSE "running"
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, procs, stopRan,
                   term, helperChecked, marks, cn>>

HelperEnd ==
    /\ ended = "no"
    /\ helper = "running"
    /\ helper' = "ended"
    /\ UNCHANGED <<phase, sent, turn, rec, closed, replayed, taken, claimed,
                   closing, stepped, ended, endedIn, beside, procs, stopRan,
                   term, helperChecked, marks, cn>>

Done ==
    /\ ended # "no"
    /\ UNCHANGED vars

Next ==
    \/ \E kind \in {"next", "replay"} : SendModel(kind)
    \/ Hook
    \/ Review
    \/ ToolSend
    \/ \E kind \in EndKinds : LateEnd(kind)
    \/ EndCheck
    \/ EndWrite
    \/ Refuse
    \/ Respond
    \/ StartTools
    \/ ToolsEnd
    \/ Finish
    \/ \E how \in HostSignals : Signal(how)
    \/ ClientCancel
    \/ MarkWrite
    \/ MarkSync
    \/ AckCancel
    \/ LateCancelAck
    \/ CancelCommit
    \/ CloseSave
    \/ CloseMark
    \/ CloseStop
    \/ CloseExit
    \/ TermEnd
    \/ HelperCheck
    \/ HelperStart
    \/ HelperList
    \/ HelperEnd
    \/ ClaimExit
    \/ Exit
    \/ Done

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Rules, read after the process ended.                                    *)

\* A close in the middle of a turn leaves it for the next launch to continue.
\* A turn end that took the session's lock before the closer marked it came
\* first, and that end stands (`Session.markClosing` then finds no open
\* turn).
CloseResumes ==
    (ended \in CloseEnds /\ endedIn # "done" /\ endedIn # "idle") => (turn = "open" \/ earlyEnd)

\* A turn end that came between the close's save and its mark stands: the
\* next launch finds the turn not open, with no record of a send, so it
\* neither continues the turn nor counts a crash; any record the save left
\* in it is stale (`Session.interruptedRequest`).
EarlyEndStands ==
    earlyEnd => (turn # "open" /\ rec # "send")

\* A witness, not a rule: a turn end can come between the close's save and
\* its mark, so headless-close-acp-early-end.cfg must break it.
NoEarlyEnd ==
    ~earlyEnd

\* A close is never counted as a death, so it never brings the crash
\* guard's question.
NoFalseCrash ==
    ended \in CloseEnds => (rec # "send" \/ cn.mark # "none" \/ cn.slow)

\* Once the close has saved the turn, the turn takes no new step: no send,
\* the auth replay, the safety review, and a running tool's own included,
\* no hook start, and no tool start; and once the closer marked the session, no
\* end of a turn that did not complete. So the next launch repeats nothing
\* the log does not show.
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
    endedIn = "done" => turn \in {"done", "cancelled"}

\* A close leaves no process of a running tool behind: what a command
\* would do after the save never happens.
ToolsStopped ==
    ended \in CloseEnds => procs # "running"

\* A tool whose process the close stopped saves no end, so the log still
\* shows it running.
StoppedToolUnsaved ==
    procs = "stopped" => phase = "tool"

\* Each child stops by how it stops: no stop kills a terminal's launcher
\* before the terminal's own stop, so no terminal's command runs on once fx
\* ended, however fx ended.
StopsByKind ==
    ended # "no" => term \in {"none", "stopped"}

\* A cancel, `fx ask`'s Ctrl+C among them, stops what the turn owns. Its
\* running tool ends, and its hooks end through the turn's cancel flag. fx's
\* own children, a terminal among them, are left to fx's exit or to the
\* close's stop, which end them by their own stop.
CancelScope ==
    (cn.asked /\ ~stopRan) => term # "lost"

\* A close leaves no child fx started behind, nor one about to spawn.
ChildrenStopped ==
    ended \in CloseEnds => helper \notin {"reserved", "running"}

\* One decision ends fx: once the closer's handler took a close signal, fx
\* ends by that signal or by a kill, never by the host's own exit, even
\* when the turn ended before the save.
OneEnd ==
    (taken # "no" /\ ended # "no") => ended \in {taken, "kill", "power"}

\* The next launch continues the turn: it is open in the log and carries no
\* cancel mark. A launch ends a turn that carries the mark as cancelled.
Continued == ended # "no" /\ turn = "open" /\ cn.mark = "none"

\* Once fx told the person that the turn is cancelled, no later launch
\* continues it, whatever ended fx: a close, the end of input, a kill, or
\* a power loss.
CancelKept ==
    cn.acked => ~Continued

\* A close after the cancel finishes the cancel's record, so no later launch
\* continues the turn, even when fx never got to tell the person. The known
\* limit: a disk that does not take the mark within the close's wait.
CloseKeepsCancel ==
    (cn.atSave /\ ended \in CloseEnds /\ ~cn.slow) => ~Continued

\* A close never writes a clean record for a turn the person cancelled.
NoCleanAfterCancel ==
    ~cn.badClean

\* A cancel that comes after the close's save loses to the close: the turn
\* gets no mark, so the next launch continues it.
LateCancelLoses ==
    (Closing /\ ~cn.atSave) => cn.mark = "none"
=============================================================================
