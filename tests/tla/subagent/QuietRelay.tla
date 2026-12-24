------------------------------ MODULE QuietRelay ------------------------------
(***************************************************************************)
(* A subagent's quiet shell command, relayed to its parent.                *)
(*                                                                         *)
(* A shell wait that ends past the quiet limit after seeing the command    *)
(* under it (quiet_notice.zig, tests/tla/managed_execution/QuietWait.tla)  *)
(* carries the crossing on its result. fx then posts one note from that    *)
(* subagent to its parent's mailbox (noteChildQuiet in                     *)
(* src/core/subagent/tool_host.zig, raised by                              *)
(* agent_adapter.zig for fx ask and ACP, and by app_worker_runtime.zig for *)
(* the interactive app), and the note wakes the parent's subagent wait     *)
(* (waitForMail).                                                          *)
(*                                                                         *)
(* A quiet spell is the time from a command's latest output until its next *)
(* output. Each spell crosses at most once; output starts the next spell.  *)
(* A later wait in the same spell gets the notice again, without a         *)
(* crossing, and is never relayed. The relay runs after the result exists:  *)
(* it checks that the subagent is still open, that its report rule is not  *)
(* "never", that the turn was not started by the user, and that the        *)
(* crossing carries neither CPU nor write activity, then posts. A close or *)
(* policy change can come before the check, which drops the note, or       *)
(* between the check and the post, which the post does not see; the host   *)
(* holds no lock across the post (the app's sink takes its own). An active *)
(* crossing is normally withheld earlier in managed_execution.zig until    *)
(* the first idle wait in the spell; dropping an active crossing here also *)
(* keeps the spell eligible to cross once idle (defense in depth). A note  *)
(* the full mailbox refuses is dropped. Each drop writes a debug_trace     *)
(* line (`quiet_note_dropped`).                                            *)
(*                                                                         *)
(* The parent's wait registers as the waiter first, then checks the        *)
(* mailbox, then blocks; a post or a close wakes a registered waiter.      *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the rule that must catch it:      *)
(*   relay_late_notice   a later notice in the same spell is relayed       *)
(*   relay_after_close   the relay skips its check of a closed subagent    *)
(*   relay_report_never  the relay ignores report = "never"                *)
(*   relay_user_turn     the relay ignores started_by = "user"             *)
(*   relay_active        the relay ignores active CPU or write flags       *)
(*   silent_drop         a note the full mailbox refuses is not logged     *)
(*   no_cap              a note is posted past the mailbox bound           *)
(*   check_first         the wait checks the mailbox before it registers   *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Children, MaxSpells, Cap, Bug

Bugs == {"none", "relay_late_notice", "relay_after_close", "relay_report_never",
         "relay_user_turn", "relay_active", "silent_drop", "no_cap", "check_first"}
Modes == {"relay", "report_never", "user_turn"}
Verdicts == {"ok", "closed", "report_never", "user_turn", "active"}
ASSUME Bug \in Bugs
\* The trace configs use fx's own queue bound, 64 (agent_frame.queue_cap).
ASSUME MaxSpells \in 1..4 /\ Cap \in 1..64

Spells == 1..MaxSpells

VARIABLES
    open,           \* [Children -> BOOLEAN]: not closed
    spell,          \* [Children -> Spells]: the command's current quiet spell
    crossed,        \* [Children -> BOOLEAN]: the current spell has crossed
    pending,        \* [Children -> 0..MaxSpells]: a result whose note is not yet posted, by spell; 0 none
    checked,        \* [Children -> BOOLEAN]: the pending note passed its check
    checkedVerdict, \* [Children -> Verdicts]: what RelayCheck observed; reset to "ok" when unchecked
    crossings,      \* [Children -> SUBSET Spells]: the spells that crossed
    relays,         \* [Children -> [Spells -> 0..3]]: notes posted, by spell
    logged,         \* [Children -> SUBSET Spells]: spells whose note was dropped with a log line
    lost,           \* [Children -> SUBSET Spells]: spells whose note was dropped with no log line
    postedBad,      \* Verdicts excluding "ok" that leaked through a planted bug into a post
    mailbox,        \* Seq of [from |-> c, spell |-> s]: notes the parent has not read
    parent          \* "busy", "registered", "checked", "blocked", "woken"

vars == <<open, spell, crossed, pending, checked, checkedVerdict, crossings, relays, logged, lost, postedBad, mailbox, parent>>

Note == [from: Children, spell: Spells]

TypeOK ==
    /\ open \in [Children -> BOOLEAN]
    /\ spell \in [Children -> Spells]
    /\ crossed \in [Children -> BOOLEAN]
    /\ pending \in [Children -> 0..MaxSpells]
    /\ checked \in [Children -> BOOLEAN]
    /\ checkedVerdict \in [Children -> Verdicts]
    /\ crossings \in [Children -> SUBSET Spells]
    /\ relays \in [Children -> [Spells -> 0..3]]
    /\ logged \in [Children -> SUBSET Spells]
    /\ lost \in [Children -> SUBSET Spells]
    /\ postedBad \in SUBSET (Verdicts \ {"ok"})
    /\ mailbox \in Seq(Note)
    /\ parent \in {"busy", "registered", "checked", "blocked", "woken"}

Init ==
    /\ open = [c \in Children |-> TRUE]
    /\ spell = [c \in Children |-> 1]
    /\ crossed = [c \in Children |-> FALSE]
    /\ pending = [c \in Children |-> 0]
    /\ checked = [c \in Children |-> FALSE]
    /\ checkedVerdict = [c \in Children |-> "ok"]
    /\ crossings = [c \in Children |-> {}]
    /\ relays = [c \in Children |-> [s \in Spells |-> 0]]
    /\ logged = [c \in Children |-> {}]
    /\ lost = [c \in Children |-> {}]
    /\ postedBad = {}
    /\ mailbox = <<>>
    /\ parent = "busy"

AnyOpen == \E c \in Children : open[c]

\* The parent's state after a post or a close: a registered or blocked
\* waiter wakes. A waiter that only checked, without registering, does not.
Woken(p) == IF p \in {"registered", "blocked"} THEN "woken" ELSE p

-----------------------------------------------------------------------------
\* The subagent's command.

\* A wait ends past the limit after seeing the command under it; its result
\* carries the crossing.
Cross(c) ==
    /\ open[c]
    /\ ~crossed[c]
    /\ pending[c] = 0
    /\ crossed' = [crossed EXCEPT ![c] = TRUE]
    /\ crossings' = [crossings EXCEPT ![c] = @ \cup {spell[c]}]
    /\ pending' = [pending EXCEPT ![c] = spell[c]]
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, relays, logged, lost, postedBad, mailbox, parent>>

\* A later wait in the same spell gets the notice again. Only the planted
\* bug makes a note of it.
LateNotice(c) ==
    /\ Bug = "relay_late_notice"
    /\ open[c]
    /\ crossed[c]
    /\ pending[c] = 0
    /\ relays[c][spell[c]] < 3
    /\ pending' = [pending EXCEPT ![c] = spell[c]]
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, crossings, relays, logged, lost, postedBad, mailbox, parent>>

\* Output ends the spell; the next one can cross again.
Output(c) ==
    /\ open[c]
    /\ spell[c] < MaxSpells
    /\ spell' = [spell EXCEPT ![c] = @ + 1]
    /\ crossed' = [crossed EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<checked, checkedVerdict, open, pending, crossings, relays, logged, lost, postedBad, mailbox, parent>>

\* fx's check of a crossing result (noteChildQuiet / quietRelayDropReason).
\* `m` is the live report/starter mode read under admission_mutex + state_store
\* lock; `isActive` is whether the crossing carried active CPU or write flags.
\* Active crossings are dropped once per spell here (keeping the spell eligible
\* to cross again once idle); closed, report_never, and user_turn notes are
\* dropped and logged.
RelayCheckWith(c, m, isActive) ==
    LET verdict == IF isActive THEN "active"
                   ELSE IF ~open[c] THEN "closed"
                   ELSE IF m = "report_never" THEN "report_never"
                   ELSE IF m = "user_turn" THEN "user_turn"
                   ELSE "ok"
        dropped == /\ verdict # "ok"
                   /\ ~(verdict = "active" /\ Bug = "relay_active")
                   /\ ~(verdict = "closed" /\ Bug = "relay_after_close")
                   /\ ~(verdict = "report_never" /\ Bug = "relay_report_never")
                   /\ ~(verdict = "user_turn" /\ Bug = "relay_user_turn")
    IN
    /\ pending[c] # 0
    /\ ~checked[c]
    /\ isActive => (pending[c] \notin logged[c] /\ relays[c][pending[c]] = 0)
    /\ IF dropped
       THEN /\ logged' = [logged EXCEPT ![c] = @ \cup {pending[c]}]
            /\ pending' = [pending EXCEPT ![c] = 0]
            /\ crossed' = IF verdict = "active" /\ pending[c] = spell[c]
                          THEN [crossed EXCEPT ![c] = FALSE]
                          ELSE crossed
            /\ UNCHANGED <<checked, checkedVerdict>>
       ELSE /\ checked' = [checked EXCEPT ![c] = TRUE]
            /\ checkedVerdict' = [checkedVerdict EXCEPT ![c] = verdict]
            /\ UNCHANGED <<logged, pending, crossed>>
    /\ UNCHANGED <<open, spell, crossings, relays, lost, postedBad, mailbox, parent>>

\* Idle parent-started relay check (used by QuietRelayTrace for nominal walks).
RelayCheck(c) == RelayCheckWith(c, "relay", FALSE)

\* fx posts the checked note, or drops it when the mailbox is full.
RelayPost(c) ==
    LET s == pending[c]
        fullDrop == Len(mailbox) >= Cap /\ Bug # "no_cap"
    IN
    /\ s # 0
    /\ checked[c]
    /\ pending' = [pending EXCEPT ![c] = 0]
    /\ checked' = [checked EXCEPT ![c] = FALSE]
    /\ checkedVerdict' = [checkedVerdict EXCEPT ![c] = "ok"]
    /\ IF fullDrop
       THEN /\ IF Bug = "silent_drop"
               THEN /\ lost' = [lost EXCEPT ![c] = @ \cup {s}]
                    /\ UNCHANGED logged
               ELSE /\ logged' = [logged EXCEPT ![c] = @ \cup {s}]
                    /\ UNCHANGED lost
            /\ UNCHANGED <<relays, postedBad, mailbox, parent>>
       ELSE /\ mailbox' = Append(mailbox, [from |-> c, spell |-> s])
            /\ relays' = [relays EXCEPT ![c][s] = @ + 1]
            /\ postedBad' = IF checkedVerdict[c] # "ok" THEN postedBad \cup {checkedVerdict[c]} ELSE postedBad
            /\ parent' = Woken(parent)
            /\ UNCHANGED <<logged, lost>>
    /\ UNCHANGED <<open, spell, crossed, crossings>>

\* Main closes the subagent. A crossing result may still wait for its relay.
\* The child's work ends, which wakes a registered waiter.
Close(c) ==
    /\ open[c]
    /\ open' = [open EXCEPT ![c] = FALSE]
    /\ parent' = Woken(parent)
    /\ UNCHANGED <<checked, checkedVerdict, spell, crossed, pending, crossings, relays, logged, lost, postedBad, mailbox>>

-----------------------------------------------------------------------------
\* The parent.

\* setWaiter, then the check, then the block (waitForMail).
Register ==
    /\ parent = "busy"
    /\ Bug # "check_first"
    /\ parent' = "registered"
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad, mailbox>>

Check ==
    /\ parent = "registered"
    /\ parent' = IF Len(mailbox) > 0 \/ ~AnyOpen THEN "woken" ELSE "blocked"
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad, mailbox>>

\* The planted bug: check first, register and block after.
CheckFirst ==
    /\ Bug = "check_first"
    /\ parent = "busy"
    /\ parent' = IF Len(mailbox) > 0 \/ ~AnyOpen THEN "woken" ELSE "checked"
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad, mailbox>>

BlockLate ==
    /\ parent = "checked"
    /\ parent' = "blocked"
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad, mailbox>>

\* The woken wait returns, and the parent's next step reads the mail.
Read ==
    /\ parent = "woken"
    /\ parent' = "busy"
    /\ mailbox' = <<>>
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad>>

\* A busy parent reads waiting mail at its next step.
ReadBusy ==
    /\ parent = "busy"
    /\ Len(mailbox) > 0
    /\ mailbox' = <<>>
    /\ UNCHANGED <<checked, checkedVerdict, open, spell, crossed, pending, crossings, relays, logged, lost, postedBad, parent>>

AnyRelayCheck(c) == \E m \in Modes, isActive \in BOOLEAN : RelayCheckWith(c, m, isActive)

Next ==
    \/ \E c \in Children : Cross(c) \/ LateNotice(c) \/ Output(c) \/ AnyRelayCheck(c) \/ RelayPost(c) \/ Close(c)
    \/ Register \/ Check \/ CheckFirst \/ BlockLate \/ Read \/ ReadBusy

Fairness ==
    /\ \A c \in Children : WF_vars(AnyRelayCheck(c)) /\ WF_vars(RelayPost(c))
    /\ WF_vars(Check)
    /\ WF_vars(BlockLate)
    /\ WF_vars(Read)
    /\ WF_vars(ReadBusy)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
\* Rules.

\* One note per quiet spell, at most.
OnePerSpell == \A c \in Children : \A s \in Spells : relays[c][s] <= 1

\* A note only for a spell that crossed.
OnlyCrossings == \A c \in Children : \A s \in Spells : relays[c][s] > 0 => s \in crossings[c]

\* Every posted note was checked while eligible. A close or policy change
\* between the check and the post still lets that one note through.
NoRelayAfterClose == "closed" \notin postedBad
NoRelayWhenReportNever == "report_never" \notin postedBad
NoRelayOnUserTurn == "user_turn" \notin postedBad
NoRelayWhileActive == "active" \notin postedBad

\* Every crossing is relayed, still on its way, or dropped with a log line.
EveryCrossingAccounted ==
    \A c \in Children : \A s \in crossings[c] :
        relays[c][s] > 0 \/ s \in logged[c] \/ pending[c] = s

\* The mailbox holds no more than its bound.
MailboxBounded == Len(mailbox) <= Cap

\* A blocked wait never sleeps on mail it could read.
NoSleepOnMail == parent = "blocked" => Len(mailbox) = 0

\* A blocked wait always has a subagent that can still wake it.
BlockedOnlyWhileOpen == parent = "blocked" => AnyOpen

\* Every note the parent gets is read.
MailRead == Len(mailbox) > 0 ~> Len(mailbox) = 0
=============================================================================
