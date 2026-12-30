------------------------------ MODULE TurnRow ------------------------------
(***************************************************************************)
(* The activity row of one prompt from Enter until its turn ends: the      *)
(* setup a prompt meets before its turn starts (saved sign-in read,        *)
(* sign-in renewal, provider or team switch, Token Pass, skills refresh,   *)
(* a hook check, MCP config reload), the hand-off to the worker, the       *)
(* turn's begin on the screen, its first phase, approvals, and the end.    *)
(* With no prompt, a provider or team switch the person started shows the  *)
(* row too, on its own clock.                                              *)
(*                                                                         *)
(* Time counts whole seconds from 1 (0 is "no mark"). A wait's 300 ms      *)
(* grace is the flag `grace`, which ends before the next second.           *)
(*                                                                         *)
(* Design = "a" is fx (src/core/output/turn_clock.zig PromptClock and      *)
(*   turnStartMs, src/core/session/submission_state.zig): the waiting      *)
(*   prompt keeps a clock from its Enter, the row says Working on it, only *)
(*   the person's sign-in holds it still, and the begin of that prompt's   *)
(*   turn copies it into the turn clock when the turn id matches.          *)
(* Design = "current" is fx before (5c85a6d542): each setup wait has its   *)
(*   own words and clock, the row shows a bare "Working" in each grace,    *)
(*   the worker's start wait has its own clock, begin sets the turn clock  *)
(*   to now, a skipped MCP reload writes a notice, and a switch with no    *)
(*   prompt shows no row.                                                  *)
(* Design = "b" is the alternative design compared: one turn clock on the  *)
(*   agent from Enter to the turn's end, which begin adopts.               *)
(* Mutant plants one bug in a design.                                      *)
(*                                                                         *)
(* Left out on purpose: prompts queued behind another turn and held        *)
(* prompts (their turn starts its own clock at begin; unit tests in        *)
(* src/main.zig and input_submit_runtime.zig), the compaction clock and    *)
(* the UI's sync lag (TurnClock.tla), and phases (ActivityRow.tla).        *)
(***************************************************************************)
EXTENDS Integers, Sequences, TLC

CONSTANTS Design, Mutant, MaxTime, Limit, MaxTurns, Class

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "a_keep_grace", "a_no_copy", "a_no_signin_pause", "b_restart_on_begin",
                   "deadline_from_enter", "origin_oldest_wait", "a_words", "a_pause_on_hook",
                   "a_switch_bleeds", "a_working_while_retry", "a_retry_on_other_wait",
                   "a_retry_before_refresh", "a_pause_on_retry"}
ASSUME Class \in {"ideal", "nonideal"}

\* The setup waits a prompt can meet, in the order fx checks them.
Plans == IF Class = "ideal"
         THEN {<<>>, <<"skills">>, <<"tokenpass", "skills">>}
         ELSE {<<>>, <<"skills", "mcp">>, <<"refresh", "skills">>, <<"provider">>, <<"hook", "mcp">>}

VARIABLES
  now,        \* the current second
  stage,      \* "idle" | "pending" | "auth" | "hook" | "refresh_retry" | "queued" | "taken" | "running"
  turns,      \* prompts entered so far
  startup,    \* the start-up Keychain read runs (before any Enter it holds no prompt)
  startupAt,  \* when it began
  enterAt,    \* ghost: when this turn's Enter happened
  todo,       \* setup waits the prompt still meets
  wname,      \* the wait the prompt notes now ("start" is starting_turn)
  wat,        \* when that wait began (current design's clock)
  grace,      \* the shown wait has lasted less than wait_grace_ms (current design)
  setupAt,    \* when the prompt began its setup wait (its limit's own clock)
  released,   \* the prompt went on at the limit
  relAt,      \* ghost: when it went on
  notice,     \* a routine "uses the servers fx had" notice was written
  signedIn,   \* the prompt already went through one sign-in
  pend,       \* design a: the pending prompt's clock <<start, pausedSince>>
  takeAt,     \* when the worker took the prompt (TurnWait.begin)
  settled,    \* the turn's first phase update reached the worker (TurnWait.settle)
  stream,     \* StreamState <<turn_started_ms, waiting_since_ms>> (current, a)
  clk,        \* design b: the agent's turn clock <<start, pausedSince>>
  approval,   \* an approval is open (a user-input pause)
  counted,    \* ghost: seconds since Enter while nothing waited on the person
  swAt        \* a provider or team switch the person started prepares since then (0: none)

coreVars == <<now, stage, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
              notice, signedIn, pend, takeAt, settled, stream, clk, approval, counted>>
vars == <<coreVars, swAt>>

None == <<0, 0>>
Live == stage \in {"pending", "auth", "hook", "refresh_retry", "queued", "taken", "running"}
\* A wait on the person: the clock holds still, and the wait shows itself.
PersonWaits == stage = "auth" \/ approval
\* fx's own hook check shows its own line, and its time counts.
OwnLine == stage = "hook"
Retrying == stage = "refresh_retry"
Hidden == PersonWaits \/ OwnLine
Setup == stage \in {"pending", "queued", "taken"}

\* turn_clock.seconds: frozen while paused; -1 is "no seconds".
Shown(m) == IF m[1] = 0 THEN -1 ELSE (IF m[2] > 0 THEN m[2] ELSE now) - m[1]
Pause(m) == IF m[1] = 0 \/ m[2] > 0 THEN m ELSE <<m[1], now>>
Resume(m) == IF m[2] = 0 THEN m ELSE <<m[1] + (now - m[2]), 0>>

Words(n) == IF n = "start" THEN "Working" ELSE n

\* What the row shows: [w |-> words, s |-> seconds or -1].
CurRow ==
  IF Setup THEN
    (IF grace THEN [w |-> "Working", s |-> -1] ELSE [w |-> Words(wname), s |-> now - wat])
  ELSE IF stage = "running" /\ ~settled THEN
    (IF grace THEN [w |-> "Working", s |-> -1] ELSE [w |-> "Working", s |-> now - takeAt])
  ELSE [w |-> "Working", s |-> Shown(stream)]

ARow ==
  IF Setup THEN
    (IF Mutant = "a_keep_grace" /\ grace THEN [w |-> "Working", s |-> -1]
     ELSE [w |-> IF Mutant = "a_words" THEN Words(wname) ELSE "Working", s |-> Shown(pend)])
  ELSE [w |-> "Working", s |-> Shown(stream)]

BRow == [w |-> "Working", s |-> Shown(clk)]

\* With no prompt, a switch the person started shows Working on its own clock;
\* fx before showed nothing.
IdleRow ==
  IF swAt > 0 /\ Design # "current" THEN [w |-> "Working", s |-> now - swAt] ELSE [w |-> "none", s |-> -1]

Row ==
  IF stage = "idle" THEN IdleRow
  ELSE IF Hidden THEN [w |-> "none", s |-> -1]
  ELSE IF Retrying THEN [w |-> IF Mutant = "a_working_while_retry" THEN "Working" ELSE "retry", s |-> -1]
  ELSE CASE Design = "current" -> CurRow
         [] Design = "a" -> ARow
         [] OTHER -> BRow

\* The setup limit counts from the setup wait's own start (submission_state.zig).
Deadline == (IF Mutant = "deadline_from_enter" THEN enterAt ELSE setupAt) + Limit
AtDeadline == stage = "pending" /\ todo # <<>> /\ setupAt > 0 /\ ~released /\ now >= Deadline

\* A design's origin at Enter; the mutant reads the oldest wait, a start-up read.
\* The switch mutant starts the prompt's clock at a switch still preparing.
Origin == CASE Mutant = "origin_oldest_wait" /\ startup -> startupAt
            [] Mutant = "a_switch_bleeds" /\ swAt > 0 -> swAt
            [] OTHER -> now

\* noteWait: the same wait keeps its start, another starts now (wait.begin).
Note(n) ==
  /\ wname' = n
  /\ IF wname = n THEN UNCHANGED <<wat, grace>> ELSE wat' = now /\ grace' = TRUE

Init ==
  /\ now = 1 /\ stage = "idle" /\ turns = 0 /\ startup = FALSE /\ startupAt = 0 /\ enterAt = 0
  /\ todo = <<>> /\ wname = "none" /\ wat = 0 /\ grace = FALSE /\ setupAt = 0 /\ released = FALSE
  /\ relAt = 0 /\ notice = FALSE /\ signedIn = FALSE /\ pend = None /\ takeAt = 0 /\ settled = FALSE
  /\ stream = None /\ clk = None /\ approval = FALSE /\ counted = 0 /\ swAt = 0

StartupRead ==
  /\ turns = 0 /\ stage = "idle" /\ ~startup /\ startupAt = 0
  /\ startup' = TRUE /\ startupAt' = now
  /\ UNCHANGED <<now, stage, turns, enterAt, todo, wname, wat, grace, setupAt, released, relAt, notice,
                 signedIn, pend, takeAt, settled, stream, clk, approval, counted, swAt>>

StartupDone ==
  /\ startup
  /\ startup' = FALSE
  /\ UNCHANGED <<now, stage, turns, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, pend, takeAt, settled, stream, clk, approval, counted, swAt>>

Enter ==
  /\ stage = "idle" /\ turns < MaxTurns
  /\ \E plan \in Plans :
       todo' = IF startup THEN <<"keychain">> \o plan ELSE plan
  /\ stage' = "pending" /\ turns' = turns + 1 /\ enterAt' = now /\ counted' = 0
  /\ wname' = "start" /\ wat' = now /\ grace' = TRUE
  /\ setupAt' = 0 /\ released' = FALSE /\ relAt' = 0 /\ signedIn' = FALSE
  /\ pend' = <<Origin, 0>> /\ clk' = (IF Design = "b" THEN <<Origin, 0>> ELSE None)
  /\ takeAt' = 0 /\ settled' = FALSE /\ stream' = None /\ approval' = FALSE
  /\ UNCHANGED <<now, startup, startupAt, notice, swAt>>

GraceEnds ==
  /\ grace /\ grace' = FALSE
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, todo, wname, wat, setupAt, released, relAt,
                 notice, signedIn, pend, takeAt, settled, stream, clk, approval, counted, swAt>>

\* The prompt notes the next setup wait it meets.
NextWait ==
  /\ stage = "pending" /\ todo # <<>> /\ wname # Head(todo) /\ Head(todo) # "hook"
  /\ Note(Head(todo))
  /\ setupAt' = IF setupAt = 0 /\ Head(todo) \in {"skills", "mcp"} THEN now ELSE setupAt
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, todo, released, relAt, notice, signedIn,
                 pend, takeAt, settled, stream, clk, approval, counted, swAt>>

\* The wait it shows finishes before any limit.
WaitDone ==
  /\ stage = "pending" /\ todo # <<>> /\ wname = Head(todo) /\ ~AtDeadline
  /\ Head(todo) = "keychain" => ~startup
  /\ todo' = Tail(todo)
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, pend, takeAt, settled, stream, clk, approval, counted, swAt>>

\* Past the limit the prompt goes with what fx has; a skipped MCP reload says so today.
Limited ==
  /\ AtDeadline /\ wname = Head(todo)
  /\ released' = TRUE /\ relAt' = now /\ todo' = <<>>
  /\ notice' = (notice \/ (Design = "current" /\ \E i \in 1..Len(todo) : todo[i] = "mcp"))
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, wname, wat, grace, setupAt, signedIn,
                 pend, takeAt, settled, stream, clk, approval, counted, swAt>>

\* The credential needs the person: the sign-in shows itself and the row hides.
SignInNeeded ==
  /\ Class = "nonideal" /\ stage \in {"pending", "refresh_retry"} /\ ~signedIn /\ todo # <<>> /\ Head(todo) \in {"refresh", "provider"}
  /\ stage' = "auth" /\ signedIn' = TRUE
  /\ pend' = (IF Mutant = "a_no_signin_pause" THEN pend ELSE Pause(pend))
  /\ clk' = Pause(clk)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, takeAt, settled, stream, approval, counted, swAt>>

SignedIn ==
  /\ stage = "auth"
  /\ stage' = "pending" /\ todo' = Tail(todo)
  /\ pend' = Resume(pend) /\ clk' = Resume(clk)
  \* today the retry notes its wait afresh
  /\ wname' = "start" /\ wat' = now /\ grace' = TRUE
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, setupAt, released, relAt, notice, signedIn,
                 takeAt, settled, stream, approval, counted, swAt>>

\* fx's own hook check, as a setting change's hooks run (app_hook_gate_runtime.zig): its line
\* shows in the row's place, and its time counts. Its end clears the prompt's noted wait.
HookStart ==
  /\ stage = "pending" /\ todo # <<>> /\ Head(todo) = "hook"
  /\ stage' = "hook"
  /\ pend' = (IF Mutant = "a_pause_on_hook" THEN Pause(pend) ELSE pend)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, takeAt, settled, stream, clk, approval, counted, swAt>>

HookDone ==
  /\ stage = "hook"
  /\ stage' = "pending" /\ todo' = Tail(todo) /\ wname' = "none"
  /\ pend' = (IF Mutant = "a_pause_on_hook" THEN Resume(pend) ELSE pend)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, wat, grace, setupAt, released, relAt, notice,
                 signedIn, takeAt, settled, stream, clk, approval, counted, swAt>>

\* A temporary refresh failure shows the retry row instead of Working; the prompt stays
\* adopted, so its clock keeps counting until the refresh succeeds, asks to sign in, or ends.
RefreshRetryStart ==
  /\ Design # "current" /\ Class = "nonideal" /\ stage = "pending" /\ todo # <<>>
  /\ (IF Mutant = "a_retry_on_other_wait" THEN Head(todo) # "hook" ELSE Head(todo) = "refresh")
  /\ (Mutant = "a_retry_before_refresh" \/ wname = Head(todo))
  /\ stage' = "refresh_retry"
  /\ pend' = (IF Mutant = "a_pause_on_retry" THEN Pause(pend) ELSE pend)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, takeAt, settled, stream, clk, approval, counted, swAt>>

RefreshRetryDone ==
  /\ stage = "refresh_retry"
  /\ stage' = "pending" /\ todo' = Tail(todo) /\ wname' = "none"
  /\ pend' = (IF Mutant = "a_pause_on_retry" THEN Resume(pend) ELSE pend)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, wat, grace, setupAt, released, relAt, notice,
                 signedIn, takeAt, settled, stream, clk, approval, counted, swAt>>

Queue ==
  /\ stage = "pending" /\ todo = <<>>
  /\ stage' = "queued" /\ Note("start")
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, setupAt, released, relAt, notice, signedIn,
                 pend, takeAt, settled, stream, clk, approval, counted, swAt>>

\* The worker takes the prompt (TurnWait.begin now).
Take ==
  /\ stage = "queued"
  /\ stage' = "taken" /\ takeAt' = now
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, pend, settled, stream, clk, approval, counted, swAt>>

\* The screen drains begin_presented_prompt.
Begin ==
  /\ stage = "taken"
  /\ stage' = "running"
  /\ stream' = CASE Design = "current" -> <<now, 0>>
                 [] Design = "a" -> (IF Mutant = "a_no_copy" THEN <<now, 0>> ELSE pend)
                 [] OTHER -> None
  /\ clk' = IF Design = "b" /\ Mutant = "b_restart_on_begin" THEN <<now, 0>> ELSE clk
  \* the row switches to the worker's start wait, which has its own grace
  /\ grace' = (Design = "current" \/ grace)
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, setupAt, released, relAt, notice,
                 signedIn, pend, takeAt, settled, approval, counted, swAt>>

Settle ==
  /\ stage \in {"taken", "running"} /\ ~settled
  /\ settled' = TRUE
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released,
                 relAt, notice, signedIn, pend, takeAt, stream, clk, approval, counted, swAt>>

ApprovalOpen ==
  /\ Class = "nonideal" /\ stage = "running" /\ settled /\ ~approval
  /\ approval' = TRUE /\ stream' = Pause(stream) /\ clk' = Pause(clk)
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released,
                 relAt, notice, signedIn, pend, takeAt, settled, counted, swAt>>

ApprovalClose ==
  /\ approval
  /\ approval' = FALSE /\ stream' = Resume(stream) /\ clk' = Resume(clk)
  /\ UNCHANGED <<now, stage, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released,
                 relAt, notice, signedIn, pend, takeAt, settled, counted, swAt>>

End ==
  /\ (stage = "running" /\ settled /\ ~approval) \/ (Class = "nonideal" /\ Live)
  /\ stage' = "idle" /\ stream' = None /\ clk' = None /\ pend' = None /\ approval' = FALSE
  /\ UNCHANGED <<now, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, takeAt, settled, counted, swAt>>

Tick ==
  /\ now < MaxTime /\ ~grace /\ ~AtDeadline
  /\ now' = now + 1
  /\ counted' = IF Live /\ ~PersonWaits THEN counted + 1 ELSE counted
  /\ UNCHANGED <<stage, turns, startup, startupAt, enterAt, todo, wname, wat, grace, setupAt, released, relAt,
                 notice, signedIn, pend, takeAt, settled, stream, clk, approval, swAt>>

\* The person picks a provider or a team, and its switch prepares with no prompt waiting; it
\* ends, or a cancel stops it. A prompt entered meanwhile waits on it.
SwitchStart ==
  /\ Class = "nonideal" /\ stage = "idle" /\ swAt = 0
  /\ swAt' = now
  /\ UNCHANGED coreVars

SwitchEnd ==
  /\ swAt > 0 /\ swAt' = 0
  /\ UNCHANGED coreVars

PromptStep ==
  \/ StartupRead \/ StartupDone \/ Enter \/ GraceEnds \/ NextWait \/ WaitDone \/ Limited
  \/ SignInNeeded \/ SignedIn \/ HookStart \/ HookDone \/ RefreshRetryStart \/ RefreshRetryDone \/ Queue \/ Take \/ Begin \/ Settle
  \/ ApprovalOpen \/ ApprovalClose \/ End \/ Tick

Next == PromptStep \/ SwitchStart \/ SwitchEnd

Spec == Init /\ [][Next]_vars

(* ------------------------------ Rules ---------------------------------- *)

\* Every frame after Enter that shows the row has its seconds.
FirstFrameHasClock == (Live /\ ~Hidden /\ ~Retrying) => Row.s >= 0

\* While the turn sets up and starts, the row says Working, except during a failed
\* refresh's retry, which shows the retry row.
WorkingWhileSetup == (Live /\ ~Hidden /\ (Setup \/ ~settled)) => Row.w = IF Retrying THEN "retry" ELSE "Working"

\* The retry row is shown only after an adopted refresh wait has started (never on the
\* first frame after Enter or on any other setup wait).
RetryOnlyOnRefresh == Retrying => (todo # <<>> /\ Head(todo) = "refresh" /\ wname = "refresh")

\* One clock from Enter, frozen only while the person is asked (a sign-in, an
\* approval), never reset inside the turn, and not counting a wait that happened before
\* Enter, such as the start-up read or a switch that began before it. fx's own work, a hook
\* check included, counts.
ClockCountsFromEnter == (Live /\ ~Hidden /\ ~Retrying) => Row.s = counted

\* As a step rule: within a turn the shown seconds never go back.
NeverBack == [][(Live /\ ~Hidden /\ Live' /\ ~Hidden' /\ turns' = turns /\ Row.s >= 0 /\ Row'.s >= 0)
                => Row'.s >= Row.s]_vars

\* With no prompt, a switch the person started shows Working on its own clock.
SwitchShowsWorking == (stage = "idle" /\ swAt > 0) => Row = [w |-> "Working", s |-> now - swAt]

\* No routine notice when a prompt goes with the servers fx had.
QuietFallback == ~notice

\* Each setup limit still counts from that wait's own start.
DeadlineUnchanged == released => relAt = setupAt + Limit

TypeOK ==
  /\ now \in 1..MaxTime /\ stage \in {"idle", "pending", "auth", "hook", "refresh_retry", "queued", "taken", "running"}
  /\ turns \in 0..MaxTurns /\ counted \in 0..MaxTime /\ swAt \in 0..MaxTime
=============================================================================
