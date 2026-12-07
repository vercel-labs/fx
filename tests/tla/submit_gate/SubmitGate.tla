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
(*   - a local command, such as /trace, which starts no turn;             *)
(*   - a command that sends a prompt itself, such as /sandbox setup, which *)
(*     goes through `installPendingSubmission`;                            *)
(*   - a command that changes the session, such as /new, which clears the  *)
(*     waiting prompt (`clearPendingSubmissionForSessionTransition`).      *)
(*                                                                         *)
(* Design "current" is fx before the change: a local command runs only     *)
(* while the prompt waits for a sign-in or a hook check, and a prompt that *)
(* a command sends while another is pending reaches the assert that only  *)
(* one prompt is pending. Both drop a prompt the worker does not have yet  *)
(* on a session change with only a trace line. Design "design" runs a     *)
(* local command in every phase, refuses, with a notice, a prompt that     *)
(* would go ahead of one the worker does not have yet, and says when a     *)
(* session change drops such a prompt. Mutant plants one bug in the design.*)
(*                                                                         *)
(* Rules:                                                                  *)
(*   LocalCommandRuns: a local command is never held back by a waiting     *)
(*     prompt (R2.1).                                                      *)
(*   OnePending: fx never installs a second pending prompt, which is the   *)
(*     assert that ends fx.                                                *)
(*   NoSilentDrop: a prompt the person sent never leaves unsent without a  *)
(*     notice (R3.8). A queued prompt stays in the session log, and the    *)
(*     switch counts it in its own notice.                                 *)
(***************************************************************************)
EXTENDS Naturals, TLC

CONSTANTS
  Design,  \* "current" | "design"
  Mutant   \* "none" | "gate_skips_queued" | "install_asserts" | "drop_silently"

ASSUME Design \in {"current", "design"}
ASSUME Mutant \in {"none", "gate_skips_queued", "install_asserts", "drop_silently"}
ASSUME Design = "current" => Mutant = "none"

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
  silentDrop      \* a prompt left unsent with no notice

vars == <<phase, pendingCount, held, silentDrop>>

Init ==
  /\ phase = "idle"
  /\ pendingCount = 0
  /\ held = FALSE
  /\ silentDrop = FALSE

(* ------------------------------ The prompt ------------------------------ *)

SendPrompt ==
  /\ phase = "idle"
  /\ phase' = "awaiting_frame"
  /\ pendingCount' = 1
  /\ UNCHANGED <<held, silentDrop>>

Advance ==
  /\ \/ phase = "awaiting_frame" /\ phase' = "awaiting_adoption"
     \/ phase = "awaiting_adoption" /\ phase' = "adopted"
     \/ phase = "adopted" /\ phase' \in {"awaiting_auth", "awaiting_hook_check", "queued"}
     \/ phase = "awaiting_auth" /\ phase' \in {"adopted", "queued"}
     \/ phase = "awaiting_hook_check" /\ phase' = "queued"
  /\ UNCHANGED <<pendingCount, held, silentDrop>>

WorkerBegins ==
  /\ phase = "queued"
  /\ phase' = "running"
  /\ pendingCount' = 0
  /\ UNCHANGED <<held, silentDrop>>

TurnEnds ==
  /\ phase = "running"
  /\ phase' = "idle"
  /\ UNCHANGED <<pendingCount, held, silentDrop>>

(* ------------------------------- Enter ---------------------------------- *)

(* Whether submit lets a local command through in this phase.             *)
Routes(p) ==
  IF p \notin Waiting THEN TRUE
  ELSE IF Design = "current" THEN p \in {"awaiting_auth", "awaiting_hook_check"}
  ELSE IF Mutant = "gate_skips_queued" THEN p # "queued"
  ELSE TRUE

EnterLocalCommand ==
  /\ held' = (held \/ ~Routes(phase))
  /\ UNCHANGED <<phase, pendingCount, silentDrop>>

(* The command runs only when it is routed; its prompt then reaches        *)
(* installPendingSubmission. A turn that runs queues it in the worker.     *)
EnterPromptCommand ==
  /\ Routes(phase)
  /\ IF phase = "idle"
       THEN /\ phase' = "awaiting_frame"
            /\ pendingCount' = 1
     ELSE IF phase \in {"running", "queued"}
       THEN UNCHANGED <<phase, pendingCount>>
     \* The second install trips the assert, which ends fx: nothing follows it.
     ELSE IF Design = "current" \/ Mutant = "install_asserts"
       THEN /\ pendingCount < 2
            /\ pendingCount' = pendingCount + 1
            /\ UNCHANGED phase
     \* The design refuses it with a notice.
     ELSE UNCHANGED <<phase, pendingCount>>
  /\ UNCHANGED <<held, silentDrop>>

(* A session change, such as /new, runs only when it is routed. It clears  *)
(* the waiting prompt; one the worker has stays in the session log.       *)
SaysDrop == Design = "design" /\ Mutant # "drop_silently"

EnterSessionChange ==
  /\ Routes(phase)
  /\ phase' = "idle"
  /\ pendingCount' = 0
  /\ silentDrop' = (silentDrop \/ (phase \in BeforeWorker /\ ~SaysDrop))
  /\ UNCHANGED held

Next ==
  \/ SendPrompt
  \/ Advance
  \/ WorkerBegins
  \/ TurnEnds
  \/ EnterLocalCommand
  \/ EnterPromptCommand
  \/ EnterSessionChange

Spec == Init /\ [][Next]_vars

(* -------------------------------- Rules --------------------------------- *)

LocalCommandRuns == ~held
OnePending == pendingCount <= 1
NoSilentDrop == ~silentDrop

TypeOK ==
  /\ phase \in Phases
  /\ pendingCount \in 0..2
  /\ held \in BOOLEAN
  /\ silentDrop \in BOOLEAN
=============================================================================
