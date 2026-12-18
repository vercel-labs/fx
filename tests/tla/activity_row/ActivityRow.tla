----------------------------- MODULE ActivityRow -----------------------------
(***************************************************************************)
(* The activity row of one turn, from Enter until the turn ends.          *)
(*                                                                         *)
(* A turn makes sends: a step's request, a retry of it, or the next step   *)
(* after a tool call. Each send is admitted by its provider, and then the  *)
(* provider streams what the model does. The worker publishes a phase for  *)
(* each change (`publishTurnPhase`, which skips a phase the send already   *)
(* published), the first phase update ends the turn's start wait           *)
(* (worker_runtime.zig `turn_wait.settle`), and the screen applies the     *)
(* updates in order (`applyTurnPhase`).                                    *)
(*                                                                         *)
(* Kind fixes what the model does in every send:                           *)
(*   off       it does not reason;                                         *)
(*   text      it reasons and streams the reasoning text;                  *)
(*   encrypted it reasons and the provider sends only a start event;       *)
(*   silent    it reasons and the provider sends nothing about it.         *)
(*                                                                         *)
(* Design = "current" is origin/main: the phase starts as thinking, the    *)
(* admission publishes thinking, a start event is not used, and the start  *)
(* wait shows a bare bullet for its grace, then "Starting".                *)
(* Design = "a": a working phase, the admission publishes it, and a new    *)
(* reasoning_started event publishes thinking.                             *)
(* Design = "b": the same working phase, but an adapter sends a start as a *)
(* reasoning delta of no text, which two consumers must then ignore.       *)
(* Mutant plants one bug in a design.                                      *)
(*                                                                         *)
(* A message the person or a permission answer adds while the turn runs    *)
(* joins it at a step boundary, after a tool, and the screen sets the      *)
(* turn's phase for the request that will read it (app_worker_runtime.zig  *)
(* `append_user_feedback`): Steer.                                         *)
(*                                                                         *)
(* A step after a tool begins with a working update. The screen keeps      *)
(* Running for it until the step shows its own phase, so a burst of calls  *)
(* never flips Running, Working, Running (activity_status.zig              *)
(* `shownTurnPhase`): Deliver. A message that joined still shows Working.  *)
(*                                                                         *)
(* Design "a" is the code. Design "b" is the alternative it was weighed   *)
(* against, kept for the comparison; it has no code.                       *)
(***************************************************************************)
EXTENDS Naturals, Sequences, TLC

CONSTANTS
  Design,    \* "current" | "a" | "b"
  Mutant,    \* "none" | "admit_thinking" | "settle_on_thinking" | "no_start_event"
             \* | "steer_thinking" | "b_no_thought_guard" | "b_no_metric_guard"
             \* | "no_burst_hold"
  Class,     \* "all" | "ideal" | "nonideal"
  MaxSends   \* sends in one turn

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "admit_thinking", "settle_on_thinking", "no_start_event",
                   "steer_thinking", "b_no_thought_guard", "b_no_metric_guard", "no_burst_hold"}
ASSUME Class \in {"all", "ideal", "nonideal"}
ASSUME MaxSends \in 1..4

Kinds == IF Class = "ideal" THEN {"off", "text"} ELSE {"off", "text", "encrypted", "silent"}
Reasons == {"text", "encrypted", "silent"}
Signals == {"text", "encrypted"}  \* kinds whose provider says that reasoning started

VARIABLES
  kind,          \* what the model does
  started,       \* Enter was pressed
  grace,         \* the start wait's first 300 ms, which only design "current" shows
  startWait,     \* the turn waits to start (wait.starting_turn)
  retrying,      \* a retry status holds the row until the send's first output
  send,          \* the current send, 1..MaxSends
  sends,         \* each send's facts
  q,             \* phase updates on their way to the screen: <<send, phase>>
  ui,            \* the phase the screen shows (StreamState.phase)
  uiSend,        \* the send of the last update the screen applied
  emptyThought,  \* a reasoning chunk with no text reached ACP or the token count
  over,          \* the turn ended or was cancelled
  joined         \* a message joined the turn after its last tool

vars == <<kind, started, grace, startWait, retrying, send, sends, q, ui, uiSend, emptyThought, over, joined>>

NoSend == [adm |-> FALSE, reason |-> FALSE, rtext |-> FALSE, text |-> FALSE, tool |-> FALSE,
           first |-> FALSE, metric |-> FALSE, pub |-> "none"]

DefaultPhase == IF Design = "current" THEN "thinking" ELSE "working"
AdmitPhase ==
  IF Design = "current" \/ Mutant = "admit_thinking" THEN "thinking" ELSE "working"
SteerPhase ==
  IF Design = "current" \/ Mutant = "steer_thinking" THEN "thinking" ELSE "working"

Live == started /\ ~over
Cur == sends[send]

Word(p) ==
  CASE p = "working" -> "Working"
    [] p = "thinking" -> "Thinking"
    [] p = "generating" -> "Generating"
    [] p = "running" -> "Running"
    [] OTHER -> "none"

\* What the activity row says (render_input.zig waitRow, activity_status.zig).
Row ==
  IF ~Live THEN "none"
  ELSE IF retrying THEN "Retrying"
  ELSE IF startWait THEN
    (IF Design = "current" THEN (IF grace THEN "dot" ELSE "Starting") ELSE "Working")
  ELSE Word(ui)

\* The send's record becomes r, and it publishes phase p ("none": nothing).
\* A first update ends the start wait.
Step(r, p) ==
  IF p = "none" \/ r.pub = p
  THEN /\ sends' = [sends EXCEPT ![send] = r]
       /\ q' = q
       /\ startWait' = startWait
  ELSE /\ sends' = [sends EXCEPT ![send] = [r EXCEPT !.pub = p]]
       /\ q' = Append(q, <<send, p>>)
       /\ startWait' = IF Mutant = "settle_on_thinking" /\ p # "thinking" THEN startWait ELSE FALSE

\* Any provider event of the send is its first output (`recovery.responding`).
Output(r) == [r EXCEPT !.first = TRUE, !.metric = TRUE]

Enter ==
  /\ ~started
  /\ started' = TRUE /\ grace' = TRUE /\ startWait' = TRUE
  /\ send' = 1 /\ ui' = DefaultPhase /\ uiSend' = 1
  /\ UNCHANGED <<kind, retrying, sends, q, emptyThought, over, joined>>

GraceEnds ==
  /\ Live /\ grace
  /\ grace' = FALSE
  /\ UNCHANGED <<kind, started, startWait, retrying, send, sends, q, ui, uiSend, emptyThought, over, joined>>

Admit ==
  /\ Live /\ ~Cur.adm
  /\ Step([Cur EXCEPT !.adm = TRUE], AdmitPhase)
  /\ UNCHANGED <<kind, started, grace, retrying, send, ui, uiSend, emptyThought, over, joined>>

\* The provider begins a reasoning block.
ReasonStart ==
  /\ Live /\ Cur.adm /\ ~Cur.reason /\ ~Cur.tool /\ kind \in Reasons
  /\ LET r == [Cur EXCEPT !.reason = TRUE] IN
     IF Design = "current" \/ kind = "silent" \/ Mutant = "no_start_event"
     THEN /\ Step(r, "none")
          /\ UNCHANGED <<retrying, emptyThought>>
     ELSE IF Design = "a"
     THEN /\ Step(Output(r), "thinking")
          /\ retrying' = FALSE
          /\ UNCHANGED emptyThought
     ELSE \* "b": a reasoning delta with no text
          /\ Step([r EXCEPT !.first = TRUE,
                            !.metric = (Mutant # "b_no_metric_guard") \/ r.metric], "thinking")
          /\ retrying' = FALSE
          /\ emptyThought' = (emptyThought \/ Mutant = "b_no_thought_guard")
  /\ UNCHANGED <<kind, started, grace, send, ui, uiSend, over, joined>>

\* Reasoning text, once; it may come after answer text (interleaved).
ReasonText ==
  /\ Live /\ Cur.reason /\ ~Cur.rtext /\ ~Cur.tool /\ kind = "text"
  /\ Step(Output([Cur EXCEPT !.rtext = TRUE]), "thinking")
  /\ retrying' = FALSE
  /\ UNCHANGED <<kind, started, grace, send, ui, uiSend, emptyThought, over, joined>>

Text ==
  /\ Live /\ Cur.adm /\ ~Cur.text /\ ~Cur.tool
  /\ Step(Output([Cur EXCEPT !.text = TRUE]), "generating")
  /\ retrying' = FALSE
  /\ UNCHANGED <<kind, started, grace, send, ui, uiSend, emptyThought, over, joined>>

Tool ==
  /\ Live /\ Cur.adm /\ ~Cur.tool /\ send < MaxSends
  /\ Step(Output([Cur EXCEPT !.tool = TRUE]), "running")
  /\ retrying' = FALSE
  /\ joined' = FALSE
  /\ UNCHANGED <<kind, started, grace, send, ui, uiSend, emptyThought, over>>

\* After the tool runs, the next step's send begins (the phase resets).
NextStep ==
  /\ Live /\ Cur.tool /\ send < MaxSends
  /\ send' = send + 1
  /\ UNCHANGED <<kind, started, grace, startWait, retrying, sends, q, ui, uiSend, emptyThought, over, joined>>

\* A message joins the turn after a tool; the screen sets the phase itself,
\* with no update of a send.
Steer ==
  /\ Live /\ Cur.tool
  /\ ui' = SteerPhase
  /\ joined' = TRUE
  /\ UNCHANGED <<kind, started, grace, startWait, retrying, send, sends, q, uiSend, emptyThought, over>>

\* The send fails before it ends, and fx sends it again
\* (assistant_stream.zig resets the published phase).
Fail ==
  /\ Class # "ideal"
  /\ Live /\ Cur.adm /\ ~Cur.tool /\ ~Cur.text /\ send < MaxSends
  /\ send' = send + 1
  /\ retrying' = TRUE
  /\ UNCHANGED <<kind, started, grace, startWait, sends, q, ui, uiSend, emptyThought, over, joined>>

\* The phase the screen shows when update p reaches it while it shows s: a
\* step's working update keeps Running (activity_status.zig `shownTurnPhase`).
\* Mutant "no_burst_hold" shows every update as it comes.
HoldsBurst == Design # "current" /\ Mutant # "no_burst_hold"
Shown(s, p) == IF HoldsBurst /\ p = "working" /\ s = "running" THEN s ELSE p

Deliver ==
  /\ Len(q) > 0
  /\ LET e == Head(q) IN
     IF e[1] >= uiSend
     THEN ui' = Shown(ui, e[2]) /\ uiSend' = e[1]
     ELSE UNCHANGED <<ui, uiSend>>
  /\ q' = Tail(q)
  /\ UNCHANGED <<kind, started, grace, startWait, retrying, send, sends, emptyThought, over, joined>>

Finish ==
  /\ Live /\ Cur.text /\ ~Cur.tool
  /\ over' = TRUE
  /\ UNCHANGED <<kind, started, grace, startWait, retrying, send, sends, q, ui, uiSend, emptyThought, joined>>

Cancel ==
  /\ Class # "ideal"
  /\ Live
  /\ over' = TRUE
  /\ UNCHANGED <<kind, started, grace, startWait, retrying, send, sends, q, ui, uiSend, emptyThought, joined>>

Init ==
  /\ kind \in Kinds
  /\ started = FALSE /\ grace = FALSE /\ startWait = FALSE /\ retrying = FALSE
  /\ send = 1 /\ sends = [i \in 1..MaxSends |-> NoSend]
  /\ q = << >> /\ ui = "none" /\ uiSend = 0 /\ emptyThought = FALSE /\ over = FALSE
  /\ joined = FALSE

Next ==
  \/ Enter \/ GraceEnds \/ Admit \/ ReasonStart \/ ReasonText \/ Text \/ Tool
  \/ NextStep \/ Steer \/ Fail \/ Deliver \/ Finish \/ Cancel

Spec == Init /\ [][Next]_vars

(* ------------------------------ Invariants ------------------------------ *)

\* The row never shows a bullet with no word.
NoBareDot == Row # "dot"

\* A slow start keeps the word Working (Pranit, Dec 9).
NoStartingWord == Row # "Starting"

\* Thinking shows only when the model reasons in the send whose update the
\* screen shows.
ThinkingNeedsReason == Row = "Thinking" => sends[uiSend].reason

\* Once the provider says that reasoning started, and all updates reached
\* the screen, the row says Thinking until text or a tool.
ThinkingOnSignal ==
  (Live /\ ~retrying /\ ~startWait /\ q = << >> /\ kind \in Signals
   /\ Cur.reason /\ ~Cur.text /\ ~Cur.tool) => Row = "Thinking"

\* Within a burst of calls the row never goes from Running to Working: only
\* a message that joined the turn brings Working back (Pranit, Dec 15).
NoWorkingInBurst == [][(Row = "Running" /\ Row' = "Working") => joined']_vars

\* The provider's admission ends the start wait.
StartWaitEnds == (Live /\ Cur.adm) => ~startWait

\* A start carries no text, so ACP and the token count never get an empty chunk.
NoEmptyThought == ~emptyThought

\* The stream's first-output time and the call metric agree on every send.
FirstOutputAgrees == \A i \in 1..MaxSends : sends[i].first = sends[i].metric

TypeOK ==
  /\ kind \in {"off", "text", "encrypted", "silent"}
  /\ ui \in {"none", "working", "thinking", "generating", "running"}
  /\ send \in 1..MaxSends
  /\ uiSend \in 0..MaxSends
  \* working, thinking, generating, thinking again, running
  /\ Len(q) <= 5 * MaxSends
=============================================================================
