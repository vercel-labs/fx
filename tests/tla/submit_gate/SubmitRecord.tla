----------------------------- MODULE SubmitRecord -----------------------------
(***************************************************************************)
(* The session log's record of each prompt the person sends, from the     *)
(* Enter that takes it out of the composer until a turn delivers it, and  *)
(* across a crash (FXC-4084).                                             *)
(*                                                                         *)
(* A prompt sent while fx is idle waits in the submit gate as the pending *)
(* prompt, for example while a setting change's ConfigChange hooks run,   *)
(* and prompts sent meanwhile wait behind it, up to a cap                 *)
(* (src/core/app/input_submit_runtime.zig `installPendingSubmission`,     *)
(* `holdBehindPending`; `tests/tla/submit_gate/SubmitGate.tla`). The gate *)
(* then hands them all to the worker in order (`admitHeldPrompts`). A     *)
(* prompt sent while a turn runs, or while the worker has the pending     *)
(* one, goes straight to the worker's queue. A turn takes the head of the *)
(* queue and writes its item with `input_delivered` in one batch           *)
(* (`tests/tla/session/AcceptedInput.tla` design "a2").                   *)
(*                                                                         *)
(* Ctrl+C or a failure takes the pending prompt away, and the first held   *)
(* prompt takes its place; a session change, a close, the exit, or a      *)
(* cancelled sign-in drops every prompt the gate holds, with a notice.    *)
(* A crash loses everything in memory. The next launch puts each record   *)
(* that is still open back in the composer, in log order, withdraws it,   *)
(* and sends nothing: the person sends the composer's text as a new       *)
(* prompt (src/core/app/app_session_runtime.zig `applyPendingInputRestore`).*)
(*                                                                         *)
(* Design "current" is fx before FXC-4084: only the worker's admission    *)
(* records a prompt, so the gate's prompts have no record while they      *)
(* wait. Design "design" records each prompt when it leaves the composer, *)
(* through the worker's writer (`WorkerRuntime.acceptUserInput`), hands   *)
(* the id to the worker with the prompt so the worker writes no second    *)
(* record, and withdraws the record of a prompt that leaves the gate      *)
(* before the worker has it (`withdrawDraftRecord`). Mutant plants one    *)
(* bug in the design.                                                     *)
(*                                                                         *)
(* A new session has no folder until its first turn starts (D2), so its    *)
(* log lives in memory and a crash before then loses every record          *)
(* (`Fresh`). In the design, the workspace draft keeps the text of each    *)
(* prompt sent while the session has no folder, until the first turn's     *)
(* start saves the log with their records, or the prompt leaves with a     *)
(* notice or a Ctrl+C; after a crash, the next launch in that folder puts  *)
(* the draft back in the composer and sends nothing (FXC-2841: the       *)
(* records `src/core/session/session_adapter.zig` `unsavedPrompts` names,  *)
(* which `src/core/app/app_session_runtime.zig` `draftText` keeps). The    *)
(* planted bug drop_draft_at_enter is fx before that: Enter clears the     *)
(* draft, so a crash loses the prompt.                                     *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   KeptAcrossCrash: after a crash, every prompt the person sent that no  *)
(*     turn delivered and that did not leave with a notice or a Ctrl+C has *)
(*     an open record, or was given back already (R3.4); in a session     *)
(*     with no folder yet, the workspace draft keeps its text instead.     *)
(*   OneRecord: no prompt has two `input_accepted` lines.                  *)
(*   DeliveredOnce: no prompt is delivered twice, and a delivered prompt   *)
(*     never comes back in the composer.                                   *)
(*   LeftNeverRestored: a prompt that left with a notice or a Ctrl+C never *)
(*     comes back in the composer.                                         *)
(*   RestoredOnce: a resume gives each prompt back at most once.           *)
(*   RestoredInOrder: the composer gives prompts back in the order the     *)
(*     person sent them.                                                   *)
(*   NoAutoSend: only a prompt the person sent in this run waits in the    *)
(*     gate or the worker's queue; a resume sends nothing on its own.      *)
(*   DraftOnlyBeforeFolder: the workspace draft keeps sent prompts only    *)
(*     while the session has no folder (FXC-2841).                         *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Design,     \* "current" | "design"
  Mutant,     \* see the ASSUME below
  MaxPrompts, \* prompt ids are 1..MaxPrompts, in the order the person sends them
  HeldCap,    \* `submission_state.held_prompt_cap`, scaled down
  MaxCrashes,
  Fresh       \* the session has no folder yet when the run starts (D2)

Mutants == {"none", "record_twice", "keep_on_cancel", "keep_on_drop",
            "withdraw_promoted", "auto_send_restored", "drop_draft_at_enter",
            "keep_draft_after_folder", "keep_draft_on_cancel"}

ASSUME Design \in {"current", "design"}
ASSUME Mutant \in Mutants
ASSUME Design = "current" => Mutant = "none"
ASSUME MaxPrompts \in Nat /\ HeldCap \in Nat /\ MaxCrashes \in Nat
ASSUME Fresh \in BOOLEAN

Prompts == 1..MaxPrompts
RecordStates == {"none", "open", "delivered", "withdrawn"}

VARIABLES
  next,         \* the id of the next prompt the person sends
  gate,         \* the submit gate: the pending prompt, then the ones held behind it
  queue,        \* the worker's queue, in order
  busy,         \* a turn runs
  record,       \* each prompt's record in the session log
  lines,        \* how many `input_accepted` lines each prompt has
  delivered,    \* how many times a turn delivered each prompt
  composer,     \* the prompts the last resume gave back, which wait for the person
  restored,     \* how many times a resume gave each prompt back
  sent,         \* every prompt the person sent and fx took out of the composer
  sentNow,      \* the prompts the person sent in this run
  left,         \* the prompts that left with a notice or by the person's Ctrl+C
  crashed,      \* fx is down after a crash
  crashes,
  published,    \* the session has its folder, so its log is on disk
  draft,        \* the sent prompts whose text the workspace draft keeps
  givenBack     \* the prompts a launch gave back in the composer from the draft

vars == <<next, gate, queue, busy, record, lines, delivered, composer, restored,
          sent, sentNow, left, crashed, crashes, published, draft, givenBack>>

Range(s) == {s[i] : i \in DOMAIN s}

TypeOK ==
  /\ next \in 1..(MaxPrompts + 1)
  /\ gate \in Seq(Prompts) /\ queue \in Seq(Prompts) /\ composer \in Seq(Prompts)
  /\ busy \in BOOLEAN /\ crashed \in BOOLEAN
  /\ record \in [Prompts -> RecordStates]
  /\ lines \in [Prompts -> Nat] /\ delivered \in [Prompts -> Nat] /\ restored \in [Prompts -> Nat]
  /\ sent \subseteq Prompts /\ sentNow \subseteq Prompts /\ left \subseteq Prompts
  /\ crashes \in 0..MaxCrashes
  /\ published \in BOOLEAN /\ draft \subseteq Prompts /\ givenBack \subseteq Prompts

Init ==
  /\ next = 1
  /\ gate = <<>>
  /\ queue = <<>>
  /\ busy = FALSE
  /\ record = [p \in Prompts |-> "none"]
  /\ lines = [p \in Prompts |-> 0]
  /\ delivered = [p \in Prompts |-> 0]
  /\ composer = <<>>
  /\ restored = [p \in Prompts |-> 0]
  /\ sent = {}
  /\ sentNow = {}
  /\ left = {}
  /\ crashed = FALSE
  /\ crashes = 0
  /\ published = ~Fresh
  /\ draft = {}
  /\ givenBack = {}

(* The worker's writer adds an `input_accepted` line for each prompt in    *)
(* `ps` (`AcceptedInputHooks.record_accepted`).                            *)
Accept(rec, ln, ps) ==
  /\ record' = [p \in Prompts |-> IF p \in ps THEN "open" ELSE rec[p]]
  /\ lines' = [p \in Prompts |-> IF p \in ps THEN ln[p] + 1 ELSE ln[p]]

(* `input_withdrawn` for each prompt in `ps`.                              *)
Withdraw(ps) == [p \in Prompts |-> IF p \in ps /\ record[p] = "open" THEN "withdrawn" ELSE record[p]]

(* ------------------------------- Enter ---------------------------------- *)

(* The person sends prompt `next`. Idle, it becomes the pending prompt.    *)
(* While the gate holds a prompt it waits behind it, up to the cap; past   *)
(* the cap it stays in the composer, with a notice, and is not sent. While *)
(* a turn runs or the worker has prompts, it goes to the worker's queue,   *)
(* whose admission records it. While the session has no folder, the       *)
(* design's workspace draft keeps the text of a prompt that leaves the     *)
(* composer; `gone` is the text that leaves the draft with this Enter.     *)
DraftKeeps == Design = "design" /\ Mutant # "drop_draft_at_enter"

EnterPrompt(gone) ==
  /\ ~crashed
  /\ next <= MaxPrompts
  /\ LET id == next IN
     /\ next' = next + 1
     /\ IF gate = <<>> /\ (busy \/ queue # <<>>)
          THEN /\ queue' = Append(queue, id)
               /\ Accept(record, lines, {id})
               /\ sent' = sent \cup {id}
               /\ sentNow' = sentNow \cup {id}
               /\ UNCHANGED <<gate, left>>
        ELSE IF gate = <<>> \/ Len(gate) <= HeldCap
          THEN /\ gate' = Append(gate, id)
               /\ IF Design = "design" THEN Accept(record, lines, {id}) ELSE UNCHANGED <<record, lines>>
               /\ sent' = sent \cup {id}
               /\ sentNow' = sentNow \cup {id}
               /\ UNCHANGED <<queue, left>>
        ELSE /\ left' = left \cup {id}
             /\ UNCHANGED <<gate, queue, record, lines, sent, sentNow>>
     /\ draft' = (draft \ gone) \cup (IF ~published /\ DraftKeeps /\ id \in sent' THEN {id} ELSE {})
  /\ UNCHANGED <<busy, delivered, restored, crashed, crashes, published, givenBack>>

Enter == EnterPrompt({}) /\ UNCHANGED composer

(* The person sends the text a resume gave back, as one new prompt. The    *)
(* given-back prompts' own records were withdrawn by the resume.           *)
SendComposer ==
  /\ composer # <<>>
  /\ composer' = <<>>
  /\ EnterPrompt(Range(composer))

(* -------------------------- The gate's prompts -------------------------- *)

(* The gate hands its prompts to the worker, the pending one first, before *)
(* the turn-start hold is let go. In the design each goes with its record; *)
(* before it, the worker's admission records each one now. The planted bug *)
(* hands a prompt over without its id, so the worker records it again.     *)
Queue ==
  /\ ~crashed
  /\ gate # <<>>
  /\ queue' = queue \o gate
  /\ gate' = <<>>
  /\ IF Design = "current" \/ Mutant = "record_twice"
       THEN Accept(record, lines, Range(gate))
       ELSE UNCHANGED <<record, lines>>
  /\ UNCHANGED <<next, busy, delivered, composer, restored, sent, sentNow, left, crashed, crashes, published, draft, givenBack>>

(* Ctrl+C, or a failure with its notice, takes the pending prompt away     *)
(* before the worker has it; the first held prompt takes its place.        *)
Cancel ==
  /\ ~crashed
  /\ gate # <<>>
  /\ LET id == Head(gate) IN
     /\ gate' = Tail(gate)
     /\ left' = left \cup {id}
     /\ record' = CASE Design = "current" \/ Mutant = "keep_on_cancel" -> record
                    [] Mutant = "withdraw_promoted" -> Withdraw(Range(gate))
                    [] OTHER -> Withdraw({id})
     /\ draft' = IF Mutant = "keep_draft_on_cancel" THEN draft ELSE draft \ {id}
  /\ UNCHANGED <<next, queue, busy, lines, delivered, composer, restored, sent, sentNow, crashed, crashes, published, givenBack>>

(* A session change, a close, the exit, or a cancelled sign-in drops every *)
(* prompt the gate holds, and says how many.                               *)
Drop ==
  /\ ~crashed
  /\ gate # <<>>
  /\ gate' = <<>>
  /\ left' = left \cup Range(gate)
  /\ record' = IF Design = "current" \/ Mutant = "keep_on_drop" THEN record ELSE Withdraw(Range(gate))
  /\ draft' = draft \ Range(gate)
  /\ UNCHANGED <<next, queue, busy, lines, delivered, composer, restored, sent, sentNow, crashed, crashes, published, givenBack>>

(* ------------------------------ The worker ------------------------------ *)

(* A turn takes the head of the queue: a new turn when none runs, or a     *)
(* steer into the one that runs. Its item and `input_delivered` land in    *)
(* one batch.                                                              *)
Deliver ==
  /\ ~crashed
  /\ gate = <<>>
  /\ queue # <<>>
  /\ LET id == Head(queue) IN
     /\ queue' = Tail(queue)
     /\ delivered' = [delivered EXCEPT ![id] = @ + 1]
     /\ record' = [record EXCEPT ![id] = IF @ = "open" THEN "delivered" ELSE @]
  /\ busy' = TRUE
  \* The first turn's start gives the session its folder and saves its log,
  \* with every record it held, so the draft moves to the session's folder
  \* and keeps no sent prompt from then on.
  /\ published' = TRUE
  /\ draft' = IF Mutant = "keep_draft_after_folder" THEN draft ELSE {}
  /\ UNCHANGED <<next, gate, lines, composer, restored, sent, sentNow, left, crashed, crashes, givenBack>>

TurnEnds ==
  /\ ~crashed
  /\ busy
  /\ busy' = FALSE
  /\ UNCHANGED <<next, gate, queue, record, lines, delivered, composer, restored, sent, sentNow, left, crashed, crashes, published, draft, givenBack>>

(* ------------------------------ The crash ------------------------------- *)

(* kill -9, or a copy of the profile taken now: everything in memory is    *)
(* gone, and only the session log stays.                                   *)
Crash ==
  /\ ~crashed
  /\ crashes < MaxCrashes
  /\ crashed' = TRUE
  /\ crashes' = crashes + 1
  /\ gate' = <<>>
  /\ queue' = <<>>
  /\ busy' = FALSE
  /\ composer' = <<>>
  /\ sentNow' = {}
  \* A log that lives only in memory goes with the process.
  /\ record' = IF published THEN record ELSE [p \in Prompts |-> "none"]
  /\ lines' = IF published THEN lines ELSE [p \in Prompts |-> 0]
  /\ UNCHANGED <<next, delivered, restored, sent, left, published, draft, givenBack>>

(* The open records, in log order. Ids grow with each Enter, and each     *)
(* prompt has its line written at its Enter or its admission, so id order  *)
(* is log order for the prompts of one design.                            *)
Ordered(S) ==
  LET O[T \in SUBSET Prompts] ==
        IF T = {} THEN <<>>
        ELSE LET m == CHOOSE x \in T : \A y \in T : x <= y
             IN <<m>> \o O[T \ {m}]
  IN O[S]

OpenRecords == Ordered({p \in Prompts : record[p] = "open"})

(* The next launch gives each open record back in the composer, withdraws *)
(* it, and sends nothing. The planted bug sends them itself.               *)
Resume ==
  /\ crashed
  /\ crashed' = FALSE
  /\ IF published
       THEN /\ LET back == OpenRecords IN
               /\ restored' = [p \in Prompts |-> IF p \in Range(back) THEN restored[p] + 1 ELSE restored[p]]
               /\ record' = Withdraw(Range(back))
               /\ IF Mutant = "auto_send_restored"
                    THEN /\ gate' = back
                         /\ UNCHANGED composer
                    ELSE /\ composer' = back
                         /\ UNCHANGED gate
            /\ UNCHANGED givenBack
       \* A session that never had a folder is gone; the next launch in the
       \* folder starts a new one and puts the draft back in the composer.
       ELSE /\ composer' = Ordered(draft)
            /\ givenBack' = givenBack \cup draft
            /\ UNCHANGED <<restored, record, gate>>
  /\ UNCHANGED <<next, queue, busy, lines, delivered, sent, sentNow, left, crashes, published, draft>>

Next ==
  \/ Enter
  \/ SendComposer
  \/ Queue
  \/ Cancel
  \/ Drop
  \/ Deliver
  \/ TurnEnds
  \/ Crash
  \/ Resume

Spec == Init /\ [][Next]_vars

(* -------------------------------- Rules --------------------------------- *)

KeptAcrossCrash ==
  crashed =>
    \A p \in sent \ left :
      delivered[p] > 0 \/ record[p] = "open" \/ restored[p] > 0 \/ p \in draft \/ p \in givenBack

OneRecord == \A p \in Prompts : lines[p] <= 1

DeliveredOnce ==
  \A p \in Prompts :
    /\ delivered[p] <= 1
    /\ delivered[p] > 0 => p \notin Range(composer) /\ restored[p] = 0 /\ p \notin givenBack

LeftNeverRestored == \A p \in left : p \notin Range(composer) /\ restored[p] = 0 /\ p \notin givenBack

RestoredOnce == \A p \in Prompts : restored[p] <= 1

RestoredInOrder == \A i, j \in DOMAIN composer : i < j => composer[i] < composer[j]

NoAutoSend == Range(gate) \cup Range(queue) \subseteq sentNow

\* The workspace draft keeps sent prompts only while the session has no folder.
DraftOnlyBeforeFolder == published => draft = {}
=============================================================================
