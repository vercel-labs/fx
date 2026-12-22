------------------------------ MODULE SubmitGate ------------------------------
(***************************************************************************)
(* What Enter does while a prompt the person sent waits to start            *)
(* (src/core/app/input_submit_runtime.zig `submit`, with the decision in   *)
(* src/core/session/submission_state.zig `pendingEnter`).                  *)
(*                                                                         *)
(* A prompt sent while fx is idle becomes the one pending prompt. It waits *)
(* for its frame, its adoption, then a sign-in, a hook check, or nothing,  *)
(* and is queued in the worker, which starts the turn. While it waits the  *)
(* person can press Enter on:                                              *)
(*   - another prompt;                                                     *)
(*   - a local command, such as /trace, which starts no turn;             *)
(*   - a command that sends a prompt itself, such as /sandbox setup, which *)
(*     goes through `installPendingSubmission`;                            *)
(*   - a command that changes the session, such as /new, which clears the  *)
(*     waiting prompt (`clearPendingSubmissionForSessionTransition`);      *)
(*   - /close, which closes the agent with its waiting prompt and its      *)
(*     subagents with theirs (src/core/app/app_agents_runtime.zig          *)
(*     `closeInstance`, `closeFirstInstance`, `closeBranch`).              *)
(* A subagent of the agent can hold prompts the person sent on its own     *)
(* screen. The screen shows one agent, so this agent is hidden then. They  *)
(* wait before the subagent's worker too. A session change or a close      *)
(* drops them with the agent's (`stopSubagentsForSwitch`, `dropSet`) and   *)
(* says how many in the same notice.                                       *)
(* Ctrl+C, or a failure before the worker has it, takes the pending prompt *)
(* away (`cancelPendingSubmission`, `finishPendingSubmissionFailure`), and *)
(* so does a cancelled sign-in (`cancelPromptRetryAfterAuth`).             *)
(*                                                                         *)
(* The person can show another agent while the prompt waits, and show this *)
(* one again. Each visit of the agent's tick (`collectWaitingPrompt`), on  *)
(* screen or, in "design", hidden, moves the prompt on as far as it can.   *)
(* The prompt's credential check runs only on screen and chooses the app's *)
(* one credential for its provider; the passed check stays set across the  *)
(* waits after it (a hook check, Token Pass, the skill refresh, the        *)
(* reload of a changed MCP config). While this agent is hidden, another    *)
(* agent's check can choose a credential for                               *)
(* another provider, and the worker gets the app's credential when the     *)
(* prompt is queued. On its own screen a source choice or an adoption can  *)
(* replace that credential too. Every configured connection's credential   *)
(* has the same source, so the app records whose it is, and a configured   *)
(* check holds only on screen and only while the credential is its own.    *)
(*                                                                         *)
(* Each prompt gets the number of its Enter, so the order the worker gets  *)
(* them in can be checked against the order the person sent them.         *)
(*                                                                         *)
(* Design "current" is fx before the changes: Enter on a prompt does      *)
(* nothing in any phase of the waiting prompt, a local command runs only   *)
(* while the prompt waits for a sign-in or a hook check, a prompt that a   *)
(* command sends while another is pending reaches the assert that only one *)
(* prompt is pending, and a session change drops a prompt the worker does  *)
(* not have yet with only a trace line. Design "design" holds a prompt     *)
(* behind one the worker does not have yet (`State.held`), up to a cap,    *)
(* and sends the held prompts to the worker right after the pending one,   *)
(* before the turn-start hold is let go (`admitHeldPrompts`). When the     *)
(* pending prompt leaves before the worker has it, the first held prompt   *)
(* takes its place with the hold (`promoteHeldPrompt`), except when the   *)
(* person cancels the sign-in it waits for: then the held prompts, which   *)
(* need the same sign-in, leave with it, with a notice. It runs a local    *)
(* command in every phase and says when a session change or a close      *)
(* drops prompts. A passed check that no longer holds is cleared first in  *)
(* each tick, before any wait, and when the agent leaves the screen        *)
(* (src/core/app/input_submit_runtime.zig `clearStaleCredentialCheck`,     *)
(* `noteLeftScreen`); it then runs again on screen.                        *)
(* Mutant plants one bug in the design.                                    *)
(*                                                                         *)
(* The session log keeps each prompt from the Enter that takes it out of   *)
(* the composer, so a crash while it waits loses none; SubmitRecord.tla    *)
(* models that record across the gate, the worker, and a crash.            *)
(*                                                                         *)
(* A prompt parked in `awaiting_hook_check` waits until `hook_gate` ends   *)
(* (src/core/app/app_hook_gate_runtime.zig `begin`, `take`,                *)
(* `last_outcome`). When the check is `allowed`, the prompt proceeds. When *)
(* it is `refused` or `cancelled`, `restoreParkedPromptAfterHookCheck`     *)
(* (src/core/app/input_submit_runtime.zig) prepends the parked prompt back *)
(* into the composer with a notice, withdraws its draft record, and clears *)
(* it (promoting any held prompt) instead of dispatching under the old     *)
(* setting.                                                                *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   LocalCommandRuns: a local command is never held back by a waiting     *)
(*     prompt (R2.1).                                                      *)
(*   OnePending: fx never installs a second pending prompt, which is the   *)
(*     assert that ends fx.                                                *)
(*   NoSilentDrop: a prompt the person sent never leaves unsent without a  *)
(*     notice (R3.8). A queued prompt stays in the session log, and the    *)
(*     switch counts it in its own notice.                                 *)
(*   PromptKept: no Enter on a prompt is lost. Each prompt the person sent *)
(*     is pending, held, or in the worker, or it left with a notice or by  *)
(*     the person's own Ctrl+C (R3.8). An Enter that leaves the text in    *)
(*     the composer without a word loses it.                               *)
(*   InOrder: the worker gets prompts in the order the person sent them;   *)
(*     held prompts come after the pending one, in their order.            *)
(*   HeldCapped: no more than HeldCap prompts are held (R3.7).             *)
(*   HeldOnlyBeforeWorker: prompts are held only while the pending prompt  *)
(*     waits and the worker does not have it.                              *)
(*   NoWaitOnCancelledSignIn: no prompt that waited when the person        *)
(*     cancelled its sign-in waits on as pending or held, where it would   *)
(*     only ask for that sign-in again.                                    *)
(*   NoForeignCredential: the worker never gets a prompt with a credential *)
(*     that does not serve the prompt's provider (R4.8).                   *)
(*   NoDispatchOnHookStop: neither a prompt parked in awaiting_hook_check  *)
(*     nor any prompt held behind it is queued or promoted when its hook   *)
(*     check ended refused or cancelled; all restore to the composer.      *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS
  Design,  \* "current" | "design"
  Mutant   \* see the ASSUME below

Mutants == {"none", "gate_skips_queued", "install_asserts", "drop_silently",
            "flush_after_release", "flush_before_finalize",
            "drop_held_on_cancel", "no_cap", "close_silently",
            "promote_on_sign_in_cancel", "switch_misses_child_prompts", "no_clear",
            "clear_after_hook_return",
            "clear_only_on_tick", "misses_queued_prompts", "close_cancels_only",
            "configured_holds_on_screen", "join_before_stop", "cancel_then_stop",
            "join_before_stop_all", "switch_waits_before_hold", "switch_never_releases",
            "dispatch_on_hook_refused", "dispatch_on_hook_cancelled",
            "promote_on_hook_stop"}

ASSUME Design \in {"current", "design"}
ASSUME Mutant \in Mutants
ASSUME Design = "current" => Mutant = "none"

(* `submission_state.held_prompt_cap`, scaled down; the bound on Enters    *)
(* keeps the state space finite and still passes the cap.                  *)
HeldCap == 2
MaxSent == 4

(* "idle": no pending prompt and no turn. "running": the worker began the  *)
(* turn and the pending prompt is gone.                                    *)
Phases == {"idle", "awaiting_frame", "awaiting_adoption", "adopted",
           "awaiting_auth", "awaiting_hook_check", "queued", "running"}
Waiting == Phases \ {"idle", "running"}
(* Phases in which the worker does not have the prompt yet.                *)
BeforeWorker == Waiting \ {"queued"}

VARIABLES
  phase,          \* the pending prompt's phase
  pendingCount,   \* how many pending prompts fx holds
  held,           \* a local command's Enter had no effect
  silentDrop,     \* a prompt left unsent with no notice
  sent,           \* how many prompts the person sent; the k-th is prompt k
  pendingId,      \* the pending prompt, or 0
  heldPrompts,    \* the prompts held behind the pending one, in order
  arrived,        \* the prompts in the order the worker got them
  accounted,      \* prompts that left with a notice or by the person's Ctrl+C
  cancelledSignIn, \* prompts that waited when the person cancelled their sign-in
  hookStopped,    \* prompts that waited when their hook check ended refused or cancelled
  shown,          \* the prompt's agent is on screen
  admitted,       \* the pending prompt's passed credential check (`credential_admitted`)
  credServes,     \* the app's credential serves the prompt's provider
  foreign,        \* a prompt reached the worker with a credential that does not serve it
  hookPending,    \* a setting change waits for its hooks (`hook_gate.isPending`)
  hookOutcome,    \* terminal outcome of a completed check (`hook_gate.last_outcome`) while parked: "none" | "allowed" | "refused" | "cancelled"
  hookDispatched, \* a parked prompt was queued after its hook check was refused or cancelled
  configured,     \* the prompt's provider is a configured connection
  hiddenTicked,   \* a tick visited the agent since it left the screen
  childHeld,      \* prompts a hidden subagent waits to send, before its worker
  childQueued,    \* prompts that subagent's worker has and has not started
  childSent,      \* prompts that subagent's worker started
  closeStep,      \* "none", how a close that began left the agent's worker: "stopping", "stopped", or "cancelled", or "switching", a session switch that waits for the agent's turn
  startedInClose, \* the agent's worker began its queued prompt after the close began
  childStopped,   \* a close that began stopped the subagent's worker, or a switch that began holds it
  childStartedInStop \* the subagent's worker began a queued prompt after a close or a switch began

promptVars == <<phase, pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                arrived, accounted, cancelledSignIn, hookStopped>>
screenVars == <<shown, admitted, credServes, foreign, hookPending, hookOutcome, hookDispatched, configured, hiddenTicked>>
childVars == <<childHeld, childQueued, childSent, closeStep, startedInClose, childStopped, childStartedInStop>>
vars == <<promptVars, screenVars, childVars>>

Range(s) == {s[i] : i \in DOMAIN s}

Init ==
  /\ phase = "idle"
  /\ pendingCount = 0
  /\ held = FALSE
  /\ silentDrop = FALSE
  /\ sent = 0
  /\ pendingId = 0
  /\ heldPrompts = <<>>
  /\ arrived = <<>>
  /\ accounted = {}
  /\ cancelledSignIn = {}
  /\ hookStopped = {}
  /\ shown = TRUE
  /\ admitted = FALSE
  /\ credServes = TRUE
  /\ foreign = FALSE
  /\ hookPending = FALSE
  /\ hookOutcome = "none"
  /\ hookDispatched = FALSE
  /\ configured \in BOOLEAN
  /\ hiddenTicked = FALSE
  /\ childHeld = {}
  /\ childQueued = {}
  /\ childSent = {}
  /\ closeStep = "none"
  /\ startedInClose = FALSE
  /\ childStopped = FALSE
  /\ childStartedInStop = FALSE

(* ------------------------------ The prompt ------------------------------ *)

(* The frame and the adoption, which need the agent's screen in "design" *)
(* too, and a sign-in that the check asked for.                            *)
Advance ==
  /\ \/ phase = "awaiting_frame" /\ shown /\ phase' = "awaiting_adoption"
     \/ phase = "awaiting_adoption" /\ shown /\ phase' = "adopted"
     \/ phase = "adopted" /\ shown /\ ~admitted /\ phase' = "awaiting_auth"
     \/ phase = "awaiting_auth" /\ phase' = "adopted"
  /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                 arrived, accounted, cancelledSignIn, hookStopped>>
  /\ UNCHANGED screenVars
  /\ UNCHANGED childVars

(* The pending prompt is queued in the worker, the held prompts go after  *)
(* it, and then the turn-start hold is let go. Once the hold is gone the   *)
(* worker may begin the turn.                                              *)
Queue ==
  /\ phase' = "queued"
  /\ IF Mutant = "flush_before_finalize"
       THEN /\ arrived' = arrived \o heldPrompts \o <<pendingId>>
            /\ heldPrompts' = <<>>
     ELSE IF Mutant = "flush_after_release"
       THEN /\ arrived' = Append(arrived, pendingId)
            /\ UNCHANGED heldPrompts
     ELSE /\ arrived' = Append(arrived, pendingId) \o heldPrompts
          /\ heldPrompts' = <<>>

(* Whether a passed check holds: while the app's credential serves the     *)
(* prompt's provider, and a configured connection's only on screen too     *)
(* (src/core/app/app_auth_runtime.zig `credentialCheckHolds`). For a       *)
(* configured prompt, credServes means the credential is the one resolved  *)
(* for its own connection (`AuthRuntime.configuredCredentialFor`). The     *)
(* planted bug holds a configured check on screen whatever the credential, *)
(* the code before this fix. With the record, the clears on leaving the    *)
(* screen and before a hook check are a second defense. The planted bugs   *)
(* that leave one out keep the old rule, and ScreenCredentialChange is off *)
(* for them, since the old rule fails on it whatever the clears do         *)
(* ("configured_holds_on_screen" shows that). So each of the two fails     *)
(* only through its missing clear, which shows that the clear matters.     *)
HoldsIn(onScreen) ==
  IF configured
    THEN onScreen /\ (credServes \/ Mutant \in {"configured_holds_on_screen",
                                                "clear_after_hook_return",
                                                "clear_only_on_tick"})
    ELSE credServes

(* The passed check after the clear that opens a tick. Before the change   *)
(* there is no clear; the planted bugs leave it out, or put it after the   *)
(* return of a prompt that waits for a hook check.                         *)
Cleared ==
  IF \/ Design = "current"
     \/ Mutant = "no_clear"
     \/ Mutant = "clear_after_hook_return" /\ phase = "awaiting_hook_check" /\ hookPending
    THEN admitted
    ELSE admitted /\ HoldsIn(shown)

ShouldRestoreHook ==
  /\ Design = "design"
  /\ \/ hookOutcome = "refused" /\ Mutant # "dispatch_on_hook_refused"
     \/ hookOutcome = "cancelled" /\ Mutant # "dispatch_on_hook_cancelled"

HookStopped == phase = "awaiting_hook_check" /\ hookOutcome \in {"refused", "cancelled"}

(* One visit of the agent's tick (`collectWaitingPrompt`): before the      *)
(* change only on screen. After the clear, the prompt waits for a hook     *)
(* check that has not ended; if a finished check was refused or cancelled, *)
(* `restoreParkedPromptAfterHookCheck` restores the parked prompt and any  *)
(* held prompts to the composer with a notice, leaving the gate idle. The  *)
(* planted bug "promote_on_hook_stop" promotes the first held prompt.      *)
(* Otherwise it waits for its screen when its check is not passed, or runs *)
(* for its screen when its check is not passed, or runs the check now on   *)
(* screen, choosing the prompt's own credential, and the prompt parks for  *)
(* a hook check, waits for Token Pass, the skill refresh or an MCP config  *)
(* reload, or is queued with the app's credential, whatever it is.         *)
Tick ==
  /\ phase \in {"adopted", "awaiting_hook_check"}
  /\ Design = "current" => shown
  /\ hiddenTicked' = (hiddenTicked \/ ~shown)
  /\ IF phase = "awaiting_hook_check" /\ hookPending
       THEN /\ admitted' = Cleared
            /\ UNCHANGED <<promptVars, shown, credServes, foreign, hookPending, hookOutcome, hookDispatched, configured>>
     ELSE IF phase = "awaiting_hook_check" /\ ~hookPending /\ ShouldRestoreHook
       THEN /\ hookStopped' = hookStopped \cup {pendingId} \cup Range(heldPrompts)
            /\ IF Mutant = "promote_on_hook_stop" /\ heldPrompts # <<>>
                 THEN /\ accounted' = accounted \cup {pendingId}
                      /\ phase' = "awaiting_frame"
                      /\ pendingId' = Head(heldPrompts)
                      /\ heldPrompts' = Tail(heldPrompts)
                      /\ UNCHANGED pendingCount
                 ELSE /\ accounted' = accounted \cup {pendingId} \cup Range(heldPrompts)
                      /\ phase' = "idle"
                      /\ pendingId' = 0
                      /\ heldPrompts' = <<>>
                      /\ pendingCount' = 0
            /\ admitted' = FALSE
            /\ hookOutcome' = "none"
            /\ UNCHANGED <<held, silentDrop, sent, arrived, cancelledSignIn,
                           shown, credServes, foreign, hookPending, hookDispatched, configured>>
     ELSE IF ~Cleared /\ ~shown
       THEN /\ admitted' = FALSE
            /\ phase' = "adopted"
            /\ hookOutcome' = "none"
            /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                           arrived, accounted, cancelledSignIn, hookStopped, shown, credServes, foreign,
                           hookPending, hookDispatched, configured>>
     ELSE LET serves == IF Cleared THEN credServes ELSE TRUE
          IN /\ admitted' = TRUE
             /\ credServes' = serves
             /\ \/ /\ hookPending
                   /\ phase' = "awaiting_hook_check"
                   /\ UNCHANGED <<heldPrompts, arrived, foreign, hookOutcome, hookDispatched>>
                \/ /\ phase' = "adopted"
                   /\ hookOutcome' = "none"
                   /\ UNCHANGED <<heldPrompts, arrived, foreign, hookDispatched>>
                \/ /\ ~hookPending
                   /\ Queue
                   /\ foreign' = (foreign \/ ~serves)
                   /\ hookDispatched' = (hookDispatched \/ HookStopped)
                   /\ hookOutcome' = "none"
             /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, accounted,
                            cancelledSignIn, hookStopped, shown, hookPending, configured>>
  /\ UNCHANGED childVars

(* The planted bug's flush, a step after the hold was let go.              *)
LateFlush ==
  /\ Mutant = "flush_after_release"
  /\ heldPrompts # <<>>
  /\ phase \notin BeforeWorker
  /\ arrived' = arrived \o heldPrompts
  /\ heldPrompts' = <<>>
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, sent, pendingId, accounted,
                 cancelledSignIn, hookStopped>>
  /\ UNCHANGED screenVars
  /\ UNCHANGED childVars

(* A stopped worker starts no queued prompt (`takeNextPromptLocked`); a    *)
(* cancelled one goes on to the next, also on an agent that a close is     *)
(* ending.                                                                 *)
WorkerBegins ==
  /\ phase = "queued"
  /\ closeStep # "stopped"
  /\ phase' = "running"
  /\ pendingCount' = 0
  /\ pendingId' = 0
  /\ startedInClose' = (closeStep \in {"cancelled", "stopping"})
  /\ UNCHANGED <<held, silentDrop, sent, heldPrompts, arrived, accounted, cancelledSignIn, hookStopped>>
  /\ UNCHANGED screenVars
  /\ UNCHANGED <<childHeld, childQueued, childSent, closeStep, childStopped, childStartedInStop>>

TurnEnds ==
  /\ phase = "running"
  /\ phase' = "idle"
  /\ startedInClose' = FALSE
  /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                 arrived, accounted, cancelledSignIn, hookStopped>>
  /\ UNCHANGED screenVars
  /\ UNCHANGED <<childHeld, childQueued, childSent, closeStep, childStopped, childStartedInStop>>

(* Ctrl+C, or a failure with its notice, takes the pending prompt away.    *)
(* Before the worker has it, the first held prompt takes its place and     *)
(* keeps the turn-start hold.                                              *)
PendingLeaves ==
  /\ phase \in Waiting
  /\ accounted' = accounted \cup {pendingId}
  /\ IF phase \in BeforeWorker /\ heldPrompts # <<>> /\ Mutant # "drop_held_on_cancel"
       THEN /\ phase' = "awaiting_frame"
            /\ pendingId' = Head(heldPrompts)
            /\ heldPrompts' = Tail(heldPrompts)
            /\ UNCHANGED pendingCount
       ELSE /\ phase' = "idle"
            /\ pendingId' = 0
            /\ heldPrompts' = <<>>
            /\ pendingCount' = 0
  /\ admitted' = FALSE
  /\ hookOutcome' = "none"
  /\ UNCHANGED <<held, silentDrop, sent, arrived, cancelledSignIn, hookStopped>>
  /\ UNCHANGED <<shown, credServes, foreign, hookPending, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* The person cancels the sign-in the pending prompt waits for: Esc in the *)
(* sign-in picker, typing to dismiss it, or an OAuth cancel or failure     *)
(* (`cancelPromptRetryAfterAuth`). The held prompts need the same sign-in, *)
(* so none takes the pending one's place: each would only ask for it       *)
(* again. They all leave together, and fx says how many. A promoted prompt *)
(* in the planted bug starts over, with no passed check.                   *)
SignInCancelled ==
  /\ phase = "awaiting_auth"
  /\ cancelledSignIn' = cancelledSignIn \cup {pendingId} \cup Range(heldPrompts)
  /\ IF Mutant = "promote_on_sign_in_cancel" /\ heldPrompts # <<>>
       THEN /\ accounted' = accounted \cup {pendingId}
            /\ phase' = "awaiting_frame"
            /\ pendingId' = Head(heldPrompts)
            /\ heldPrompts' = Tail(heldPrompts)
            /\ UNCHANGED pendingCount
       ELSE /\ accounted' = accounted \cup {pendingId} \cup Range(heldPrompts)
            /\ phase' = "idle"
            /\ pendingId' = 0
            /\ heldPrompts' = <<>>
            /\ pendingCount' = 0
  /\ admitted' = FALSE
  /\ UNCHANGED <<held, silentDrop, sent, arrived, hookStopped>>
  /\ UNCHANGED <<shown, credServes, foreign, hookPending, hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* ------------------------------- Enter ---------------------------------- *)

(* What `installPendingSubmission` and the worker's queue do with prompt   *)
(* `id`. Idle, it becomes the pending prompt. A turn that runs, or a       *)
(* pending prompt the worker has, queues it in the worker.                 *)
Install(id) ==
  IF phase = "idle"
    THEN /\ phase' = "awaiting_frame"
         /\ pendingCount' = 1
         /\ pendingId' = id
         /\ admitted' = FALSE
         /\ UNCHANGED <<heldPrompts, arrived, accounted>>
  ELSE IF phase \in {"running", "queued"}
    THEN /\ arrived' = Append(arrived, id)
         /\ UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, accounted, admitted>>
  \* The second install trips the assert, which ends fx: nothing follows it.
  ELSE IF Design = "current" \/ Mutant = "install_asserts"
    THEN /\ pendingCount < 2
         /\ pendingCount' = pendingCount + 1
         /\ UNCHANGED <<phase, pendingId, heldPrompts, arrived, accounted, admitted>>
  ELSE IF Len(heldPrompts) < HeldCap \/ Mutant = "no_cap"
    THEN /\ heldPrompts' = Append(heldPrompts, id)
         /\ UNCHANGED <<phase, pendingCount, pendingId, arrived, accounted, admitted>>
  \* Past the cap the text stays in the composer, with a notice.
  ELSE /\ accounted' = accounted \cup {id}
       /\ UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, arrived, admitted>>

(* Before the change the gate kept every prompt in the composer while one  *)
(* waited, with only a trace line (`keep_waiting`).                        *)
EnterPrompt ==
  /\ shown
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ IF Design = "current" /\ phase \in Waiting
       THEN UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, arrived, accounted, admitted>>
       ELSE Install(sent + 1)
  /\ UNCHANGED <<held, silentDrop, cancelledSignIn, hookStopped, shown, credServes, foreign, hookPending,
                 hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* Whether submit lets a local command through in this phase.             *)
Routes(p) ==
  IF p \notin Waiting THEN TRUE
  ELSE IF Design = "current" THEN p \in {"awaiting_auth", "awaiting_hook_check"}
  ELSE IF Mutant = "gate_skips_queued" THEN p # "queued"
  ELSE TRUE

EnterLocalCommand ==
  /\ held' = (held \/ ~Routes(phase))
  /\ UNCHANGED <<phase, pendingCount, silentDrop, sent, pendingId, heldPrompts,
                 arrived, accounted, cancelledSignIn, hookStopped>>
  /\ UNCHANGED screenVars
  /\ UNCHANGED childVars

(* The command runs only when it is routed; its prompt then reaches        *)
(* installPendingSubmission.                                               *)
EnterPromptCommand ==
  /\ shown
  /\ Routes(phase)
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ Install(sent + 1)
  /\ UNCHANGED <<held, silentDrop, cancelledSignIn, hookStopped, shown, credServes, foreign, hookPending,
                 hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* A session change, such as /new, runs only when it is routed. It clears  *)
(* the waiting prompt and the ones held behind it; one the worker has      *)
(* stays in the session log.                                               *)
SaysDrop == Design = "design" /\ Mutant # "drop_silently"

(* The waiting prompt and the ones held behind it leave, with a notice     *)
(* when `says`, and so do the hidden subagent's, counted in it when        *)
(* `saysChild`. The subagent's worker stops, and the prompts it had not    *)
(* started leave with it, counted in the same notice when `saysQueued`:    *)
(* a subagent's session does not come back. When `own`, as for a close,    *)
(* the agent's own queued prompt leaves too, counted when `saysQueued`,    *)
(* and a prompt its worker began after the close began ends with it,       *)
(* counted by nothing. So does a prompt the subagent's worker began after  *)
(* a close or a switch began.                                              *)
DropWaiting(says, saysChild, saysQueued, own) ==
  /\ phase' = "idle"
  /\ pendingCount' = 0
  /\ pendingId' = 0
  /\ heldPrompts' = <<>>
  /\ silentDrop' = \/ silentDrop
                   \/ phase \in BeforeWorker /\ ~says
                   \/ childHeld # {} /\ ~saysChild
                   \/ childQueued # {} /\ ~saysQueued
                   \/ own /\ phase = "queued" /\ ~saysQueued
                   \/ own /\ phase = "running" /\ startedInClose
                   \/ childStartedInStop
  /\ accounted' = accounted
                    \cup (IF phase \in BeforeWorker /\ says THEN {pendingId} \cup Range(heldPrompts) ELSE {})
                    \cup (IF own /\ phase = "queued" /\ saysQueued THEN {pendingId} ELSE {})
                    \cup (IF saysChild THEN childHeld ELSE {})
                    \cup (IF saysQueued THEN childQueued ELSE {})
  /\ childHeld' = {}
  /\ childQueued' = {}
  /\ closeStep' = "none"
  /\ startedInClose' = FALSE
  /\ childStopped' = FALSE
  /\ childStartedInStop' = FALSE
  /\ UNCHANGED childSent
  /\ admitted' = FALSE
  /\ hookOutcome' = "none"
  /\ UNCHANGED <<held, sent, arrived, cancelledSignIn, hookStopped, shown, credServes, foreign, hookPending,
                 hookDispatched, configured, hiddenTicked>>

(* The switch counts its subagents' prompts with the agent's in the new    *)
(* session's notice. The planted bug writes their notice where the switch  *)
(* then clears the transcript, so the new session counts only the agent's. *)
SaysSwitchChildDrop == SaysDrop /\ Mutant # "switch_misses_child_prompts"

(* The planted bug counts the prompts a stopped subagent waited to send,   *)
(* but not the ones its worker had queued, as fx did before.               *)
SaysQueuedDrop(base) == base /\ Mutant # "misses_queued_prompts"

EnterSessionChange == shown /\ Routes(phase) /\ DropWaiting(SaysDrop, SaysSwitchChildDrop, SaysQueuedDrop(SaysSwitchChildDrop), FALSE)

(* A switch while the agent's turn runs cancels the turn and waits for it  *)
(* to end: the native terminal blocks in `prepareLiveSessionTransition`,   *)
(* and the browser terminal, or a pending resize, defers the switch. That  *)
(* can take seconds for a command that ignores its stop. Only then does    *)
(* the switch stop the subagents and count                                *)
(* their prompts (`resetSessionWithBackgroundPolicy`,                      *)
(* `prepareLiveSessionTransition`, `stopSubagentsForSwitch`). It holds the *)
(* subagents with the agent from its start (`holdSubagentsForSwitch`): no  *)
(* turn starts and no running turn takes steering. The planted bug         *)
(* "switch_waits_before_hold" leaves the subagents free during the wait,   *)
(* as fx did, so a subagent's worker begins its queued prompt then.        *)
SwitchBegins ==
  /\ shown /\ Routes(phase) /\ phase = "running" /\ closeStep = "none"
  /\ closeStep' = "switching"
  /\ childStopped' = (Mutant # "switch_waits_before_hold")
  /\ UNCHANGED <<promptVars, screenVars, childHeld, childQueued, childSent, startedInClose, childStartedInStop>>

(* The agent's turn ended: the switch goes ahead.                         *)
EnterSwitchAfterWait ==
  /\ closeStep = "switching" /\ phase = "idle"
  /\ DropWaiting(SaysDrop, SaysSwitchChildDrop, SaysQueuedDrop(SaysSwitchChildDrop), FALSE)

(* A deferred switch is cancelled, for a resize that does not settle,     *)
(* input that comes too fast, or a turn that does not stop, and the old    *)
(* session goes on. The cancel lets go of the subagent with the agent      *)
(* (`releaseSwitchHolds`), not stopped, so its queued prompt can start.    *)
(* The planted bug "switch_never_releases" keeps the subagent held.       *)
SwitchCancelled ==
  /\ closeStep = "switching"
  /\ closeStep' = "none"
  /\ childStopped' = (Mutant = "switch_never_releases")
  /\ UNCHANGED <<promptVars, screenVars, childHeld, childQueued, childSent, startedInClose, childStartedInStop>>

(* /close, or the close of the first instance while another runs, takes    *)
(* the agent's waiting prompt and the ones held behind it, and the agent   *)
(* left on screen says how many. Its next prompt is the model's next       *)
(* Enter. Before this, the close freed them with only a trace line.        *)
SaysCloseDrop == Design = "design" /\ Mutant # "close_silently"

(* A close first stops the agent's worker, in one step that cancels its    *)
(* turn and sets the stop under one lock (`WorkerRuntime.requestShutdown`),*)
(* then joins its subagents' threads, then counts what the worker had      *)
(* queued (`closeTree`, `stopSet`, `dropPrompts`). Only the worker runs    *)
(* between the stop and the count, and the join is that time. Three        *)
(* planted bugs leave the worker free to begin the queued prompt before    *)
(* the count: "close_cancels_only" only cancels its turn, as `closeTree`   *)
(* did; "join_before_stop" joins the subagents' threads before it stops    *)
(* the worker, as `closeTree` did after that; and "cancel_then_stop"       *)
(* cancels the turn and sets the stop in two steps, as `requestShutdown`   *)
(* did, so the worker the cancel woke runs between them. The last two go   *)
(* through "stopping" before "stopped".                                    *)
CloseBegins ==
  /\ shown /\ Routes(phase) /\ closeStep = "none"
  /\ closeStep' = CASE Mutant = "close_cancels_only" -> "cancelled"
                    [] Mutant \in {"join_before_stop", "cancel_then_stop"} -> "stopping"
                    [] OTHER -> "stopped"
  /\ childStopped' = (Mutant # "join_before_stop_all")
  /\ UNCHANGED <<promptVars, screenVars, childHeld, childQueued, childSent, startedInClose, childStartedInStop>>

(* A planted bug's late stop: the join ended, or the second lock was taken. *)
CloseStops ==
  /\ closeStep = "stopping"
  /\ closeStep' = "stopped"
  /\ UNCHANGED <<promptVars, screenVars, childHeld, childQueued, childSent, startedInClose, childStopped, childStartedInStop>>

(* The close stops its subagents in two passes (`stopWorkersThenCommands`): *)
(* every worker stops first, then each one's commands are joined, which can *)
(* take seconds. So the subagent's worker is stopped from the close's start *)
(* on. The planted bug "join_before_stop_all" stops and joins one agent at  *)
(* a time, as `stopSet` did, so the subagent's worker runs while an earlier *)
(* agent's commands are joined, and stops only after.                       *)
ChildLateStop ==
  /\ closeStep # "none" /\ ~childStopped
  /\ childStopped' = TRUE
  /\ UNCHANGED <<promptVars, screenVars, childHeld, childQueued, childSent, closeStep, startedInClose, childStartedInStop>>

(* A subagent's worker that the close has not stopped, or the switch has   *)
(* not held, begins a queued prompt, which the count then misses.          *)
ChildStartsInStop ==
  /\ closeStep # "none" /\ ~childStopped
  /\ \E id \in childQueued :
       /\ childQueued' = childQueued \ {id}
       /\ childSent' = childSent \cup {id}
  /\ childStartedInStop' = TRUE
  /\ UNCHANGED <<promptVars, screenVars, childHeld, closeStep, startedInClose, childStopped>>

EnterClose == closeStep \in {"stopped", "cancelled"} /\ childStopped /\ DropWaiting(SaysCloseDrop, SaysCloseDrop, SaysQueuedDrop(SaysCloseDrop), TRUE)

(* The person sends a prompt on the hidden subagent's screen: the screen   *)
(* shows one agent, so this agent is hidden then. The prompt waits before  *)
(* that subagent's worker, then the worker gets it and queues it behind    *)
(* its turn, and then starts it.                                           *)
EnterChildPrompt ==
  /\ ~shown
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ childHeld' = childHeld \cup {sent + 1}
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, pendingId, heldPrompts, arrived,
                 accounted, cancelledSignIn, hookStopped, childQueued, childSent, closeStep, startedInClose,
                 childStopped, childStartedInStop>>
  /\ UNCHANGED screenVars

ChildPromptQueued ==
  /\ \E id \in childHeld :
       /\ childHeld' = childHeld \ {id}
       /\ childQueued' = childQueued \cup {id}
  /\ UNCHANGED <<childSent, closeStep, startedInClose, childStopped, childStartedInStop>>
  /\ UNCHANGED promptVars
  /\ UNCHANGED screenVars

(* A subagent that a switch holds starts nothing.                         *)
ChildPromptStarts ==
  /\ ~childStopped
  /\ \E id \in childQueued :
       /\ childQueued' = childQueued \ {id}
       /\ childSent' = childSent \cup {id}
  /\ UNCHANGED <<childHeld, closeStep, startedInClose, childStopped, childStartedInStop>>
  /\ UNCHANGED promptVars
  /\ UNCHANGED screenVars

(* ------------------------- The screen and the credential ---------------- *)

(* The person shows another agent. A passed check that does not hold off  *)
(* screen goes with the switch (`noteLeftScreen`), not with a later hidden *)
(* tick, which a pending scrollback handoff can hold back. Two planted     *)
(* bugs leave the clear to the tick: "clear_only_on_tick", and             *)
(* "clear_after_hook_return", which is the code before this fix.           *)
Hide ==
  /\ shown
  /\ shown' = FALSE
  /\ hiddenTicked' = FALSE
  /\ admitted' = IF Design = "design" /\ Mutant \notin {"no_clear", "clear_only_on_tick", "clear_after_hook_return"}
                   THEN admitted /\ HoldsIn(FALSE)
                   ELSE admitted
  /\ UNCHANGED <<promptVars, credServes, foreign, hookPending, hookOutcome, hookDispatched, configured>>
  /\ UNCHANGED childVars

(* In the gate's case of the code before this fix, a hidden tick ran       *)
(* before the agent showed again, so only a prompt parked for a hook check *)
(* kept its check.                                                         *)
Show ==
  /\ ~shown
  /\ Mutant = "clear_after_hook_return" => hiddenTicked
  /\ shown' = TRUE
  /\ UNCHANGED <<promptVars, admitted, credServes, foreign, hookPending, hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* The agent on screen, another one, runs its own credential check, which  *)
(* chooses a credential for its own provider: one that serves this prompt  *)
(* or one that does not.                                                   *)
OtherAgentCheck ==
  /\ ~shown
  /\ credServes' = ~credServes
  /\ UNCHANGED <<promptVars, shown, admitted, foreign, hookPending, hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* On this agent's own screen the app's credential changes while the       *)
(* prompt waits: a source choice or `/auth` Automatic before fx refused    *)
(* them for a waiting prompt (`rejectCredentialChangeForWaitingPrompt`),   *)
(* or a credential the app adopts on its own, such as the one found at     *)
(* launch. The credential may or may not serve this prompt.                *)
ScreenCredentialChange ==
  /\ shown
  /\ Mutant \notin {"clear_after_hook_return", "clear_only_on_tick"}
  /\ credServes' = ~credServes
  /\ UNCHANGED <<promptVars, shown, admitted, foreign, hookPending, hookOutcome, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* A setting change starts or finishes its hook check                      *)
(* (src/core/app/app_hook_gate_runtime.zig `begin`, `take`). Outside       *)
(* awaiting_hook_check, submit ignores last_outcome until a new check      *)
(* starts and clears it, so hookOutcome stays "none".                      *)
HookGate ==
  /\ IF hookPending
       THEN /\ hookPending' = FALSE
            /\ hookOutcome' \in IF phase = "awaiting_hook_check"
                                  THEN {"allowed", "refused", "cancelled"}
                                  ELSE {"none"}
       ELSE /\ hookPending' = TRUE
            /\ hookOutcome' = "none"
  /\ UNCHANGED <<promptVars, shown, admitted, credServes, foreign, hookDispatched, configured, hiddenTicked>>
  /\ UNCHANGED childVars

(* While a close runs on the terminal's thread, or a switch waits for the  *)
(* agent's turn, only the workers and the close or the switch go on.       *)
Next ==
  IF closeStep # "none"
    THEN WorkerBegins \/ TurnEnds \/ CloseStops \/ ChildLateStop \/ ChildStartsInStop \/ EnterClose \/ EnterSwitchAfterWait \/ SwitchCancelled
    ELSE
      \/ Advance
      \/ Tick
      \/ LateFlush
      \/ WorkerBegins
      \/ TurnEnds
      \/ PendingLeaves
      \/ SignInCancelled
      \/ EnterChildPrompt
      \/ ChildPromptQueued
      \/ ChildPromptStarts
      \/ EnterPrompt
      \/ EnterLocalCommand
      \/ EnterPromptCommand
      \/ EnterSessionChange
      \/ Hide
      \/ Show
      \/ OtherAgentCheck
      \/ ScreenCredentialChange
      \/ HookGate
      \/ CloseBegins
      \/ SwitchBegins

Spec == Init /\ [][Next]_vars

(* The agent's turn ends, a close or a switch that began finishes, and a   *)
(* subagent's queued prompt that can start, starts.                        *)
FairSpec ==
  /\ Spec
  /\ WF_vars(TurnEnds) /\ WF_vars(CloseStops) /\ WF_vars(ChildLateStop)
  /\ WF_vars(EnterClose) /\ WF_vars(EnterSwitchAfterWait)
  /\ SF_vars(ChildPromptStarts)

(* -------------------------------- Rules --------------------------------- *)

LocalCommandRuns == ~held
OnePending == pendingCount <= 1
NoSilentDrop == ~silentDrop

(* No subagent stays held once no close or switch is under way: a         *)
(* cancelled switch lets it go.                                            *)
NoHoldOutsideStop == closeStep = "none" => ~childStopped

(* A subagent's prompt starts at most once: one that started is no longer  *)
(* waiting or queued.                                                      *)
StartsOnce == childSent \cap (childHeld \cup childQueued) = {}

(* A subagent's queued prompt starts, or leaves with a notice, also after  *)
(* a cancelled switch held it.                                             *)
HeldPromptStarts == \A id \in 1..MaxSent : id \in childQueued ~> (id \in childSent \/ id \in accounted)

PromptKept ==
  \A id \in 1..sent :
    \/ id = pendingId
    \/ id \in Range(heldPrompts)
    \/ id \in Range(arrived)
    \/ id \in accounted
    \/ id \in childHeld
    \/ id \in childQueued
    \/ id \in childSent

InOrder ==
  \A i, j \in 1..Len(arrived) : i < j => arrived[i] < arrived[j]

HeldCapped == Len(heldPrompts) <= HeldCap

HeldOnlyBeforeWorker == heldPrompts # <<>> => phase \in BeforeWorker

NoWaitOnCancelledSignIn ==
  /\ pendingId \notin cancelledSignIn
  /\ Range(heldPrompts) \cap cancelledSignIn = {}

NoForeignCredential == ~foreign

NoDispatchOnHookStop ==
  /\ ~hookDispatched
  /\ pendingId \notin hookStopped
  /\ Range(heldPrompts) \cap hookStopped = {}
  /\ Range(arrived) \cap hookStopped = {}

TypeOK ==
  /\ phase \in Phases
  /\ pendingCount \in 0..2
  /\ held \in BOOLEAN
  /\ silentDrop \in BOOLEAN
  /\ sent \in 0..MaxSent
  /\ pendingId \in 0..MaxSent
  /\ Len(heldPrompts) <= MaxSent
  /\ Len(arrived) <= MaxSent
  /\ accounted \subseteq 1..MaxSent
  /\ cancelledSignIn \subseteq 1..MaxSent
  /\ hookStopped \subseteq 1..MaxSent
  /\ shown \in BOOLEAN
  /\ admitted \in BOOLEAN
  /\ credServes \in BOOLEAN
  /\ foreign \in BOOLEAN
  /\ hookPending \in BOOLEAN
  /\ hookOutcome \in {"none", "allowed", "refused", "cancelled"}
  /\ hookDispatched \in BOOLEAN
  /\ hookPending => hookOutcome = "none"
  /\ phase # "awaiting_hook_check" => hookOutcome = "none"
  /\ configured \in BOOLEAN
  /\ hiddenTicked \in BOOLEAN
  /\ childHeld \subseteq 1..MaxSent
  /\ childQueued \subseteq 1..MaxSent
  /\ childSent \subseteq 1..MaxSent
  /\ closeStep \in {"none", "stopping", "stopped", "cancelled", "switching"}
  /\ startedInClose \in BOOLEAN
  /\ childStopped \in BOOLEAN
  /\ childStartedInStop \in BOOLEAN
=============================================================================
