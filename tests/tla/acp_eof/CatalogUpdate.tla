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
(*               same pipe. Subagents can go on after the turn; the        *)
(*               reader takes no load while they work, and their quiet     *)
(*               writes the pipe too.                                      *)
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
(*   "no-quiet-wake"       - the subagents' quiet does not wake the        *)
(*                           reader, so an update that waited for them     *)
(*                           waits for the next line.                      *)
(*   "busy-reads-input"    - the reader waits for input only while the     *)
(*                           ended load waits for working subagents (fx    *)
(*                           before it).                                   *)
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
(*   "eager-load-read"     - the reader reads the load on every wait, also  *)
(*                           while a turn runs, whose thread can take and   *)
(*                           free it (fx before it).                       *)
(*   "taken-load-reads-input" - the reader waits for input only when a     *)
(*                           turn took the load while the follow-up waits  *)
(*                           for working subagents (fx before it), so      *)
(*                           their quiet does not wake it.                 *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Design,   \* "current" | "update"
          Mutant    \* "none" | "load-thread-sends" | "unchanged"
                    \* | "send-on-failure" | "no-wake" | "adopt-during-prompt"
                    \* | "cancel-ignored" | "no-wake-after-turn"
                    \* | "turn-after-wait-ended" | "cancel-after-load-missed"
                    \* | "lost-wake" | "no-quiet-wake" | "busy-reads-input"
                    \* | "unlocked-mode-reply" | "eager-load-read"
                    \* | "taken-load-reads-input"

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
          subagentsBusy, \* subagents work, so neither the prompt nor the
                         \* reader refreshes the catalog (`mayRefreshCatalog`)
          waitsFor,  \* "none" (the reader is at the top of its loop) |
                     \* "input" | "both" (input and the wake pipe): the
                     \* wait the reader chose after its take
                     \* (`catalog_update.waitForInputOrLoad`)
          wake,      \* a byte waits in the wake pipe
          readLoadDuringTurn, \* the reader read the load while a turn ran
          adoptLock,     \* "free" | "reader" | "turn": who holds the
                         \* resolver's adoption lock
          readingReply,  \* the reader reads the catalog for a mode reply
          turnAdopting   \* the turn's thread replaces the catalog

vars == <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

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
    /\ waitsFor \in {"none", "input", "both"}
    /\ wake \in BOOLEAN
    /\ readLoadDuringTurn \in BOOLEAN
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
    /\ waitsFor = "none"
    /\ wake = FALSE
    /\ readLoadDuringTurn = FALSE
    /\ adoptLock = "free"
    /\ readingReply = FALSE
    /\ turnAdopting = FALSE

Sent(k) == \E i \in 1..Len(sentKinds) : sentKinds[i] = k
TurnRuns == prompt \in {"running", "running_after_wait_ended"}
\* The reader is not inside a prompt's wait for the load or a mode reply.
ReaderFree == rphase = "reading" /\ prompt /= "waiting" /\ ~readingReply
\* The reader reads a line only from a wait; each line brings it back to the
\* top of its loop.
ReaderReads == ReaderFree /\ waitsFor \in {"input", "both"}
EofSent == Sent("eof")

Write(kind, options) ==
    /\ log' = Append(log, [kind |-> kind, options |-> options, before |-> shown])
    /\ shown' = options

-----------------------------------------------------------------------------
(* The client, the load, and the subagents. None is fair but the subagents, *)
(* whose works end. Each of the load and the subagents' quiet writes a byte *)
(* to the wake pipe after its change, but with "no-wake" or                 *)
(* "no-quiet-wake".                                                         *)

Send(k) ==
    /\ ~EofSent
    /\ IF k = "setup" THEN sentKinds = <<>>
       ELSE IF k = "prompt" THEN Sent("setup") /\ ~Sent("prompt")
       ELSE IF k = "cancel" THEN Sent("prompt") /\ ~Sent("cancel")
       ELSE IF k = "mode" THEN Sent("prompt") /\ ~Sent("mode")
       ELSE Sent("setup")
    /\ pipe' = Append(pipe, k)
    /\ sentKinds' = Append(sentKinds, k)
    /\ UNCHANGED <<load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

LoadEnds(result) ==
    /\ load = "running"
    /\ load' = result
    /\ IF Mutant = "load-thread-sends" /\ result = "ok"
       THEN Write("update", "full")
       ELSE UNCHANGED <<log, shown>>
    /\ wake' = (wake \/ Mutant /= "no-wake")
    /\ UNCHANGED <<pipe, sentKinds, held, followUp, prompt, rphase, tookDuringPrompt, subagentsBusy, waitsFor, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* A prompt's turn hands work to a subagent, which can go on after the turn.
SubagentsStart ==
    /\ TurnRuns
    /\ ~subagentsBusy
    /\ subagentsBusy' = TRUE
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, waitsFor, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* The last subagent's work completes, fails or is stopped
\* (`tool_host.Runtime.quiet_wake`).
SubagentsQuiet ==
    /\ subagentsBusy
    /\ subagentsBusy' = FALSE
    /\ wake' = (wake \/ Mutant /= "no-quiet-wake")
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, waitsFor, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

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
    /\ ReaderReads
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
    /\ UNCHANGED <<sentKinds, load, prompt, rphase, tookDuringPrompt, subagentsBusy, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* At the top of its loop the reader takes the load a follow-up waits for
\* once it ended, while no turn runs and no subagent works (`sendLanded`).
HandleLanded ==
    /\ Design = "update"
    /\ ReaderFree
    /\ waitsFor = "none"
    /\ followUp
    /\ load /= "running"
    /\ ~TurnRuns \/ Mutant = "adopt-during-prompt"
    /\ ~subagentsBusy
    /\ TakeLoad
    /\ followUp' = FALSE
    /\ UNCHANGED <<pipe, sentKinds, load, prompt, rphase, subagentsBusy, waitsFor, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* Then it chooses its wait (`catalog_update.waitPlan`). While a follow-up
\* waits for a load it has not taken, ended or not, it waits for the wake
\* pipe too: the load, the turn's end and the subagents' quiet each write it
\* after their change. A load it can take now sends it round the loop at
\* once, and empties the pipe. It reads the load only with a follow-up and
\* no turn (`catalog_update.readsLoad`): a turn's thread can take the load
\* and free it (`TurnAdoptBegin`). Mutants:
\*   "lost-wake"        - chooses from whether the load still runs, which
\*                        can have ended since its take (fx before it).
\*   "busy-reads-input" - waits for input only when the ended load waits
\*                        for working subagents (fx before it).
\*   "eager-load-read"  - reads the load on every wait, also while a turn
\*                        runs (fx before it).
\*   "taken-load-reads-input" - waits for input only when a turn already
\*                        took the load, though the follow-up still waits
\*                        for the subagents (fx before it).
\* The reader sees a load that a turn took as no load at all
\* (`CapabilityResolver.loadEnded` is false once `loadWithin` took it).
LoadTaken == load /= "running" /\ held /= "none"

ChooseWait ==
    /\ ReaderFree
    /\ waitsFor = "none"
    /\ LET readsLoad == Mutant = "eager-load-read" \/ (followUp /\ ~TurnRuns)
           takeNow == followUp /\ ~TurnRuns /\ load /= "running" /\ ~subagentsBusy
           choice ==
               CASE Design = "current" \/ ~followUp -> "input"
                 [] TurnRuns -> "both"
                 [] load = "running" -> "both"
                 [] Mutant = "lost-wake" -> "input"
                 [] Mutant = "taken-load-reads-input" /\ LoadTaken -> "input"
                 [] subagentsBusy -> IF Mutant = "busy-reads-input" THEN "input" ELSE "both"
                 [] OTHER -> "none"
       IN /\ ~(takeNow /\ choice = "none" /\ ~wake)
          /\ waitsFor' = choice
          /\ wake' = IF choice = "none" THEN FALSE ELSE wake
          /\ readLoadDuringTurn' = (readLoadDuringTurn \/ (Design = "update" /\ readsLoad /\ TurnRuns))
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, adoptLock, readingReply, turnAdopting>>

\* A byte in the pipe ends a wait for both; the reader empties the pipe and
\* goes back to the top of its loop.
Wake ==
    /\ ReaderFree
    /\ waitsFor = "both"
    /\ wake
    /\ wake' = FALSE
    /\ waitsFor' = "none"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* `beforePrompt`: a prompt sent while a follow-up waits takes the load
\* first. While the load runs, the reader waits in the prompt (`waiting`),
\* and the watch (`input_watch`) reads the input. While subagents work the
\* refresh is skipped, so the turn starts and holds the follow-up.
WaitEnds == EofSent \/ (Sent("cancel") /\ Mutant /= "cancel-ignored")

HandlePrompt ==
    /\ ReaderReads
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
    /\ UNCHANGED <<sentKinds, load, rphase, subagentsBusy, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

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
    /\ UNCHANGED <<pipe, sentKinds, load, rphase, subagentsBusy, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* The reader reads the `session/cancel`; a running turn ends cancelled.
ReadCancel ==
    /\ ReaderReads
    /\ pipe /= <<>> /\ Head(pipe) = "cancel"
    /\ pipe' = Tail(pipe)
    /\ prompt' = IF TurnRuns THEN "done" ELSE prompt
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* The prompt's own thread; its end writes the wake pipe (`wakeReader`),
\* but with "no-wake-after-turn".
PromptEnds ==
    /\ TurnRuns
    /\ ~turnAdopting
    /\ prompt' = "done"
    /\ wake' = (wake \/ Mutant /= "no-wake-after-turn")
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* The reader reads EOF, and fx ends.
ReadEof ==
    /\ ReaderReads
    /\ pipe /= <<>> /\ Head(pipe) = "eof"
    /\ pipe' = Tail(pipe)
    /\ rphase' = "exited"
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, log, shown, tookDuringPrompt, subagentsBusy, wake, readLoadDuringTurn, adoptLock, readingReply, turnAdopting>>

\* A mode change (`handleSetConfigOption`). Its reply lists the catalog, read
\* under the adoption lock; while a turn runs, this is the one request the
\* reader answers (`isModeConfigChange`). The read ends in a later step, so
\* the turn's thread can act in between. Like every line, the reader reads
\* it from a wait, and goes back to the top of its loop after it.
ModeReplyBegin ==
    /\ ReaderReads
    /\ pipe /= <<>> /\ Head(pipe) = "mode"
    /\ Mutant = "unlocked-mode-reply" \/ adoptLock = "free"
    /\ pipe' = Tail(pipe)
    /\ readingReply' = TRUE
    /\ adoptLock' = IF Mutant = "unlocked-mode-reply" THEN adoptLock ELSE "reader"
    /\ waitsFor' = "none"
    /\ UNCHANGED <<sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, wake, readLoadDuringTurn, turnAdopting>>

ModeReplyEnd ==
    /\ readingReply
    /\ readingReply' = FALSE
    /\ adoptLock' = IF adoptLock = "reader" THEN "free" ELSE adoptLock
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, wake, readLoadDuringTurn, turnAdopting>>

\* A turn whose catalog the reader never took, such as one that started
\* while subagents worked, loads it on its own thread and adopts it under
\* the lock (`CapabilityResolver.adopt`). Its take leaves the resolver no
\* load (`LoadTaken`), so a follow-up that waits for working subagents
\* waits on with no load to take.
TurnAdoptBegin ==
    /\ TurnRuns
    /\ held = "none" /\ load /= "running"
    /\ ~turnAdopting
    /\ adoptLock = "free"
    /\ turnAdopting' = TRUE
    /\ adoptLock' = "turn"
    /\ UNCHANGED <<pipe, sentKinds, load, held, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, wake, readLoadDuringTurn, readingReply>>

TurnAdoptEnd ==
    /\ turnAdopting
    /\ held' = load
    /\ turnAdopting' = FALSE
    /\ adoptLock' = "free"
    /\ UNCHANGED <<pipe, sentKinds, load, followUp, prompt, rphase, log, shown, tookDuringPrompt, subagentsBusy, waitsFor, wake, readLoadDuringTurn, readingReply>>

Done ==
    /\ rphase = "exited"
    /\ UNCHANGED vars

Next ==
    \/ \E k \in Kinds : Send(k)
    \/ LoadEnds("ok")
    \/ LoadEnds("failed")
    \/ SubagentsStart
    \/ SubagentsQuiet
    \/ HandleSetup
    \/ HandleLanded
    \/ ChooseWait
    \/ Wake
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

\* fx's threads are fair, and so is a subagent's work, which ends; the
\* client and the load are not.
FairSpec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(HandleSetup)
    /\ WF_vars(HandleLanded)
    /\ WF_vars(ChooseWait)
    /\ WF_vars(Wake)
    /\ WF_vars(HandlePrompt)
    /\ WF_vars(PromptWaitEnds)
    /\ WF_vars(PromptEnds)
    /\ WF_vars(ReadCancel)
    /\ WF_vars(ReadEof)
    /\ WF_vars(SubagentsQuiet)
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

\* The reader never reads the load while a turn runs, whose thread can take
\* it and free it.
NoLoadReadDuringTurn == ~readLoadDuringTurn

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
