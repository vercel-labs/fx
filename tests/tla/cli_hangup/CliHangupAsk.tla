---------------------------- MODULE CliHangupAsk ----------------------------
(***************************************************************************)
(* What `fx ask` does when its model request is refused (an HTTP error)    *)
(* after its terminal hung up, and what its subagents do next              *)
(* (`src/core/cli/cli_ask.zig` `pushHttpError`, `runPromptInternal`).      *)
(* `CliHangup.tla` checks how a command ends once a write or a read on the *)
(* terminal fails. Here no write has to fail first:                        *)
(*   - with a presentation (terminal mode), its finish before the error    *)
(*     line writes to stdout and fails on a terminal that is gone;         *)
(*   - with none (`--json`, `--stream-events`, `--quiet`), nothing writes  *)
(*     to stdout before the error line, so fx polls stdout                 *)
(*     (`RunDeps.stdout_hung_up`, `terminal_hangup.terminalHungUp`).       *)
(* Both set `output_terminal_hung_up`. A question that finds the terminal  *)
(* gone sets `mcp_terminal_hung_up`. After main's turn the ask waits for   *)
(* its subagents' mail, and a report wakes main for another turn. A        *)
(* hang-up that fx knows of, by either flag, closes the subagent tree, and *)
(* no turn starts after it (`stopTreeOnTerminalHangUp`, which reads        *)
(* `AskContext.terminalHungUp`).                                           *)
(* A request can also fail in a way fx retries: fx reports the wait, then  *)
(* sends again (`pushRouteRecoveryStatus`). Before that report it polls    *)
(* stdout as well, and a known hang-up ends the request instead.           *)
(*                                                                         *)
(*   - `design`: as above.                                                 *)
(*   - `today`: fx before FXC-4011: only the presentation's write finds    *)
(*     the hang-up, and the mail loop reads only a question's flag.        *)
(* Planted bugs on `design`: `presenter_only` (no poll of stdout),         *)
(* `tree_question_only` (the mail loop reads only a question's flag), and  *)
(* `retry_unpolled` (no poll before a retry's report: fx before FXC-4111). *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS Design,  \* "design" | "today"
          Mutant   \* "none" | "presenter_only" | "tree_question_only" | "retry_unpolled"

VARIABLES term,          \* "open" | "gone": the terminal that stdout is on
          mode,          \* "terminal" | "json" | "quiet"; `--stream-events` writes stdout as `--json` does
          subagents,     \* a subagent runs while main's request waits
          pc,            \* "request" | "mail" | "turn" | "end" | "done"
          refusedGone,   \* the terminal was gone when the refusal came back
          outputGone,    \* `output_terminal_hung_up`
          questionGone,  \* `mcp_terminal_hung_up`
          errLine,       \* the HTTP error line went to stderr, a file
          turnAfterGone, \* a main turn started after fx knew the terminal was gone
          exit,          \* "none" | "129" | "1"
          resent,        \* the request failed once in a way fx retries; one retry keeps the graph finite
          resentAfterGone \* fx reported a wait and sent again after the terminal was gone

vars == <<term, mode, subagents, pc, refusedGone, outputGone, questionGone, errLine, turnAfterGone, exit, resent, resentAfterGone>>

PollsStdout == Design = "design" /\ Mutant /= "presenter_only"
PollsBeforeRetry == PollsStdout /\ Mutant /= "retry_unpolled"
LoopReadsOutput == Design = "design" /\ Mutant /= "tree_question_only"
Knows == outputGone \/ questionGone

TypeOK ==
  /\ term \in {"open", "gone"}
  /\ mode \in {"terminal", "json", "quiet"}
  /\ subagents \in BOOLEAN
  /\ pc \in {"request", "mail", "turn", "end", "done"}
  /\ refusedGone \in BOOLEAN
  /\ outputGone \in BOOLEAN
  /\ questionGone \in BOOLEAN
  /\ errLine \in BOOLEAN
  /\ turnAfterGone \in BOOLEAN
  /\ exit \in {"none", "129", "1"}
  /\ resent \in BOOLEAN
  /\ resentAfterGone \in BOOLEAN

Init ==
  /\ term = "open"
  /\ mode \in {"terminal", "json", "quiet"}
  /\ subagents \in BOOLEAN
  /\ pc = "request"
  /\ refusedGone = FALSE
  /\ outputGone = FALSE
  /\ questionGone = FALSE
  /\ errLine = FALSE
  /\ turnAfterGone = FALSE
  /\ exit = "none"
  /\ resent = FALSE
  /\ resentAfterGone = FALSE

\* The terminal closes, at any step before the ask ends.
TerminalClose ==
  /\ pc /= "done"
  /\ term = "open"
  /\ term' = "gone"
  /\ UNCHANGED <<mode, subagents, pc, refusedGone, outputGone, questionGone, errLine, turnAfterGone, exit, resent, resentAfterGone>>

\* The request fails in a way fx retries. A presentation's report of the wait
\* writes to stdout; with none, fx polls stdout first. A known hang-up ends
\* the request on it, as a refusal does; otherwise fx reports the wait, to
\* stderr with no presentation, and sends again.
Retry ==
  /\ pc = "request"
  /\ ~resent
  /\ resent' = TRUE
  /\ LET found == term = "gone" /\ (mode = "terminal" \/ PollsBeforeRetry)
     IN /\ outputGone' = (outputGone \/ found)
        /\ IF outputGone' \/ questionGone
           THEN /\ refusedGone' = (term = "gone")
                /\ pc' = IF subagents THEN "mail" ELSE "end"
                /\ UNCHANGED resentAfterGone
           ELSE /\ resentAfterGone' = (term = "gone")
                /\ UNCHANGED <<refusedGone, pc>>
  /\ UNCHANGED <<term, mode, subagents, questionGone, errLine, turnAfterGone, exit>>

\* The model request is refused. A presentation's finish writes to stdout
\* first; then fx polls stdout. The error line goes out only when no hang-up
\* is known (`pushHttpError`).
Refused ==
  /\ pc = "request"
  /\ LET found == term = "gone" /\ (mode = "terminal" \/ PollsStdout)
     IN /\ outputGone' = (outputGone \/ found)
        /\ errLine' = ~(outputGone' \/ questionGone)
  /\ refusedGone' = (term = "gone")
  /\ pc' = IF subagents THEN "mail" ELSE "end"
  /\ UNCHANGED <<term, mode, subagents, questionGone, turnAfterGone, exit, resent, resentAfterGone>>

\* A subagent's question finds the terminal gone (`askTerminalMcpQuestionAnswers`).
QuestionFindsGone ==
  /\ pc = "mail"
  /\ term = "gone"
  /\ ~questionGone
  /\ questionGone' = TRUE
  /\ UNCHANGED <<term, mode, subagents, pc, refusedGone, outputGone, errLine, turnAfterGone, exit, resent, resentAfterGone>>

\* The mail loop checks for a hang-up before it waits and before a report's
\* turn (`stopTreeOnTerminalHangUp`). A known one closes the tree; otherwise a
\* report wakes main for a turn.
Mail ==
  /\ pc = "mail"
  /\ IF questionGone \/ (LoopReadsOutput /\ outputGone)
     THEN /\ pc' = "end"
          /\ UNCHANGED turnAfterGone
     ELSE /\ pc' = "turn"
          /\ turnAfterGone' = Knows
  /\ UNCHANGED <<term, mode, subagents, refusedGone, outputGone, questionGone, errLine, exit, resent, resentAfterGone>>

\* Main's turn for the report sends a request and writes its answer; a
\* presentation's write fails on a terminal that is gone.
Turn ==
  /\ pc = "turn"
  /\ outputGone' = (outputGone \/ (term = "gone" /\ mode = "terminal"))
  /\ pc' = "end"
  /\ UNCHANGED <<term, mode, subagents, refusedGone, questionGone, errLine, turnAfterGone, exit, resent, resentAfterGone>>

\* The ask ends. `--json` writes its result to stdout, which fails on a
\* terminal that is gone; `--quiet` writes nothing there. A known hang-up
\* ends the ask 129 (`commandFailure`); otherwise the refusal ends it 1.
End ==
  /\ pc = "end"
  /\ exit' = IF Knows \/ (term = "gone" /\ mode \in {"terminal", "json"}) THEN "129" ELSE "1"
  /\ pc' = "done"
  /\ UNCHANGED <<term, mode, subagents, refusedGone, outputGone, questionGone, errLine, turnAfterGone, resent, resentAfterGone>>

Finished == pc = "done" /\ UNCHANGED vars

Next == TerminalClose \/ Retry \/ Refused \/ QuestionFindsGone \/ Mail \/ Turn \/ End \/ Finished

Spec == Init /\ [][Next]_vars

FairSpec == Spec /\ WF_vars(Refused) /\ WF_vars(Mail) /\ WF_vars(Turn) /\ WF_vars(End)

(* A refusal that comes back after the terminal hung up prints nothing, and *)
(* the ask exits 129, in every output mode (`CliHangup.tla` `GoneIsQuiet`). *)
RefusedAfterGoneIsQuiet ==
  (pc = "done" /\ refusedGone) => (exit = "129" /\ ~errLine)

(* On a terminal that is still open, the refusal is reported. *)
OpenRefusalIsReported ==
  (pc /= "request" /\ ~refusedGone) => errLine

(* Once fx knows its terminal hung up, by either flag, no main turn starts, *)
(* so no request goes out for the dead terminal (RULES.md R2.4, R3.9).      *)
NoTurnAfterGone == ~turnAfterGone

(* A request that fails in a way fx retries after the terminal hung up      *)
(* reports no wait and is not sent again, in every output mode             *)
(* (`CliHangup.tla` `GoneIsQuiet`).                                         *)
NoResendAfterGone == ~resentAfterGone

Termination == <>(pc = "done")
=============================================================================
