------------------------------ MODULE GiveBack ------------------------------
(***************************************************************************)
(* A prompt fx gives back to the person after the model answered nothing:  *)
(* Esc on a refused or unavailable model's wait, a provider refusal, or a  *)
(* model switch that drops the request. One instruction moves between the *)
(* conversation and the person, and must have one owner at a time.       *)
(* A prompt that cannot go back whole, such as one with images, is not     *)
(* modeled: its turn keeps it and the composer gets a copy of its text, as *)
(* the "today" mutant does (`src/core/agent/runtime/orchestrator.zig`      *)
(* `PromptReturn.copyBack`).                                               *)
(*                                                                         *)
(* The design (`src/core/session/session_adapter.zig` `giveBackOpenTurn`,  *)
(* `src/core/app/app_session_runtime.zig` `holdInput` and                  *)
(* `withdrawHeldInputs`, `src/core/session/draft_saver.zig` `HeldInputs`): *)
(*   - `GiveBack`: one log write drops the open turn and keeps the prompt  *)
(*     as an unsent input with an id of its own, so the next request has  *)
(*     no copy of it and no note of a stopped turn.                        *)
(*   - `ToBox`: the app puts the prompt in the composer, after any draft,  *)
(*     and holds the id.                                                   *)
(*   - `DraftWrite`: the draft file keeps the composer's text and names    *)
(*     the held ids (`src/core/session/draft_file.zig` `Draft.inputs`).    *)
(*   - `Withdraw`: once a write that names them landed, the log withdraws *)
(*     the held ids.                                                       *)
(*   - `Crash`: a kill -9 and the next open of the session: the draft      *)
(*     comes back, and the log restores each unsent input the draft does  *)
(*     not name, which the app holds again; it withdraws those the draft  *)
(*     names.                                                              *)
(*                                                                         *)
(* Mutant:                                                                 *)
(*   - "today": fx before the change: the turn stays in the conversation  *)
(*     as an interrupted turn, and its prompt also goes to the composer.   *)
(*   - "withdraw_early": the log withdraws the input as the prompt reaches *)
(*     the composer, before the draft file holds it.                       *)
(*   - "draft_unnamed": the draft file keeps the text but names no input.  *)
(*   - "two_writes": the turn is dropped in one write and the unsent input *)
(*     recorded in a second one.                                           *)
(*                                                                         *)
(* SendSettles: whether the draft write that follows a send, and the       *)
(* withdrawal it brings, land before anything else happens. fx writes it   *)
(* at its next loop pass, so only a crash in that pass, or a write that    *)
(* fails, comes between. With FALSE, such a crash can bring the sent text  *)
(* back into the composer, from the draft as for any draft or from the     *)
(* log: a known gap, which a send that withdraws the held inputs in its    *)
(* own write, and a draft that the send clears, would close.               *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    MaxRejects,   \* how many times the instruction can be given back
    MaxCrashes,   \* how many crashes, each followed by a reopen
    Mutant,       \* "none" | "today" | "withdraw_early" | "draft_unnamed" | "two_writes"
    SendSettles   \* BOOLEAN

ASSUME MaxRejects \in Nat /\ MaxRejects >= 1
ASSUME MaxCrashes \in Nat
ASSUME Mutant \in {"none", "today", "withdraw_early", "draft_unnamed", "two_writes"}
ASSUME SendSettles \in BOOLEAN

Ids == 1..MaxRejects

VARIABLES
    turn,         \* "none" | "open" | "done": the turn that sent the instruction
    history,      \* copies of it in the conversation the model receives
    unsent,       \* ids the session log keeps as unsent inputs
    held,         \* ids the app holds until the draft names them (memory)
    named,        \* ids the draft file names
    box,          \* copies of it in the composer (memory)
    draftText,    \* copies of it in the draft file's text
    event,        \* id of a given-back prompt that waits for the app, or 0 (memory)
    pending,      \* "two_writes": id whose record waits for its second write, or 0 (memory)
    lastRequest,  \* copies of it in the last model request
    rejects,
    crashes,
    cleared,      \* the person cleared it from the composer
    clearSynced,  \* a draft write landed after that clear
    resurrected,  \* a reopen brought it back after such a write
    reopened      \* no send since the last reopen

vars == <<turn, history, unsent, held, named, box, draftText, event, pending,
          lastRequest, rejects, crashes, cleared, clearSynced, resurrected, reopened>>

TypeOK ==
    /\ turn \in {"none", "open", "done"}
    /\ history \in Nat
    /\ unsent \subseteq Ids /\ held \subseteq Ids /\ named \subseteq Ids
    /\ box \in Nat /\ draftText \in Nat
    /\ event \in 0..MaxRejects /\ pending \in 0..MaxRejects
    /\ lastRequest \in Nat
    /\ rejects \in 0..MaxRejects /\ crashes \in 0..MaxCrashes
    /\ cleared \in BOOLEAN /\ clearSynced \in BOOLEAN
    /\ resurrected \in BOOLEAN /\ reopened \in BOOLEAN

\* The person typed the prompt and sent it: its turn is open.
Init ==
    /\ turn = "open"
    /\ history = 0
    /\ unsent = {} /\ held = {} /\ named = {}
    /\ box = 0 /\ draftText = 0
    /\ event = 0 /\ pending = 0
    /\ lastRequest = 1
    /\ rejects = 0 /\ crashes = 0
    /\ cleared = FALSE /\ clearSynced = FALSE
    /\ resurrected = FALSE /\ reopened = FALSE

\* The model answers: the instruction is in the conversation for good.
Answer ==
    /\ turn = "open"
    /\ turn' = "done"
    /\ history' = history + 1
    /\ UNCHANGED <<unsent, held, named, box, draftText, event, pending, lastRequest,
                   rejects, crashes, cleared, clearSynced, resurrected, reopened>>

\* The model answered nothing, and fx gives the prompt back.
GiveBack ==
    /\ turn = "open"
    /\ rejects < MaxRejects
    /\ LET id == rejects + 1 IN
       /\ rejects' = id
       /\ turn' = "none"
       /\ CASE Mutant = "today" ->
                 /\ history' = history + 1
                 /\ event' = id
                 /\ UNCHANGED <<unsent, pending>>
            [] Mutant = "two_writes" ->
                 /\ pending' = id
                 /\ UNCHANGED <<history, unsent, event>>
            [] OTHER ->
                 /\ unsent' = unsent \cup {id}
                 /\ event' = id
                 /\ UNCHANGED <<history, pending>>
    /\ UNCHANGED <<held, named, box, draftText, lastRequest, crashes, cleared,
                   clearSynced, resurrected, reopened>>

\* "two_writes": the second write records the unsent input.
GiveBackRecord ==
    /\ pending > 0
    /\ unsent' = unsent \cup {pending}
    /\ event' = pending
    /\ pending' = 0
    /\ UNCHANGED <<turn, history, held, named, box, draftText, lastRequest, rejects,
                   crashes, cleared, clearSynced, resurrected, reopened>>

\* The app puts the prompt in the composer and holds its id.
ToBox ==
    /\ event > 0
    /\ box' = box + 1
    /\ event' = 0
    /\ IF Mutant = "withdraw_early"
         THEN /\ unsent' = unsent \ {event}
              /\ UNCHANGED held
         ELSE /\ held' = IF event \in unsent THEN held \cup {event} ELSE held
              /\ UNCHANGED unsent
    /\ UNCHANGED <<turn, history, named, draftText, pending, lastRequest, rejects,
                   crashes, cleared, clearSynced, resurrected, reopened>>

DraftWrite ==
    /\ draftText' = box
    /\ named' = IF Mutant = "draft_unnamed" THEN {} ELSE held
    /\ clearSynced' = (clearSynced \/ cleared)
    /\ UNCHANGED <<turn, history, unsent, held, box, event, pending, lastRequest,
                   rejects, crashes, cleared, resurrected, reopened>>

Withdraw ==
    /\ held \cap named # {}
    /\ unsent' = unsent \ (held \cap named)
    /\ held' = held \ named
    /\ UNCHANGED <<turn, history, named, box, draftText, event, pending, lastRequest,
                   rejects, crashes, cleared, clearSynced, resurrected, reopened>>

\* The person removes the prompt from the composer.
Clear ==
    /\ box > 0
    /\ box' = 0
    /\ cleared' = TRUE
    /\ clearSynced' = FALSE
    /\ UNCHANGED <<turn, history, unsent, held, named, draftText, event, pending,
                   lastRequest, rejects, crashes, resurrected, reopened>>

\* The person sends the composer, as it is or edited: one request.
Send ==
    /\ box > 0
    /\ turn # "open"
    /\ turn' = "open"
    /\ lastRequest' = history + box
    /\ box' = 0
    /\ reopened' = FALSE
    /\ IF SendSettles
         THEN /\ draftText' = 0
              /\ named' = IF Mutant = "draft_unnamed" THEN {} ELSE held
              /\ unsent' = IF Mutant = "draft_unnamed" THEN unsent ELSE unsent \ held
              /\ held' = IF Mutant = "draft_unnamed" THEN held ELSE {}
              /\ clearSynced' = (clearSynced \/ cleared)
         ELSE UNCHANGED <<draftText, named, unsent, held, clearSynced>>
    /\ UNCHANGED <<history, event, pending, rejects, crashes, cleared, resurrected>>

\* A kill -9, then the next open of the session in an empty composer. A
\* turn the crash stopped stays as an interrupted turn, as before.
Crash ==
    /\ crashes < MaxCrashes
    /\ LET restored == unsent \ named
           shown == draftText + Cardinality(restored)
       IN
       /\ crashes' = crashes + 1
       /\ history' = IF turn = "open" THEN history + 1 ELSE history
       /\ turn' = IF turn = "open" THEN "none" ELSE turn
       /\ event' = 0
       /\ pending' = 0
       /\ box' = shown
       /\ IF Mutant = "withdraw_early"
            THEN /\ unsent' = {}
                 /\ held' = {}
            ELSE /\ unsent' = restored
                 /\ held' = restored
       /\ resurrected' = (resurrected \/ (cleared /\ clearSynced /\ shown > 0))
       \* A clear the crash came before the draft took is lost with the
       \* composer, as for any draft: the prompt is the person's again.
       /\ cleared' = (cleared /\ shown = 0)
       /\ clearSynced' = (clearSynced /\ shown = 0)
       /\ reopened' = TRUE
    /\ UNCHANGED <<named, draftText, lastRequest, rejects>>

Next ==
    \/ Answer \/ GiveBack \/ GiveBackRecord \/ ToBox \/ DraftWrite \/ Withdraw
    \/ Clear \/ Send \/ Crash

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Properties *)

\* No model request carries the instruction twice: not a kept copy of the
\* given-back turn beside the one the person sends, nor two copies the
\* composer showed.
NoDoubleInstruction == lastRequest <= 1

\* The instruction is never lost before the person sends or clears it: it is
\* in the conversation, the composer, a pending event, the log, or the draft.
NoLoss ==
    \/ cleared
    \/ turn \in {"open", "done"}
    \/ history >= 1
    \/ box >= 1
    \/ event > 0
    \/ pending > 0
    \/ unsent # {}
    \/ draftText >= 1

\* A reopen shows the given-back prompt at most once.
OnceAfterReopen == box <= 1

\* A prompt the person cleared, once a draft write after the clear landed,
\* never comes back at a reopen.
NotResurrected == ~resurrected

\* A reopen sends nothing: the next turn opens only at the person's send.
NoAutoSend == reopened => turn # "open"

=============================================================================
