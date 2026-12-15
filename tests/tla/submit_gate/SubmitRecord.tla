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
(* Ctrl+C takes the pending prompt away, and the first held prompt takes   *)
(* its place; a session change, a close, the exit, or a cancelled sign-in *)
(* drops every prompt the gate holds, with a notice. A prompt the worker  *)
(* refuses, the pending one or the held ones after the first it refuses,  *)
(* leaves memory with a notice but keeps its record, so the next launch   *)
(* gives it back (FXC-4090).                                              *)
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
(* before the worker has it (`withdrawDraftRecord`). A prompt whose line  *)
(* cannot be written stays in the composer (`Refuse`). Mutant plants one  *)
(* bug in the design.                                                     *)
(*                                                                         *)
(* Rules:                                                                  *)
(*   KeptAcrossCrash: after a crash, every prompt the person sent that no  *)
(*     turn delivered and that did not leave with a notice or a Ctrl+C has *)
(*     an open record, or was given back already (R3.4). A prompt the log  *)
(*     cannot hold has no record to keep.                                  *)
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
(*   RefusedNeverSent: a prompt whose record could not be written stays in *)
(*     the composer, with a notice, and is never sent (FXC-4089).          *)
(*   CannotHoldNeverRefused: a prompt the log cannot hold, such as a paste *)
(*     above a log line's limit before the session has a folder for blobs, *)
(*     is sent without a record, since writing it again would fail too.    *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
  Design,     \* "current" | "design"
  Mutant,     \* see the ASSUME below
  MaxPrompts, \* prompt ids are 1..MaxPrompts, in the order the person sends them
  HeldCap,    \* `submission_state.held_prompt_cap`, scaled down
  MaxCrashes,
  CannotHold  \* the prompts the session log cannot hold (`logCannotHold`)

Mutants == {"none", "record_twice", "keep_on_cancel", "keep_on_drop",
            "withdraw_promoted", "auto_send_restored", "send_unrecorded",
            "refuse_cannot_hold", "withdraw_refused"}

ASSUME Design \in {"current", "design"}
ASSUME Mutant \in Mutants
ASSUME Design = "current" => Mutant = "none"
ASSUME MaxPrompts \in Nat /\ HeldCap \in Nat /\ MaxCrashes \in Nat
ASSUME CannotHold \subseteq 1..MaxPrompts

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
  refused,      \* the prompts fx kept in the composer, with a notice, because their record could not be written
  crashed,      \* fx is down after a crash
  crashes

vars == <<next, gate, queue, busy, record, lines, delivered, composer, restored,
          sent, sentNow, left, refused, crashed, crashes>>

Range(s) == {s[i] : i \in DOMAIN s}

TypeOK ==
  /\ next \in 1..(MaxPrompts + 1)
  /\ gate \in Seq(Prompts) /\ queue \in Seq(Prompts) /\ composer \in Seq(Prompts)
  /\ busy \in BOOLEAN /\ crashed \in BOOLEAN
  /\ record \in [Prompts -> RecordStates]
  /\ lines \in [Prompts -> Nat] /\ delivered \in [Prompts -> Nat] /\ restored \in [Prompts -> Nat]
  /\ sent \subseteq Prompts /\ sentNow \subseteq Prompts /\ left \subseteq Prompts /\ refused \subseteq Prompts
  /\ crashes \in 0..MaxCrashes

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
  /\ refused = {}
  /\ crashed = FALSE
  /\ crashes = 0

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
(* whose admission records it.                                             *)
(*                                                                         *)
(* The `input_accepted` line can fail to be written, as on a full disk     *)
(* ("fault"). fx then keeps the prompt in the composer, with a notice, and *)
(* does not send it (FXC-4089). Before that, fx sent it without its        *)
(* record, which design "current" and the planted bug send_unrecorded do.  *)
(* Design "current" writes no line at a held prompt's Enter, so no write   *)
(* can fail there. The log cannot hold a prompt in CannotHold at all       *)
(* ("cannot_hold"), so fx sends it without a record, as it did before      *)
(* FXC-4089; the planted bug refuse_cannot_hold, fx at the first FXC-4089  *)
(* change, keeps it in the composer, where no retry can ever send it.      *)
Refuse(id) ==
  /\ refused' = refused \cup {id}
  /\ UNCHANGED <<gate, queue, record, lines, sent, sentNow, left>>

FailsOpen == Design = "current" \/ Mutant = "send_unrecorded"

Write(id, saved) ==
  IF id \in CannotHold THEN "cannot_hold" ELSE IF saved THEN "written" ELSE "fault"

Refuses(write) ==
  \/ write = "fault" /\ ~FailsOpen
  \/ write = "cannot_hold" /\ Mutant = "refuse_cannot_hold"

EnterPrompt ==
  /\ ~crashed
  /\ next <= MaxPrompts
  /\ \E saved \in BOOLEAN : LET id == next
                               write == Write(id, saved) IN
     /\ next' = next + 1
     /\ IF gate = <<>> /\ (busy \/ queue # <<>>)
          THEN IF Refuses(write)
                 THEN Refuse(id)
                 ELSE /\ queue' = Append(queue, id)
                      /\ IF write = "written" THEN Accept(record, lines, {id}) ELSE UNCHANGED <<record, lines>>
                      /\ sent' = sent \cup {id}
                      /\ sentNow' = sentNow \cup {id}
                      /\ UNCHANGED <<gate, left, refused>>
        ELSE IF gate = <<>> \/ Len(gate) <= HeldCap
          THEN IF Design = "design" /\ Refuses(write)
                 THEN Refuse(id)
                 ELSE /\ gate' = Append(gate, id)
                      /\ IF Design = "design" /\ write = "written" THEN Accept(record, lines, {id}) ELSE UNCHANGED <<record, lines>>
                      /\ sent' = sent \cup {id}
                      /\ sentNow' = sentNow \cup {id}
                      /\ UNCHANGED <<queue, left, refused>>
        ELSE /\ left' = left \cup {id}
             /\ UNCHANGED <<gate, queue, record, lines, sent, sentNow, refused>>
  /\ UNCHANGED <<busy, delivered, restored, crashed, crashes>>

Enter == EnterPrompt /\ UNCHANGED composer

(* The person sends the text a resume gave back, as one new prompt. The    *)
(* given-back prompts' own records were withdrawn by the resume.           *)
SendComposer ==
  /\ composer # <<>>
  /\ composer' = <<>>
  /\ EnterPrompt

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
       THEN Accept(record, lines, Range(gate) \ CannotHold)
       ELSE UNCHANGED <<record, lines>>
  /\ UNCHANGED <<refused, next, busy, delivered, composer, restored, sent, sentNow, left, crashed, crashes>>

(* The worker takes the first `k` prompts and refuses the one after them,  *)
(* so the gate hands it no more (`admitHeldPrompts`). The refused ones      *)
(* leave memory with a notice and keep their records; the planted bug       *)
(* withdraws them, as fx did before FXC-4090.                               *)
QueueRefuses ==
  /\ ~crashed
  /\ Len(gate) >= 2
  /\ \E k \in 1..(Len(gate) - 1) :
       LET taken == SubSeq(gate, 1, k)
           rest == SubSeq(gate, k + 1, Len(gate))
       IN /\ queue' = queue \o taken
          /\ gate' = <<>>
          /\ IF Design = "current"
               THEN Accept(record, lines, Range(taken) \ CannotHold)
               ELSE /\ record' = IF Mutant = "withdraw_refused" THEN Withdraw(Range(rest)) ELSE record
                    /\ UNCHANGED lines
  /\ UNCHANGED <<refused, next, busy, delivered, composer, restored, sent, sentNow, left, crashed, crashes>>

(* Ctrl+C takes the pending prompt away before the worker has it; the     *)
(* first held prompt takes its place.                                      *)
Cancel ==
  /\ ~crashed
  /\ gate # <<>>
  /\ LET id == Head(gate) IN
     /\ gate' = Tail(gate)
     /\ left' = left \cup {id}
     /\ record' = CASE Design = "current" \/ Mutant = "keep_on_cancel" -> record
                    [] Mutant = "withdraw_promoted" -> Withdraw(Range(gate))
                    [] OTHER -> Withdraw({id})
  /\ UNCHANGED <<refused, next, queue, busy, lines, delivered, composer, restored, sent, sentNow, crashed, crashes>>

(* The worker refuses the pending prompt (`finishPendingSubmissionFailure`): *)
(* it leaves memory with a notice and keeps its record, and the first held *)
(* prompt takes its place. The planted bug withdraws its record.           *)
PendingRefused ==
  /\ ~crashed
  /\ gate # <<>>
  /\ LET id == Head(gate) IN
     /\ gate' = Tail(gate)
     /\ record' = IF Design = "design" /\ Mutant = "withdraw_refused" THEN Withdraw({id}) ELSE record
  /\ UNCHANGED <<refused, next, queue, busy, lines, delivered, composer, restored, sent, sentNow, left, crashed, crashes>>

(* A session change, a close, the exit, or a cancelled sign-in drops every *)
(* prompt the gate holds, and says how many.                               *)
Drop ==
  /\ ~crashed
  /\ gate # <<>>
  /\ gate' = <<>>
  /\ left' = left \cup Range(gate)
  /\ record' = IF Design = "current" \/ Mutant = "keep_on_drop" THEN record ELSE Withdraw(Range(gate))
  /\ UNCHANGED <<refused, next, queue, busy, lines, delivered, composer, restored, sent, sentNow, crashed, crashes>>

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
  /\ UNCHANGED <<refused, next, gate, lines, composer, restored, sent, sentNow, left, crashed, crashes>>

TurnEnds ==
  /\ ~crashed
  /\ busy
  /\ busy' = FALSE
  /\ UNCHANGED <<refused, next, gate, queue, record, lines, delivered, composer, restored, sent, sentNow, left, crashed, crashes>>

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
  /\ UNCHANGED <<refused, next, record, lines, delivered, restored, sent, left>>

(* The open records, in log order. Ids grow with each Enter, and each     *)
(* prompt has its line written at its Enter or its admission, so id order  *)
(* is log order for the prompts of one design.                            *)
OpenRecords ==
  LET open == {p \in Prompts : record[p] = "open"}
      Ordered[S \in SUBSET Prompts] ==
        IF S = {} THEN <<>>
        ELSE LET m == CHOOSE x \in S : \A y \in S : x <= y
             IN <<m>> \o Ordered[S \ {m}]
  IN Ordered[open]

(* The next launch gives each open record back in the composer, withdraws *)
(* it, and sends nothing. The planted bug sends them itself.               *)
Resume ==
  /\ crashed
  /\ crashed' = FALSE
  /\ LET back == OpenRecords IN
     /\ restored' = [p \in Prompts |-> IF p \in Range(back) THEN restored[p] + 1 ELSE restored[p]]
     /\ record' = Withdraw(Range(back))
     /\ IF Mutant = "auto_send_restored"
          THEN /\ gate' = back
               /\ UNCHANGED composer
          ELSE /\ composer' = back
               /\ UNCHANGED gate
  /\ UNCHANGED <<refused, next, queue, busy, lines, delivered, sent, sentNow, left, crashes>>

Next ==
  \/ Enter
  \/ SendComposer
  \/ Queue
  \/ QueueRefuses
  \/ Cancel
  \/ PendingRefused
  \/ Drop
  \/ Deliver
  \/ TurnEnds
  \/ Crash
  \/ Resume

Spec == Init /\ [][Next]_vars

(* -------------------------------- Rules --------------------------------- *)

KeptAcrossCrash ==
  crashed =>
    \A p \in sent \ (left \cup CannotHold) : delivered[p] > 0 \/ record[p] = "open" \/ restored[p] > 0

OneRecord == \A p \in Prompts : lines[p] <= 1

DeliveredOnce ==
  \A p \in Prompts :
    /\ delivered[p] <= 1
    /\ delivered[p] > 0 => p \notin Range(composer) /\ restored[p] = 0

LeftNeverRestored == \A p \in left : p \notin Range(composer) /\ restored[p] = 0

RestoredOnce == \A p \in Prompts : restored[p] <= 1

RestoredInOrder == \A i, j \in DOMAIN composer : i < j => composer[i] < composer[j]

NoAutoSend == Range(gate) \cup Range(queue) \subseteq sentNow

\* A prompt whose record could not be written never leaves the composer.
RefusedNeverSent == refused \cap sent = {}

\* A prompt the log cannot hold is sent without a record, never kept back.
CannotHoldNeverRefused == refused \cap CannotHold = {}
=============================================================================
