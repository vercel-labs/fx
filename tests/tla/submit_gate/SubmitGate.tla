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
(* A hidden subagent of the agent can hold prompts the person sent on its  *)
(* own screen, which wait before its worker too. A session change or a     *)
(* close drops them with the agent's (`stopSubagentsForSwitch`, `dropSet`) *)
(* and says how many in the same notice.                                   *)
(* Ctrl+C, or a failure before the worker has it, takes the pending prompt *)
(* away (`cancelPendingSubmission`, `finishPendingSubmissionFailure`), and *)
(* so does a cancelled sign-in (`cancelPromptRetryAfterAuth`).             *)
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
(* drops prompts.                                                          *)
(* Mutant plants one bug in the design.                                    *)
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
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS
  Design,  \* "current" | "design"
  Mutant   \* see the ASSUME below

Mutants == {"none", "gate_skips_queued", "install_asserts", "drop_silently",
            "flush_after_release", "flush_before_finalize",
            "drop_held_on_cancel", "no_cap", "close_silently",
            "promote_on_sign_in_cancel", "switch_misses_child_prompts",
            "misses_queued_prompts"}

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
  childHeld,      \* prompts a hidden subagent waits to send, before its worker
  childQueued,    \* prompts that subagent's worker has and has not started
  childSent       \* prompts that subagent's worker started

childVars == <<childHeld, childQueued, childSent>>
vars == <<phase, pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
          arrived, accounted, cancelledSignIn, childHeld, childQueued, childSent>>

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
  /\ childHeld = {}
  /\ childQueued = {}
  /\ childSent = {}

(* ------------------------------ The prompt ------------------------------ *)

Advance ==
  /\ \/ phase = "awaiting_frame" /\ phase' = "awaiting_adoption"
     \/ phase = "awaiting_adoption" /\ phase' = "adopted"
     \/ phase = "adopted" /\ phase' \in {"awaiting_auth", "awaiting_hook_check"}
     \/ phase = "awaiting_auth" /\ phase' = "adopted"
  /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                 arrived, accounted, cancelledSignIn>>
  /\ UNCHANGED childVars

(* `collectPendingSubmissionFacts`: the pending prompt is queued in the    *)
(* worker, the held prompts go after it, and then the turn-start hold is   *)
(* let go. Once the hold is gone the worker may begin the turn.            *)
Finalize ==
  /\ phase \in {"adopted", "awaiting_auth", "awaiting_hook_check"}
  /\ phase' = "queued"
  /\ IF Mutant = "flush_before_finalize"
       THEN /\ arrived' = arrived \o heldPrompts \o <<pendingId>>
            /\ heldPrompts' = <<>>
     ELSE IF Mutant = "flush_after_release"
       THEN /\ arrived' = Append(arrived, pendingId)
            /\ UNCHANGED heldPrompts
     ELSE /\ arrived' = Append(arrived, pendingId) \o heldPrompts
          /\ heldPrompts' = <<>>
  /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, accounted, cancelledSignIn>>
  /\ UNCHANGED childVars

(* The planted bug's flush, a step after the hold was let go.              *)
LateFlush ==
  /\ Mutant = "flush_after_release"
  /\ heldPrompts # <<>>
  /\ phase \notin BeforeWorker
  /\ arrived' = arrived \o heldPrompts
  /\ heldPrompts' = <<>>
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, sent, pendingId, accounted,
                 cancelledSignIn>>
  /\ UNCHANGED childVars

WorkerBegins ==
  /\ phase = "queued"
  /\ phase' = "running"
  /\ pendingCount' = 0
  /\ pendingId' = 0
  /\ UNCHANGED <<held, silentDrop, sent, heldPrompts, arrived, accounted, cancelledSignIn>>
  /\ UNCHANGED childVars

TurnEnds ==
  /\ phase = "running"
  /\ phase' = "idle"
  /\ UNCHANGED <<pendingCount, held, silentDrop, sent, pendingId, heldPrompts,
                 arrived, accounted, cancelledSignIn>>
  /\ UNCHANGED childVars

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
  /\ UNCHANGED <<held, silentDrop, sent, arrived, cancelledSignIn>>
  /\ UNCHANGED childVars

(* The person cancels the sign-in the pending prompt waits for: Esc in the *)
(* sign-in picker, typing to dismiss it, or an OAuth cancel or failure     *)
(* (`cancelPromptRetryAfterAuth`). The held prompts need the same sign-in, *)
(* so none takes the pending one's place: each would only ask for it       *)
(* again. They all leave together, and fx says how many.                   *)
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
  /\ UNCHANGED <<held, silentDrop, sent, arrived>>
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
         /\ UNCHANGED <<heldPrompts, arrived, accounted>>
  ELSE IF phase \in {"running", "queued"}
    THEN /\ arrived' = Append(arrived, id)
         /\ UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, accounted>>
  \* The second install trips the assert, which ends fx: nothing follows it.
  ELSE IF Design = "current" \/ Mutant = "install_asserts"
    THEN /\ pendingCount < 2
         /\ pendingCount' = pendingCount + 1
         /\ UNCHANGED <<phase, pendingId, heldPrompts, arrived, accounted>>
  ELSE IF Len(heldPrompts) < HeldCap \/ Mutant = "no_cap"
    THEN /\ heldPrompts' = Append(heldPrompts, id)
         /\ UNCHANGED <<phase, pendingCount, pendingId, arrived, accounted>>
  \* Past the cap the text stays in the composer, with a notice.
  ELSE /\ accounted' = accounted \cup {id}
       /\ UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, arrived>>

(* Before the change the gate kept every prompt in the composer while one  *)
(* waited, with only a trace line (`keep_waiting`).                        *)
EnterPrompt ==
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ IF Design = "current" /\ phase \in Waiting
       THEN UNCHANGED <<phase, pendingCount, pendingId, heldPrompts, arrived, accounted>>
       ELSE Install(sent + 1)
  /\ UNCHANGED <<held, silentDrop, cancelledSignIn>>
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
                 arrived, accounted, cancelledSignIn>>
  /\ UNCHANGED childVars

(* The command runs only when it is routed; its prompt then reaches        *)
(* installPendingSubmission.                                               *)
EnterPromptCommand ==
  /\ Routes(phase)
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ Install(sent + 1)
  /\ UNCHANGED <<held, silentDrop, cancelledSignIn>>
  /\ UNCHANGED childVars

(* A session change, such as /new, runs only when it is routed. It clears  *)
(* the waiting prompt and the ones held behind it; one the worker has      *)
(* stays in the session log.                                               *)
SaysDrop == Design = "design" /\ Mutant # "drop_silently"

(* The waiting prompt and the ones held behind it leave, with a notice     *)
(* when `says`, and so do the hidden subagent's, counted in it when        *)
(* `saysChild`. The subagent's worker stops, and the prompts it had not    *)
(* started leave with it, counted in the same notice when `saysQueued`:    *)
(* a subagent's session does not come back.                                *)
DropWaiting(says, saysChild, saysQueued) ==
  /\ phase' = "idle"
  /\ pendingCount' = 0
  /\ pendingId' = 0
  /\ heldPrompts' = <<>>
  /\ silentDrop' = \/ silentDrop
                   \/ phase \in BeforeWorker /\ ~says
                   \/ childHeld # {} /\ ~saysChild
                   \/ childQueued # {} /\ ~saysQueued
  /\ accounted' = accounted
                    \cup (IF phase \in BeforeWorker /\ says THEN {pendingId} \cup Range(heldPrompts) ELSE {})
                    \cup (IF saysChild THEN childHeld ELSE {})
                    \cup (IF saysQueued THEN childQueued ELSE {})
  /\ childHeld' = {}
  /\ childQueued' = {}
  /\ UNCHANGED <<held, sent, arrived, cancelledSignIn, childSent>>

(* The planted bug counts the prompts a stopped subagent waited to send,   *)
(* but not the ones its worker had queued, as fx did before.               *)
SaysQueuedDrop(base) == base /\ Mutant # "misses_queued_prompts"

(* The switch counts its subagents' prompts with the agent's in the new    *)
(* session's notice. The planted bug writes their notice where the switch  *)
(* then clears the transcript, so the new session counts only the agent's. *)
SaysSwitchChildDrop == SaysDrop /\ Mutant # "switch_misses_child_prompts"

EnterSessionChange == Routes(phase) /\ DropWaiting(SaysDrop, SaysSwitchChildDrop, SaysQueuedDrop(SaysSwitchChildDrop))

(* /close, or the close of the first instance while another runs, takes    *)
(* the agent's waiting prompt and the ones held behind it, and the agent   *)
(* left on screen says how many. Its next prompt is the model's next       *)
(* Enter. Before this, the close freed them with only a trace line.        *)
SaysCloseDrop == Design = "design" /\ Mutant # "close_silently"

EnterClose == Routes(phase) /\ DropWaiting(SaysCloseDrop, SaysCloseDrop, SaysQueuedDrop(SaysCloseDrop))

(* The person sends a prompt on the hidden subagent's screen, and it waits *)
(* before that subagent's worker, then the worker gets it and queues it    *)
(* behind its turn, and then starts it.                                    *)
EnterChildPrompt ==
  /\ sent < MaxSent
  /\ sent' = sent + 1
  /\ childHeld' = childHeld \cup {sent + 1}
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, pendingId, heldPrompts, arrived,
                 accounted, cancelledSignIn, childQueued, childSent>>

ChildPromptQueued ==
  /\ \E id \in childHeld :
       /\ childHeld' = childHeld \ {id}
       /\ childQueued' = childQueued \cup {id}
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, sent, pendingId, heldPrompts, arrived,
                 accounted, cancelledSignIn, childSent>>

ChildPromptStarts ==
  /\ \E id \in childQueued :
       /\ childQueued' = childQueued \ {id}
       /\ childSent' = childSent \cup {id}
  /\ UNCHANGED <<phase, pendingCount, held, silentDrop, sent, pendingId, heldPrompts, arrived,
                 accounted, cancelledSignIn, childHeld>>

Next ==
  \/ Advance
  \/ Finalize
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
  \/ EnterClose

Spec == Init /\ [][Next]_vars

(* -------------------------------- Rules --------------------------------- *)

LocalCommandRuns == ~held
OnePending == pendingCount <= 1
NoSilentDrop == ~silentDrop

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
  /\ childHeld \subseteq 1..MaxSent
  /\ childQueued \subseteq 1..MaxSent
  /\ childSent \subseteq 1..MaxSent
=============================================================================
