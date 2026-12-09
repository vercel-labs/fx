---------------------------- MODULE CatalogUpdate ----------------------------
(***************************************************************************)
(* A chat opens while the model catalog's first load, started at          *)
(* `initialize`, may still run (src/acp/catalog_update.zig). While         *)
(* `initialize` leaves the launch credential to its Keychain read, the     *)
(* load starts once that read ends (src/acp/server.zig                     *)
(* adoptStartupCredential), and the read counts as part of the load: a    *)
(* reply waits for neither, and a prompt waits for both. The client        *)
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
(*               holds at once. While the load it waits for is not taken,  *)
(*               ended or not, the reader waits for the input and for the  *)
(*               load together (a wake pipe the load writes), takes the    *)
(*               load once it ends while no prompt runs, and sends one     *)
(*               `config_option_update` when it changes what the client    *)
(*               got. A prompt sent before that waits for the load first.  *)
(*               Its `session/cancel` or EOF ends the wait, and then the   *)
(*               prompt is answered cancelled and its turn never starts,   *)
(*               also when the load ends at about the same time.           *)
(*               While subagents work, the prompt skips the wait and its   *)
(*               turn holds the follow-up; the reader then waits for the   *)
(*               turn's end too, which the turn's thread writes to the     *)
(*               same pipe.                                                *)
(*                                                                         *)
(* Mutants of "update":                                                    *)
(*   "load-thread-sends"   - the load's thread sends the update when it    *)
(*                           lands, beside the reader.                     *)
(*   "unchanged"           - the update goes out though nothing changed.   *)
(*   "send-on-failure"     - a failed load sends the options again.        *)
(*   "no-wake"             - the reader waits for input only.              *)
(*   "lost-wake"           - the reader chooses its wait from whether the  *)
(*                           load still runs, after its take found it      *)
(*                           running (fx before it): a load that ends in   *)
(*                           between leaves it waiting for input only.     *)
(*   "adopt-during-prompt" - the reader takes the load while a prompt's    *)
(*                           turn reads the catalog.                       *)
(*   "cancel-ignored"      - a `session/cancel` does not end the prompt's  *)
(*                           wait for the load (`input_watch` before it).  *)
(*   "no-wake-after-turn"  - the turn's end does not wake the reader, so   *)
(*                           the update waits for the next line.           *)
(*   "turn-after-wait-ended" - a prompt whose wait a cancel or EOF ended   *)
(*                           starts its turn anyway (fx before it), which  *)
(*                           can reach the model before the reader reads   *)
(*                           the cancel.                                   *)
(*   "cancel-after-load-missed" - a cancel or EOF the watch read           *)
(*                           starts the turn anyway when the load ended    *)
(*                           at about the same time (fx before it): the    *)
(*                           wait checked the cancel flag only while the   *)
(*                           load ran.                                     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Design,   \* "current" | "update"
          Mutant    \* "none" | "load-thread-sends" | "unchanged"
                    \* | "send-on-failure" | "no-wake" | "adopt-during-prompt"
                    \* | "cancel-ignored" | "no-wake-after-turn"
                    \* | "turn-after-wait-ended" | "cancel-after-load-missed"
                    \* | "lost-wake"

VARIABLES pipe,      \* lines the client sent that fx has not read
          sentKinds, \* the kinds of every line the client sent, in order
          load,      \* "running" | "ok" | "failed"
          held,      \* what the reader took into the server's catalog
          followUp,  \* a setup reply waits for the load
          prompt,    \* "none" | "waiting" (for the load, on the reader) |
                     \* "running" | "done" | "cancelled" (answered, no
                     \* turn) | "running_after_wait_ended"
          rphase,    \* "reading" | "exited"
          log,       \* what fx wrote: replies and updates, in order
          shown,     \* the options the client last got
          tookDuringPrompt,
          subagentsBusy, \* subagents work, so the prompt does not refresh
                         \* the catalog (`mayRefreshCatalog`)
          waitsFor  \* "none" (the reader is at the top of its loop) |
                    \* "input" | "both" (input and the wake pipe): the
                    \* wait the reader chose after its take found nothing
                    \* (`catalog_update.waitForInputOrLoad`)

vars == <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor>>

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
    /\ prompt \in {"none", "waiting", "running", "done", "cancelled", "running_after_wait_ended"}
    /\ rphase \in {"reading", "exited"}
    /\ \A i \in 1..Len(log) : log[i].kind \in {"reply", "update"} /\ log[i].options \in Options /\ log[i].before \in Options
    /\ shown \in Options
    /\ tookDuringPrompt \in BOOLEAN
    /\ subagentsBusy \in BOOLEAN
    /\ waitsFor \in {"none", "input", "both"}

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
    /\ subagentsBusy \in BOOLEAN
    /\ waitsFor = "none"

Sent(k) == \E i \in 1..Len(sentKinds) : sentKinds[i] = k
TurnRuns == prompt \in {"running", "running_after_wait_ended"}
\* The reader is not inside a prompt's wait for the load.
ReaderFree == rphase = "reading" /\ prompt /= "waiting"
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
    /\ UNCHANGED <<load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor>>

LoadEnds(result) ==
    /\ load = "running"
    /\ load' = result
    /\ IF Mutant = "load-thread-sends" /\ result = "ok"
       THEN Write("update", "full")
       ELSE UNCHANGED <<log, shown>>
    /\ UNCHANGED <<pipe, sentKinds, held, followUp, prompt, rphase, tookDuringPrompt, subagentsBusy, waitsFor>>

-----------------------------------------------------------------------------
(* The reader's thread. *)

\* Takes the ended load and sends the update when it changes what the
\* client got (`sendLanded`).
TakeLoad ==
    /\ held' = load
    /\ tookDuringPrompt' = (tookDuringPrompt \/ TurnRuns)
    /\ IF /\ Mutant /= "load-thread-sends"
          /\ \/ load = "ok" /\ (OptionsOf(load) /= shown \/ Mutant = "unchanged")
             \/ load = "failed" /\ Mutant = "send-on-failure"
       THEN Write("update", OptionsOf(load))
       ELSE UNCHANGED <<log, shown>>

HandleSetup ==
    /\ ReaderFree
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
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, prompt, rphase, tookDuringPrompt, subagentsBusy>>

\* The load a follow-up waits for ended. The reader takes it at the top of
\* its loop (`sendLanded`), or wakes for it while it waits for input and the
\* wake pipe; while it waits for input only, as with "no-wake" or after
\* "lost-wake", only a line wakes it.
HandleLanded ==
    /\ Design = "update"
    /\ ReaderFree
    /\ followUp
    /\ load /= "running"
    /\ ~TurnRuns \/ Mutant = "adopt-during-prompt"
    /\ Mutant /= "no-wake" \/ pipe /= <<>>
    /\ Mutant /= "no-wake-after-turn" \/ prompt /= "done" \/ pipe /= <<>>
    /\ waitsFor /= "input" \/ pipe /= <<>>
    /\ TakeLoad
    /\ followUp' = FALSE
    /\ waitsFor' = "none"
    /\ UNCHANGED <<pipe, sentKinds, load, prompt, rphase, subagentsBusy>>

\* After its take found nothing to take, the reader chooses its wait. It
\* waits for the wake pipe too while a follow-up waits for a load it has not
\* taken, ended or not: the load writes its wake after it ended, and the
\* reader takes an ended one before it waits (`catalog_update.waitPlan`).
\* With "lost-wake" it chooses from whether the load still runs, which can
\* have ended since its take.
ChooseWait ==
    /\ Design = "update"
    /\ ReaderFree
    /\ waitsFor = "none"
    /\ waitsFor' = IF followUp /\ (Mutant /= "lost-wake" \/ load = "running" \/ TurnRuns)
                   THEN "both"
                   ELSE "input"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy>>

\* `beforePrompt`: a prompt sent while a follow-up waits takes the load
\* first. While the load runs, the reader waits in the prompt (`waiting`),
\* and the watch (`input_watch`) reads the input. While subagents work the
\* refresh is skipped, so the turn starts and holds the follow-up.
WaitEnds == EofSent \/ (Sent("cancel") /\ Mutant /= "cancel-ignored")

HandlePrompt ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "prompt"
    /\ pipe' = Tail(pipe)
    /\ IF Design = "update" /\ followUp /\ ~subagentsBusy
       THEN IF load /= "running"
            THEN /\ TakeLoad
                 /\ followUp' = FALSE
                 /\ prompt' = "running"
            ELSE /\ prompt' = "waiting"
                 /\ UNCHANGED <<held, log, shown, followUp, tookDuringPrompt>>
       ELSE /\ prompt' = "running"
            /\ UNCHANGED <<held, log, shown, followUp, tookDuringPrompt>>
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, rphase, subagentsBusy>>

\* The prompt's wait ends: the load ended, or the watch read the prompt's
\* `session/cancel` or EOF. A cancel or EOF the watch read ends the prompt
\* cancelled with no turn, also when the load ended at about the same time
\* (`refreshModelCatalog` checks the watch's flag after the wait). A load
\* that ended was taken, so its update goes out (`sendLanded`); one that
\* runs keeps the follow-up waiting.
PromptWaitEnds ==
    /\ prompt = "waiting"
    /\ load /= "running" \/ WaitEnds
    /\ IF WaitEnds
       THEN /\ prompt' = IF \/ Mutant = "turn-after-wait-ended"
                            \/ Mutant = "cancel-after-load-missed" /\ load /= "running"
                         THEN "running_after_wait_ended"
                         ELSE "cancelled"
            /\ IF load /= "running"
               THEN TakeLoad /\ followUp' = FALSE
               ELSE UNCHANGED <<held, log, shown, followUp, tookDuringPrompt>>
       ELSE /\ TakeLoad
            /\ followUp' = FALSE
            /\ prompt' = "running"
    /\ waitsFor' = "none"
    /\ UNCHANGED <<pipe, sentKinds, load, rphase, subagentsBusy>>

\* The reader reads the `session/cancel`; a running turn ends cancelled.
ReadCancel ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "cancel"
    /\ pipe' = Tail(pipe)
    /\ prompt' = IF TurnRuns THEN "done" ELSE prompt
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy>>

\* The prompt's own thread.
PromptEnds ==
    /\ TurnRuns
    /\ prompt' = "done"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor>>

\* The reader reads EOF, and fx ends.
ReadEof ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "eof"
    /\ pipe' = Tail(pipe)
    /\ rphase' = "exited"
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, log, shown, tookDuringPrompt, subagentsBusy>>

Done ==
    /\ rphase = "exited"
    /\ UNCHANGED vars

Next ==
    \/ \E k \in Kinds : Send(k)
    \/ LoadEnds("ok")
    \/ LoadEnds("failed")
    \/ HandleSetup
    \/ HandleLanded
    \/ ChooseWait
    \/ HandlePrompt
    \/ PromptWaitEnds
    \/ PromptEnds
    \/ ReadCancel
    \/ ReadEof
    \/ Done

\* fx's threads are fair; the client and the load are not.
FairSpec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(HandleSetup)
    /\ WF_vars(HandleLanded)
    /\ WF_vars(ChooseWait)
    /\ WF_vars(HandlePrompt)
    /\ WF_vars(PromptWaitEnds)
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
CancelEndsPrompt == Sent("cancel") ~> (prompt \in {"done", "cancelled"} \/ rphase = "exited")

\* A prompt whose wait for the load a cancel or EOF ended never starts its
\* turn, so it sends no model request after the cancel.
NoTurnAfterWaitEnded == prompt /= "running_after_wait_ended"

\* EOF ends fx, though the load never ends.
EofEndsFx == EofSent ~> (rphase = "exited")

=============================================================================
