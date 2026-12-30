----------------------------- MODULE MonitorWake -----------------------------
(***************************************************************************)
(* A subagent's own monitors: which agent an event wakes, when the parent  *)
(* hears, and what a stop, a close, and a restart leave.                   *)
(*                                                                         *)
(* The main loop polls the subagent's monitors and posts their events to   *)
(* the subagent's own queue (src/core/app/app_monitor_runtime.zig). How a  *)
(* monitor paces and ends its events is `monitor/Monitor.tla`, and how     *)
(* mail joins or starts a turn is `MainMail.tla`; here an event waits and  *)
(* the next turn, or the one that runs, takes it.                          *)
(*                                                                         *)
(* A turn an event started is a work of its own in the parent's log. It    *)
(* reports only when no monitor of the subagent runs as it ends, so the    *)
(* parent hears once, not on every event. A failed one always reports      *)
(* (`reports.reportable`). The parent's own messages report as before. An  *)
(* event can also join a turn that runs, one the person typed too: when it *)
(* told of the last end, that turn reports. A report of the subagent's own *)
(* subagent that joined an event's turn is work for the parent, so that    *)
(* turn reports (`answersMonitors` in app_agents_runtime.zig).             *)
(*                                                                         *)
(* The parent's stop runs on the parent's thread: it ends the turn and     *)
(* leaves a mark, which the loop takes: it ends the monitors and drops     *)
(* their waiting events. A start already on its way can still land until   *)
(* the stopped turn ends, so the mark stays until then. The person can end *)
(* a monitor on the subagent's screen, which tells no agent, as on main's. *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the rule that must catch it:      *)
(*   report_each       a turn an event started always reports              *)
(*   opener_decides    whether it reports is fixed as the turn starts      *)
(*   user_keeps_end    an end that joined the person's turn is not told    *)
(*   kid_swallowed     a turn an event opened hides a report that joined   *)
(*   quiet_failure     a failed silent turn does not report                *)
(*   stop_keeps_mon    the parent's stop leaves the monitors               *)
(*   stop_keeps_mail   the parent's stop leaves the waiting events         *)
(*   mark_once         the loop clears the mark while the turn still ends  *)
(*   close_keeps_rec   a close leaves the saved record                     *)
(*   resume_forgets    a restart does not start the monitors again         *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS MaxMon, MaxMail, MaxRestarts, Bug

Bugs == {"none", "report_each", "opener_decides", "user_keeps_end", "kid_swallowed", "quiet_failure", "stop_keeps_mon",
         "stop_keeps_mail", "mark_once", "close_keeps_rec", "resume_forgets"}
ASSUME Bug \in Bugs /\ MaxMon \in 1..3 /\ MaxMail \in 1..3 /\ MaxRestarts \in 0..2

VARIABLES
    up,        \* fx runs
    open,      \* the subagent is not closed for good
    mon,       \* monitors that run
    saved,     \* monitors in the saved record
    mail,      \* events waiting in the subagent's queue
    turn,      \* "idle", "monitor" (an event started it), "parent", "user" (the person typed it), "ending" (the parent stopped it)
    heard,     \* the turn took in an event
    kid,       \* the turn took in its own subagent's report
    silent,    \* the turn's report was ruled out as it started (opener_decides)
    mark,      \* the parent's stop waits for the loop
    owed,      \* the last monitor ended by itself or by the subagent, and the parent has not heard
    last,      \* what the last step did, for the rules: "none", "quiet", "kid_quiet", "report", "failed_quiet", "stopped"
    restarts

vars == <<up, open, mon, saved, mail, turn, heard, kid, silent, mark, owed, last, restarts>>

TypeOK ==
    /\ up \in BOOLEAN /\ open \in BOOLEAN /\ mark \in BOOLEAN /\ owed \in BOOLEAN /\ silent \in BOOLEAN /\ heard \in BOOLEAN /\ kid \in BOOLEAN
    /\ mon \in 0..MaxMon /\ saved \in 0..MaxMon /\ mail \in 0..MaxMail
    /\ turn \in {"idle", "monitor", "parent", "user", "ending"}
    /\ last \in {"none", "quiet", "kid_quiet", "report", "failed_quiet", "stopped"}
    /\ restarts \in 0..MaxRestarts

Init ==
    /\ up = TRUE /\ open = TRUE /\ mon = 0 /\ saved = 0 /\ mail = 0 /\ turn = "idle"
    /\ heard = FALSE /\ kid = FALSE
    /\ silent = FALSE /\ mark = FALSE /\ owed = FALSE /\ last = "none" /\ restarts = 0

Live == up /\ open

\* The parent messages the subagent, which starts a turn.
ParentTurn ==
    /\ Live /\ turn = "idle"
    /\ turn' = "parent" /\ silent' = FALSE /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, mon, saved, mail, mark, owed, restarts>>

\* The person types on the subagent's screen, which starts a turn.
UserTurn ==
    /\ Live /\ turn = "idle"
    /\ turn' = "user" /\ silent' = FALSE /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, mon, saved, mail, mark, owed, restarts>>

\* A report of the subagent's own subagent joins an event's turn.
KidReport ==
    /\ Live /\ turn = "monitor" /\ ~kid
    /\ kid' = TRUE /\ last' = "none"
    /\ UNCHANGED <<heard, up, open, mon, saved, mail, turn, silent, mark, owed, restarts>>

\* The subagent starts a monitor in a turn. The record is saved with it. One
\* on its way as the parent's stop comes still lands.
Start ==
    /\ Live /\ turn # "idle" /\ mon < MaxMon
    /\ mon' = mon + 1 /\ saved' = mon + 1 /\ last' = "none"
    /\ owed' = FALSE
    /\ UNCHANGED <<heard, kid, up, open, mail, turn, silent, mark, restarts>>

\* The subagent stops one in a turn; it sends no event. In a turn the person
\* typed it is the person's stop.
OwnStop ==
    /\ Live /\ turn \in {"monitor", "parent", "user"} /\ mon > 0
    /\ mon' = mon - 1 /\ saved' = mon - 1 /\ last' = "none"
    /\ owed' = (owed \/ (mon = 1 /\ turn # "user"))
    /\ UNCHANGED <<heard, kid, up, open, mail, turn, silent, mark, restarts>>

\* The person stops one on the subagent's screen; no agent hears.
PersonStop ==
    /\ Live /\ mon > 0
    /\ mon' = mon - 1 /\ saved' = mon - 1 /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, mail, turn, silent, mark, owed, restarts>>

\* The loop posts an ordinary event; a full queue drops it.
Event ==
    /\ Live /\ mon > 0 /\ ~mark /\ mail < MaxMail
    /\ mail' = mail + 1 /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, mon, saved, turn, silent, mark, owed, restarts>>

\* A monitor ends: its command exited, `until` matched, or its event limit.
\* This last event is never dropped.
End ==
    /\ Live /\ mon > 0 /\ ~mark
    /\ mon' = mon - 1 /\ saved' = mon - 1
    /\ mail' = IF mail < MaxMail THEN mail + 1 ELSE mail
    /\ owed' = (owed \/ mon = 1) /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, turn, silent, mark, restarts>>

\* The turn that runs, or the next one, takes the waiting events.
Take ==
    /\ Live /\ mail > 0 /\ turn # "ending"
    /\ mail' = 0 /\ heard' = TRUE /\ last' = "none"
    /\ IF turn = "idle"
       THEN turn' = "monitor" /\ silent' = (mon > 0)
       ELSE UNCHANGED <<turn, silent>>
    /\ UNCHANGED <<kid, up, open, mon, saved, mark, owed, restarts>>

\* The turn ends. Whether it reports is decided here.
Reports(failed) ==
    \/ turn = "parent"
    \/ failed /\ Bug # "quiet_failure"
    \/ Bug = "report_each"
    \/ kid /\ Bug # "kid_swallowed"
    \/ /\ heard
       /\ turn = "user" => Bug # "user_keeps_end"
       /\ IF Bug = "opener_decides" THEN ~silent ELSE mon = 0

TurnEnd(failed) ==
    /\ Live /\ turn \in {"monitor", "parent", "user"}
    /\ turn' = "idle" /\ silent' = FALSE /\ heard' = FALSE /\ kid' = FALSE
    /\ last' = IF Reports(failed) THEN "report" ELSE IF failed THEN "failed_quiet" ELSE IF kid THEN "kid_quiet" ELSE "quiet"
    /\ owed' = IF Reports(failed) /\ mon = 0 THEN (mail > 0 /\ owed) ELSE owed
    /\ UNCHANGED <<up, open, mon, saved, mail, mark, restarts>>

\* The parent's stop: the turn ends with no report.
ParentStop ==
    /\ Live /\ ~mark
    /\ turn' = (IF turn = "idle" THEN "idle" ELSE "ending")
    /\ silent' = FALSE /\ heard' = FALSE /\ kid' = FALSE /\ mark' = TRUE /\ last' = "none"
    /\ UNCHANGED <<up, open, mon, saved, mail, owed, restarts>>

\* The stopped turn ends, with no report.
Ended ==
    /\ Live /\ turn = "ending"
    /\ turn' = "idle" /\ last' = "none"
    /\ UNCHANGED <<heard, kid, up, open, mon, saved, mail, silent, mark, owed, restarts>>

\* The loop takes the mark.
TakeStop ==
    /\ Live /\ mark
    /\ mark' = (turn = "ending" /\ Bug # "mark_once")
    /\ owed' = FALSE /\ last' = "stopped"
    /\ mon' = IF Bug = "stop_keeps_mon" THEN mon ELSE 0
    /\ saved' = IF Bug = "stop_keeps_mon" THEN saved ELSE 0
    /\ mail' = IF Bug = "stop_keeps_mail" THEN mail ELSE 0
    /\ UNCHANGED <<heard, kid, up, open, turn, silent, restarts>>

\* The parent or the person closes the subagent for good.
Close ==
    /\ Live
    /\ open' = FALSE /\ mon' = 0 /\ mail' = 0 /\ turn' = "idle" /\ silent' = FALSE /\ heard' = FALSE /\ kid' = FALSE
    /\ mark' = FALSE /\ owed' = FALSE /\ last' = "none"
    /\ saved' = IF Bug = "close_keeps_rec" THEN saved ELSE 0
    /\ UNCHANGED <<up, restarts>>

\* fx quits or crashes. The commands end; waiting events go with the process.
Quit ==
    /\ up /\ restarts < MaxRestarts
    /\ up' = FALSE /\ mon' = 0 /\ mail' = 0 /\ turn' = "idle" /\ silent' = FALSE /\ heard' = FALSE /\ kid' = FALSE
    /\ mark' = FALSE /\ last' = "none"
    /\ UNCHANGED <<open, saved, owed, restarts>>

\* The parent's session opens again: each subagent's saved monitors start.
Resume ==
    /\ ~up
    /\ up' = TRUE /\ restarts' = restarts + 1 /\ last' = "none"
    /\ mon' = IF Bug = "resume_forgets" THEN 0 ELSE saved
    /\ owed' = FALSE
    /\ UNCHANGED <<heard, kid, open, saved, mail, turn, silent, mark>>

Next ==
    \/ ParentTurn \/ UserTurn \/ KidReport \/ Start \/ OwnStop \/ PersonStop \/ Event \/ End \/ Take
    \/ \E failed \in BOOLEAN : TurnEnd(failed)
    \/ ParentStop \/ Ended \/ TakeStop \/ Close \/ Quit \/ Resume

Fairness == WF_vars(Take) /\ WF_vars(TakeStop) /\ WF_vars(Ended) /\ WF_vars(\E failed \in BOOLEAN : TurnEnd(failed))

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Rules.

\* While the subagent watches, a turn an event started tells the parent
\* nothing, unless it failed.
QuietWhileWatching ==
    [][(\E failed \in {FALSE} : TurnEnd(failed)) /\ turn = "monitor" /\ mon > 0 /\ ~kid => last' # "report"]_vars

\* A failed turn always tells the parent.
FailureReported == last # "failed_quiet"

\* A report of the subagent's own subagent goes on to the parent.
KidPassedOn == last # "kid_quiet"

\* The end of the last monitor is told, or is still on its way: never lost.
EndNotLost == owed => (~up \/ turn # "idle" \/ mail > 0 \/ mark)

\* Once the loop took the parent's stop, nothing of the monitors is left.
StopEndsWatching == last = "stopped" => mon = 0 /\ mail = 0 /\ saved = 0

\* A turn the parent stopped leaves no monitor, also one that landed late.
StoppedTurnLeavesNone == turn = "ending" /\ ~mark => mon = 0

\* A closed subagent watches nothing, now or after a restart.
ClosedWatchesNothing == ~open => mon = 0 /\ mail = 0 /\ saved = 0

\* While fx runs, the monitors that run are the ones the record holds, so a
\* restart brings back the same ones.
RecordMatches == up => mon = saved
=============================================================================
