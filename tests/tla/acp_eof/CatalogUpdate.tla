---------------------------- MODULE CatalogUpdate ----------------------------
(***************************************************************************)
(* A chat opens while the model catalog's first load, started at          *)
(* `initialize`, may still run (src/acp/catalog_update.zig). The client    *)
(* sends a setup request (`session/new`, `session/load` or               *)
(* `session/resume`), may send a prompt, may cancel it with              *)
(* `session/cancel`, and may close its input. The load may end with the    *)
(* catalog, fail, or never end.                                           *)
(*                                                                         *)
(* Designs:                                                                *)
(*   "current" - fx before `catalog_update`, and fx today for a client     *)
(*               that does not list `configOptionUpdates`: the setup reply *)
(*               waits for the load, which only EOF cuts short             *)
(*               (`input_watch`).                                          *)
(*   "update"  - fx for a client that lists `configOptionUpdates`         *)
(*               (`clientCapabilities._meta.fx`). The reply lists what fx  *)
(*               holds at once. When the load was still running, the      *)
(*               reader waits for the input and for the                    *)
(*               load together (a wake pipe the load writes), takes the    *)
(*               load once it ends while no prompt runs, and sends one     *)
(*               `config_option_update` when it changes what the client    *)
(*               got. A prompt sent before that waits for the load first,  *)
(*               unless its `session/cancel` or EOF ends the wait. While a *)
(*               turn holds the follow-up, the reader waits for the turn's *)
(*               end too, which the turn's thread writes to the same pipe. *)
(*                                                                         *)
(* Mutants of "update":                                                    *)
(*   "load-thread-sends"   - the load's thread sends the update when it    *)
(*                           lands, beside the reader.                     *)
(*   "unchanged"           - the update goes out though nothing changed.   *)
(*   "send-on-failure"     - a failed load sends the options again.        *)
(*   "no-wake"             - the reader waits for input only.              *)
(*   "adopt-during-prompt" - the reader takes the load while a prompt's    *)
(*                           turn reads the catalog.                       *)
(*   "cancel-ignored"      - a `session/cancel` does not end the prompt's  *)
(*                           wait for the load (`input_watch` before it).  *)
(*   "no-wake-after-turn"  - the turn's end does not wake the reader, so   *)
(*                           the update waits for the next line.           *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Design,   \* "current" | "update"
          Mutant    \* "none" | "load-thread-sends" | "unchanged"
                    \* | "send-on-failure" | "no-wake" | "adopt-during-prompt"
                    \* | "cancel-ignored" | "no-wake-after-turn"

VARIABLES pipe,      \* lines the client sent that fx has not read
          sentKinds, \* the kinds of every line the client sent, in order
          load,      \* "running" | "ok" | "failed"
          held,      \* what the reader took into the server's catalog
          followUp,  \* a setup reply waits for the load
          prompt,    \* "none" | "running" | "done"
          rphase,    \* "reading" | "exited"
          log,       \* what fx wrote: replies and updates, in order
          shown,     \* the options the client last got
          tookDuringPrompt

vars == <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt>>

Kinds == {"setup", "prompt", "cancel", "eof"}
Options == {"none", "current", "full"}

\* What the reply or update lists: the catalog once fx holds it, else the
\* session's own model.
OptionsOf(catalog) == IF catalog = "ok" THEN "full" ELSE "current"

TypeOK ==
    /\ pipe \in Seq(Kinds)
    /\ sentKinds \in Seq(Kinds)
    /\ load \in {"running", "ok", "failed"}
    /\ held \in {"none", "ok", "failed"}
    /\ followUp \in BOOLEAN
    /\ prompt \in {"none", "running", "done"}
    /\ rphase \in {"reading", "exited"}
    /\ \A i \in 1..Len(log) : log[i].kind \in {"reply", "update"} /\ log[i].options \in Options /\ log[i].before \in Options
    /\ shown \in Options
    /\ tookDuringPrompt \in BOOLEAN

Init ==
    /\ pipe = <<>>
    /\ sentKinds = <<>>
    /\ load = "running"
    /\ held = "none"
    /\ followUp = FALSE
    /\ prompt = "none"
    /\ rphase = "reading"
    /\ log = <<>>
    /\ shown = "none"
    /\ tookDuringPrompt = FALSE

Sent(k) == \E i \in 1..Len(sentKinds) : sentKinds[i] = k
EofSent == Sent("eof")

Write(kind, options) ==
    /\ log' = Append(log, [kind |-> kind, options |-> options, before |-> shown])
    /\ shown' = options

-----------------------------------------------------------------------------
(* The client and the load. Neither is fair. *)

Send(k) ==
    /\ ~EofSent
    /\ IF k = "setup" THEN sentKinds = <<>>
       ELSE IF k = "prompt" THEN Sent("setup") /\ ~Sent("prompt")
       ELSE IF k = "cancel" THEN Sent("prompt") /\ ~Sent("cancel")
       ELSE Sent("setup")
    /\ pipe' = Append(pipe, k)
    /\ sentKinds' = Append(sentKinds, k)
    /\ UNCHANGED <<load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt>>

LoadEnds(result) ==
    /\ load = "running"
    /\ load' = result
    /\ IF Mutant = "load-thread-sends" /\ result = "ok"
       THEN Write("update", "full")
       ELSE UNCHANGED <<log, shown>>
    /\ UNCHANGED <<pipe, sentKinds, held, followUp, prompt, rphase, tookDuringPrompt>>

-----------------------------------------------------------------------------
(* The reader's thread. *)

\* Takes the ended load and sends the update when it changes what the
\* client got (`sendLanded`).
TakeLoad ==
    /\ held' = load
    /\ tookDuringPrompt' = (tookDuringPrompt \/ prompt = "running")
    /\ IF /\ Mutant /= "load-thread-sends"
          /\ \/ load = "ok" /\ (OptionsOf(load) /= shown \/ Mutant = "unchanged")
             \/ load = "failed" /\ Mutant = "send-on-failure"
       THEN Write("update", OptionsOf(load))
       ELSE UNCHANGED <<log, shown>>

HandleSetup ==
    /\ rphase = "reading"
    /\ pipe /= <<>> /\ Head(pipe) = "setup"
    /\ pipe' = Tail(pipe)
    /\ IF Design = "current"
       \* The reply waits for the load; EOF ends the wait (`input_watch`).
       THEN /\ load /= "running" \/ EofSent
            /\ held' = IF load /= "running" THEN load ELSE held
            /\ Write("reply", OptionsOf(load))
            /\ followUp' = FALSE
       \* `takeLanded`, the reply, then `afterSetupReply`.
       ELSE /\ held' = IF load /= "running" THEN load ELSE held
            /\ Write("reply", OptionsOf(held'))
            /\ followUp' = (load = "running" \/ Mutant = "unchanged")
    /\ UNCHANGED <<sentKinds, load, prompt, rphase, tookDuringPrompt>>

\* The load a follow-up waits for ended. The reader wakes for it while it
\* waits for input, or, with "no-wake", only when a line arrives.
HandleLanded ==
    /\ Design = "update"
    /\ rphase = "reading"
    /\ followUp
    /\ load /= "running"
    /\ prompt /= "running" \/ Mutant = "adopt-during-prompt"
    /\ Mutant /= "no-wake" \/ pipe /= <<>>
    /\ Mutant /= "no-wake-after-turn" \/ prompt /= "done" \/ pipe /= <<>>
    /\ TakeLoad
    /\ followUp' = FALSE
    /\ UNCHANGED <<pipe, sentKinds, load, prompt, rphase>>

\* `beforePrompt`: a prompt sent while a follow-up waits takes the load
\* first. Its `session/cancel` (`input_watch`) or EOF ends that wait, and
\* the follow-up waits on after the turn.
WaitEnds == EofSent \/ (Sent("cancel") /\ Mutant /= "cancel-ignored")

HandlePrompt ==
    /\ rphase = "reading"
    /\ pipe /= <<>> /\ Head(pipe) = "prompt"
    /\ pipe' = Tail(pipe)
    /\ prompt' = "running"
    /\ IF Design = "update" /\ followUp
       THEN \/ /\ load /= "running"
               /\ TakeLoad
               /\ followUp' = FALSE
            \/ /\ load = "running" /\ WaitEnds
               /\ UNCHANGED <<held, log, shown, followUp, tookDuringPrompt>>
       ELSE UNCHANGED <<held, log, shown, followUp, tookDuringPrompt>>
    /\ UNCHANGED <<sentKinds, load, rphase>>

\* The reader reads the `session/cancel`; a running turn ends cancelled.
ReadCancel ==
    /\ rphase = "reading"
    /\ pipe /= <<>> /\ Head(pipe) = "cancel"
    /\ pipe' = Tail(pipe)
    /\ prompt' = IF prompt = "running" THEN "done" ELSE prompt
    /\ UNCHANGED <<sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt>>

\* The prompt's own thread.
PromptEnds ==
    /\ prompt = "running"
    /\ prompt' = "done"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt>>

\* The reader reads EOF, and fx ends.
ReadEof ==
    /\ rphase = "reading"
    /\ pipe /= <<>> /\ Head(pipe) = "eof"
    /\ pipe' = Tail(pipe)
    /\ rphase' = "exited"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, log, shown, tookDuringPrompt>>

Done ==
    /\ rphase = "exited"
    /\ UNCHANGED vars

Next ==
    \/ \E k \in Kinds : Send(k)
    \/ LoadEnds("ok")
    \/ LoadEnds("failed")
    \/ HandleSetup
    \/ HandleLanded
    \/ HandlePrompt
    \/ PromptEnds
    \/ ReadCancel
    \/ ReadEof
    \/ Done

\* fx's threads are fair; the client and the load are not.
FairSpec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(HandleSetup)
    /\ WF_vars(HandleLanded)
    /\ WF_vars(HandlePrompt)
    /\ WF_vars(PromptEnds)
    /\ WF_vars(ReadCancel)
    /\ WF_vars(ReadEof)

-----------------------------------------------------------------------------
(* Invariants & Properties *)

\* The setup reply replaces the client's options, so an update before it
\* would be lost.
UpdateAfterReply ==
    \A i \in 1..Len(log) :
        log[i].kind = "update" => \E j \in 1..(i - 1) : log[j].kind = "reply"

\* An update always changes what the client last got.
UpdateChanges ==
    \A i \in 1..Len(log) : log[i].kind = "update" => log[i].options /= log[i].before

\* A load that failed sends nothing: the options stay as answered.
NoUpdateOnFailure ==
    load = "failed" => \A i \in 1..Len(log) : log[i].kind /= "update"

\* The reader never changes the catalog a running turn reads.
CatalogStillDuringPrompt == ~tookDuringPrompt

\* The setup reply goes out though the load never ends.
ReplyNeverWaits == Sent("setup") ~> (\E i \in 1..Len(log) : log[i].kind = "reply")

\* Once the load landed with the catalog, the client gets it, with no more
\* input, unless it closed its input first.
CatalogReachesClient ==
    (load = "ok" /\ shown /= "none" /\ ~EofSent) ~> (shown = "full" \/ EofSent)

\* A `session/cancel` of the prompt ends its turn, though the load never
\* ends.
CancelEndsPrompt == Sent("cancel") ~> (prompt = "done" \/ rphase = "exited")

\* EOF ends fx, though the load never ends.
EofEndsFx == EofSent ~> (rphase = "exited")

=============================================================================
