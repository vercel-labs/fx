---------------------------- MODULE CatalogUpdate ----------------------------
(***************************************************************************)
(* A chat opens while the model catalog's first load, started at          *)
(* `initialize`, may still run (src/acp/catalog_update.zig). While         *)
(* `initialize` leaves the launch credential to its Keychain read, the     *)
(* load starts once that read ends (src/acp/server.zig                     *)
(* adoptStartupCredential), and the read counts as part of the load: a    *)
(* reply waits for neither, and a prompt waits for both. When              *)
(* `initialize` found no sign-in, the load starts with the first one, in   *)
(* `authenticate` or in the setup request before its reply                 *)
(* (src/acp/server.zig adoptFirstSignIn), so it runs at setup, as here.    *)
(* The client sends a setup request (`session/new`, `session/load` or    *)
(* `session/resume`), may send a prompt, may cancel it with              *)
(* `session/cancel`, and may close its input. The load may end with the    *)
(* catalog, fail, or never end. While the prompt runs, the client may also *)
(* change the session's mode (`session/set_config_option`), whose reply    *)
(* the reader writes from the catalog, and a turn whose catalog the reader *)
(* never took loads it on its own thread and adopts it. The reply reads    *)
(* the catalog under the lock the adoption takes                           *)
(* (`CapabilityResolver.lockAdoption`).                                    *)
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
(*   "unlocked-mode-reply" - the mode reply reads the catalog without the  *)
(*                           adoption lock (fx #5871), so it can read while *)
(*                           the turn's thread replaces it.                *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Design,   \* "current" | "update"
          Mutant    \* "none" | "load-thread-sends" | "unchanged"
                    \* | "send-on-failure" | "no-wake" | "adopt-during-prompt"
                    \* | "cancel-ignored" | "no-wake-after-turn"
                    \* | "turn-after-wait-ended" | "cancel-after-load-missed"
                    \* | "unlocked-mode-reply"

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
          adoptLock,     \* "free" | "reader" | "turn": who holds the
                         \* resolver's adoption lock
          readingReply,  \* the reader reads the catalog for a mode reply
          turnAdopting   \* the turn's thread replaces the catalog

vars == <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>
lockVars == <<adoptLock, readingReply, turnAdopting>>

Kinds == {"setup", "prompt", "cancel", "eof", "mode"}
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
    /\ adoptLock \in {"free", "reader", "turn"}
    /\ readingReply \in BOOLEAN
    /\ turnAdopting \in BOOLEAN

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
    /\ adoptLock = "free"
    /\ readingReply = FALSE
    /\ turnAdopting = FALSE

Sent(k) == \E i \in 1..Len(sentKinds) : sentKinds[i] = k
TurnRuns == prompt \in {"running", "running_after_wait_ended"}
\* The reader is not inside a prompt's wait for the load or a mode reply.
ReaderFree == rphase = "reading" /\ prompt /= "waiting" /\ ~readingReply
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
       ELSE IF k = "mode" THEN Sent("prompt") /\ ~Sent("mode")
       ELSE Sent("setup")
    /\ pipe' = Append(pipe, k)
    /\ sentKinds' = Append(sentKinds, k)
    /\ UNCHANGED <<load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

LoadEnds(result) ==
    /\ load = "running"
    /\ load' = result
    /\ IF Mutant = "load-thread-sends" /\ result = "ok"
       THEN Write("update", "full")
       ELSE UNCHANGED <<log, shown>>
    /\ UNCHANGED <<pipe, sentKinds, held, followUp, prompt, rphase, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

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
    /\ UNCHANGED <<sentKinds, load, prompt, rphase, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* The load a follow-up waits for ended. The reader wakes for it while it
\* waits for input, or, with "no-wake", only when a line arrives.
HandleLanded ==
    /\ Design = "update"
    /\ ReaderFree
    /\ followUp
    /\ load /= "running"
    /\ ~TurnRuns \/ Mutant = "adopt-during-prompt"
    /\ Mutant /= "no-wake" \/ pipe /= <<>>
    /\ Mutant /= "no-wake-after-turn" \/ prompt /= "done" \/ pipe /= <<>>
    /\ TakeLoad
    /\ followUp' = FALSE
    /\ UNCHANGED <<pipe, sentKinds, load, prompt, rphase, subagentsBusy, adoptLock, readingReply, turnAdopting>>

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
    /\ UNCHANGED <<sentKinds, load, rphase, subagentsBusy, adoptLock, readingReply, turnAdopting>>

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
    /\ UNCHANGED <<pipe, sentKinds, load, rphase, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* The reader reads the `session/cancel`; a running turn ends cancelled.
ReadCancel ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "cancel"
    /\ pipe' = Tail(pipe)
    /\ prompt' = IF TurnRuns THEN "done" ELSE prompt
    /\ UNCHANGED <<sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* The prompt's own thread.
PromptEnds ==
    /\ TurnRuns
    /\ ~turnAdopting
    /\ prompt' = "done"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* The reader reads EOF, and fx ends.
ReadEof ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "eof"
    /\ pipe' = Tail(pipe)
    /\ rphase' = "exited"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* A mode change (`handleSetConfigOption`). Its reply lists the catalog, read
\* under the adoption lock; while a turn runs, this is the one request the
\* reader answers (`isModeConfigChange`). The read ends in a later step, so
\* the turn's thread can act in between.
ModeReplyBegin ==
    /\ ReaderFree
    /\ pipe /= <<>> /\ Head(pipe) = "mode"
    /\ Mutant = "unlocked-mode-reply" \/ adoptLock = "free"
    /\ pipe' = Tail(pipe)
    /\ readingReply' = TRUE
    /\ adoptLock' = IF Mutant = "unlocked-mode-reply" THEN adoptLock ELSE "reader"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, turnAdopting>>

ModeReplyEnd ==
    /\ readingReply
    /\ readingReply' = FALSE
    /\ adoptLock' = IF adoptLock = "reader" THEN "free" ELSE adoptLock
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, turnAdopting>>

\* A turn whose catalog the reader never took, such as one that started
\* while subagents worked, loads it on its own thread and adopts it under
\* the lock (`CapabilityResolver.adopt`).
TurnAdoptBegin ==
    /\ TurnRuns
    /\ held = "none" /\ load /= "running"
    /\ ~turnAdopting
    /\ adoptLock = "free"
    /\ turnAdopting' = TRUE
    /\ adoptLock' = "turn"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, readingReply>>

TurnAdoptEnd ==
    /\ turnAdopting
    /\ held' = load
    /\ turnAdopting' = FALSE
    /\ adoptLock' = "free"
    /\ UNCHANGED <<pipe, sentKinds, load, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, readingReply>>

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
    \/ PromptWaitEnds
    \/ PromptEnds
    \/ ReadCancel
    \/ ReadEof
    \/ ModeReplyBegin
    \/ ModeReplyEnd
    \/ TurnAdoptBegin
    \/ TurnAdoptEnd
    \/ Done

\* fx's threads are fair; the client and the load are not.
FairSpec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(HandleSetup)
    /\ WF_vars(HandleLanded)
    /\ WF_vars(HandlePrompt)
    /\ WF_vars(PromptWaitEnds)
    /\ WF_vars(PromptEnds)
    /\ WF_vars(ReadCancel)
    /\ WF_vars(ReadEof)
    /\ WF_vars(ModeReplyBegin)
    /\ WF_vars(ModeReplyEnd)
    /\ WF_vars(TurnAdoptEnd)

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

\* A mode reply never reads the catalog while the turn's thread replaces it.
ReplyNeverReadsAdoption == ~(readingReply /\ turnAdopting)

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
