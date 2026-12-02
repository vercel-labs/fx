---- MODULE FullDetailOrder ----
\* The order Ctrl+O shows one turn in, live and after a resume.
\*
\* A turn is a prompt and then model steps. Each step's model call may fail
\* and be retried (a failed attempt), then succeeds: its text streams, the
\* call settles (its record: time, model, tokens, gen ID), and every step but
\* the last starts tools. A failed attempt can show text first, as a blocked
\* reply does, and when no attempt follows it the turn keeps that text; the
\* person's Esc can then end the turn, as it can after any failure, and the
\* turn ends with its Cancelled line. The worker sends these as events in
\* the order they happen; the app shows them in that order (the live view).
\* A failed attempt's line waits until fx knows what came of it, so it shows
\* right before what comes next. The session saves the turn so far at
\* moments the model leaves free; fx may crash at any moment before the turn
\* commits. A resume rebuilds the view from what was saved: per step, how
\* many attempts failed and whether the last one showed text, whether its
\* text, its record and its tools were saved, and whether the turn ended
\* cancelled.
\*
\* The design: records are saved with every write of the turn (as items of
\* the execution memory at their step's boundary), each saying whether its
\* reply showed text, and a replay places a step's text above the call that
\* wrote it: failed attempts that showed none go before it, and the call
\* that wrote it after it (`full_transcript_metadata.stepModelCalls`). Every
\* line of a cancelled turn shows above its Cancelled line, live too, where
\* the app writes that line at the Esc and puts a call line that comes later
\* above it (`src/ui/transcript/store.zig` appendFullOnlyNoticeAtomic). Then
\* a replay shows exactly what the live view showed up to the last save.
\*
\* Planted bugs, one constant each:
\*   PinTop           records go to the top of the live view (fx before this)
\*   RecordsSaved     "never" (fx before this) or "commit": records are left
\*                    out of every write but the commit
\*   SplitFailures    FALSE: a replay puts failed attempts after the text
\*   FailedTextAbove  a replay puts a failed attempt that showed the text
\*                    above it (#3571)
\*   RowsAfterCancel  the live view shows a failed attempt's waiting line
\*                    under the turn's Cancelled line (#3571)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Steps, MaxFails, PinTop, RecordsSaved, SplitFailures, FailedTextAbove, RowsAfterCancel

ASSUME Steps \in Nat \ {0} /\ MaxFails \in Nat
ASSUME PinTop \in BOOLEAN /\ SplitFailures \in BOOLEAN
ASSUME FailedTextAbove \in BOOLEAN /\ RowsAfterCancel \in BOOLEAN
ASSUME RecordsSaved \in {"always", "commit", "never"}

Item(k, t, a) == [k |-> k, t |-> t, a |-> a]
Prompt == Item(0, "prompt", 0)
Cancelled == Item(0, "cancel", 0)
IsRecord(it) == it.t \in {"fail", "tfail", "rec"}
IsFailure(it) == it.t \in {"fail", "tfail"}

VARIABLES
    events,     \* what happened, in time order
    live,       \* what the live Ctrl+O shows
    step,       \* the step running now
    fails,      \* failed attempts of that step so far
    held,       \* the line of the step's newest failed attempt, which
                \* waits for what comes next, or <<>>
    stage,      \* "send", "stopped", "text", "settle", "tools", "done",
                \* "cancelled"
    saved,      \* how many events the last write of the turn held
    committed,  \* the turn ended and was committed
    crashed,    \* fx stopped before the commit
    replay      \* what Ctrl+O shows after the resume

vars == <<events, live, step, fails, held, stage, saved, committed, crashed, replay>>

Init ==
    /\ events = <<Prompt>>
    /\ live = <<Prompt>>
    /\ step = 1
    /\ fails = 0
    /\ held = <<>>
    /\ stage = "send"
    /\ saved = 0
    /\ committed = FALSE
    /\ crashed = FALSE
    /\ replay = <<>>

Running == ~committed /\ ~crashed

\* The waiting line shows, then `next`.
HappenAfterHeld(next) == events' = events \o held \o next

\* The model call fails; the step will send again.
Fail ==
    /\ Running /\ stage = "send" /\ fails < MaxFails
    /\ HappenAfterHeld(<<>>)
    /\ held' = <<Item(step, "fail", fails + 1)>>
    /\ fails' = fails + 1
    /\ UNCHANGED <<live, step, stage, saved, committed, crashed, replay>>

\* The reply shows text, then fails, and nothing sends the request again:
\* the step keeps that text.
FailAfterText ==
    /\ Running /\ stage = "send" /\ fails < MaxFails
    /\ HappenAfterHeld(<<Item(step, "text", 0)>>)
    /\ held' = <<Item(step, "tfail", fails + 1)>>
    /\ fails' = fails + 1
    /\ stage' = "stopped"
    /\ UNCHANGED <<live, step, saved, committed, crashed, replay>>

\* The call answers: its text streams.
Text ==
    /\ Running /\ stage = "send"
    /\ HappenAfterHeld(<<Item(step, "text", 0)>>)
    /\ held' = <<>>
    /\ stage' = "settle"
    /\ UNCHANGED <<live, step, fails, saved, committed, crashed, replay>>

\* The call settles: its record.
Settle ==
    /\ Running /\ stage = "settle"
    /\ events' = Append(events, Item(step, "rec", 0))
    /\ stage' = IF step < Steps THEN "tools" ELSE "done"
    /\ UNCHANGED <<live, step, fails, held, saved, committed, crashed, replay>>

\* The step's tools run; the next step begins.
Tools ==
    /\ Running /\ stage = "tools"
    /\ events' = Append(events, Item(step, "tool", 0))
    /\ step' = step + 1
    /\ fails' = 0
    /\ stage' = "send"
    /\ UNCHANGED <<live, held, saved, committed, crashed, replay>>

\* Esc after a failure ends the turn. The waiting line shows above the
\* turn's Cancelled line; with RowsAfterCancel, under it.
Cancel ==
    /\ Running /\ stage \in {"send", "stopped"} /\ held # <<>>
    /\ events' = IF RowsAfterCancel THEN events \o <<Cancelled>> \o held ELSE events \o held \o <<Cancelled>>
    /\ held' = <<>>
    /\ stage' = "cancelled"
    /\ UNCHANGED <<live, step, fails, saved, committed, crashed, replay>>

\* The app shows the next event. With PinTop, records go to the top.
Deliver ==
    /\ Len(live) < Len(events)
    /\ LET it == events[Len(live) + 1] IN
         live' = IF PinTop /\ IsRecord(it) THEN <<it>> \o live ELSE Append(live, it)
    /\ UNCHANGED <<events, step, fails, held, stage, saved, committed, crashed, replay>>

\* The structure a write saves from the first n events: per step, the failed
\* attempts, whether the last one showed text, and whether its text, record
\* and tools are there; and whether the turn ended cancelled.
Has(prefix, it) == \E i \in 1..Len(prefix) : prefix[i] = it
FailsIn(prefix, k) == Cardinality({i \in 1..Len(prefix) : prefix[i].k = k /\ IsFailure(prefix[i])})
TextFailIn(prefix, k) == \E i \in 1..Len(prefix) : prefix[i].k = k /\ prefix[i].t = "tfail"
Encode(prefix, records) ==
    [steps |-> [k \in 1..Steps |->
        [fails |-> IF records THEN FailsIn(prefix, k) ELSE 0,
         tfail |-> records /\ TextFailIn(prefix, k),
         text |-> Has(prefix, Item(k, "text", 0)),
         rec |-> records /\ Has(prefix, Item(k, "rec", 0)),
         tool |-> Has(prefix, Item(k, "tool", 0))]],
     cancelled |-> Has(prefix, Cancelled)]

\* A replay builds the view from the structure.
FailSeq(k, n) == [i \in 1..n |-> Item(k, "fail", i)]
One(cond, it) == IF cond THEN <<it>> ELSE <<>>
StepSeq(s, k) ==
    LET text == One(s[k].text, Item(k, "text", 0))
        rec == One(s[k].rec, Item(k, "rec", 0))
        tool == One(s[k].tool, Item(k, "tool", 0))
        \* The failed attempts that showed no text, and the one that wrote
        \* the step's text, if one did.
        plain == FailSeq(k, IF s[k].tfail THEN s[k].fails - 1 ELSE s[k].fails)
        writer == One(s[k].tfail, Item(k, "tfail", s[k].fails))
    IN IF ~SplitFailures
       THEN text \o plain \o writer \o rec \o tool
       ELSE IF FailedTextAbove
       THEN plain \o writer \o text \o rec \o tool
       ELSE plain \o text \o writer \o rec \o tool
RECURSIVE PlaceFrom(_, _)
PlaceFrom(s, k) == IF k > Steps THEN <<>> ELSE StepSeq(s, k) \o PlaceFrom(s, k + 1)
Place(s) == <<Prompt>> \o PlaceFrom(s.steps, 1) \o One(s.cancelled, Cancelled)

\* A write of the turn so far: the turn's pieces stream as they finish.
Save ==
    /\ Running /\ saved < Len(events)
    /\ saved' = Len(events)
    /\ UNCHANGED <<events, live, step, fails, held, stage, committed, crashed, replay>>

RecordsIn(isCommit) ==
    CASE RecordsSaved = "always" -> TRUE
      [] RecordsSaved = "commit" -> isCommit
      [] OTHER -> FALSE

\* The turn ends: answered, or cancelled and saved as interrupted.
Commit ==
    /\ Running /\ stage \in {"done", "cancelled"}
    /\ committed' = TRUE
    /\ saved' = Len(events)
    /\ replay' = Place(Encode(events, RecordsIn(TRUE)))
    /\ UNCHANGED <<events, live, step, fails, held, stage, crashed>>

\* fx stops before the commit; the resume shows what the last write held,
\* and nothing of a turn no write reached.
Crash ==
    /\ Running
    /\ crashed' = TRUE
    /\ replay' = IF saved = 0 THEN <<>>
                 ELSE Place(Encode(SubSeq(events, 1, saved), RecordsIn(FALSE)))
    /\ UNCHANGED <<events, live, step, fails, held, stage, saved, committed>>

Next == Fail \/ FailAfterText \/ Text \/ Settle \/ Tools \/ Cancel \/ Deliver \/ Save \/ Commit \/ Crash

Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ live \in Seq([k : 0..Steps, t : {"prompt", "fail", "tfail", "text", "rec", "tool", "cancel"}, a : 0..MaxFails])
    /\ saved \in 0..Len(events)

\* The live view shows what happened, in the order it happened.
LivePrefixOfEvents == live = SubSeq(events, 1, Len(live))

\* Nothing is shown above the prompt.
PromptFirst == live[1] = Prompt

\* After a resume, Ctrl+O shows what the live view showed up to the last
\* write: the same records, in the same places.
ReplayMatchesSaved ==
    (committed \/ crashed) => replay = SubSeq(events, 1, saved)
====
