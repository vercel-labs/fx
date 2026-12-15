---------------------------- MODULE TalkerAttempts ----------------------------
(***************************************************************************)
(* The Fast Talker requests of live steering v2 (`src/core/talker/`): one   *)
(* independent request for each message the person sends while the main    *)
(* agent works, and the live steering decision each outcome feeds           *)
(* (`src/core/live_steering/live_steering.zig`).                            *)
(*                                                                         *)
(* Inputs 1..N are accepted in order at the start. The host admits each in  *)
(* any order; live steering then asks for a Talker request (a consult), or, *)
(* with MaxTalker consults already out, sends the input to the worker with  *)
(* a notice. A consult starts one attempt:                                  *)
(*                                                                         *)
(*   - A route with no usable model ("fallback") fails at once, and sends   *)
(*     no request.                                                          *)
(*   - With MaxTalker attempts still running, cancelled ones whose          *)
(*     transport has not returned included, it fails at once as busy.       *)
(*   - Otherwise it sends one request of its own, with the Talker's chosen  *)
(*     model, the session's strict routing, ask_user_question as its only   *)
(*     tool, and the facts revision of the consult.                         *)
(*                                                                         *)
(* A running attempt settles once, when its transport returns: a valid      *)
(* status, redirect, or clarify (an ask_user_question call); another tool,  *)
(* or text that is no valid reply (malformed); an HTTP or connection        *)
(* failure (unavailable); or its deadline (timeout). Each completion the    *)
(* provider sent counts its usage once. An attempt cancelled before it      *)
(* settles tells live steering nothing. The person can withdraw one input,  *)
(* which cancels its attempt alone, or cancel the turn, which cancels every *)
(* attempt. The worker can publish newer facts while an attempt runs.       *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,          \* inputs
    MaxTalker,  \* attempts out at once (live_steering.max_talker_requests)
    MaxRev,     \* facts revisions the worker publishes
    Faults,     \* TRUE: transports fail, replies are malformed, routes fall back
    TokenPass,  \* the session's model is a Token Pass model of its team
    Bug         \* the planted defect, or "none"

Inputs == 1..N
Valid == {"status", "redirect", "clarify"}
Malformed == {"other_tool", "bad"}
Kinds == Valid \cup Malformed \cup {"http", "timeout"}
Settles == IF Faults THEN Kinds ELSE Valid
Routes == IF Faults THEN {"ok", "fallback"} ELSE {"ok"}

\* Live steering's stage of each input; `gone` is forgotten.
Stages == {"unchecked", "consulting", "ready", "asking", "posted", "gone"}
\* `queued` is a request that waits for another one to end, which the
\* design never has.
AttemptStates == {"idle", "queued", "running", "reported"}
NoRequest == [model |-> "none", tools |-> {}, strict |-> FALSE, rev |-> 0]
Requests == {NoRequest} \cup
    [model : {"talker", "reviewer"}, tools : SUBSET {"ask_user_question", "permission_decision"},
     strict : BOOLEAN, rev : 0..MaxRev]

VARIABLES
    stage,      \* live steering's stage of each input
    attempt,    \* the attempt of each input
    fellBack,   \* the input's route named no usable model
    cancelled,  \* the host cancelled the input's attempt
    sent,       \* the request the attempt sent
    settled,    \* what the attempt's transport returned
    reports,    \* outcomes the attempt reported
    events,     \* events those outcomes gave live steering
    shows, asks, notices, posts,
    usage,      \* completions the host counted
    rev         \* the newest facts revision

vars == <<stage, attempt, fellBack, cancelled, sent, settled, reports, events,
          shows, asks, notices, posts, usage, rev>>

Init ==
    /\ stage = [i \in Inputs |-> "unchecked"]
    /\ attempt = [i \in Inputs |-> "idle"]
    /\ fellBack = [i \in Inputs |-> FALSE]
    /\ cancelled = [i \in Inputs |-> FALSE]
    /\ sent = [i \in Inputs |-> NoRequest]
    /\ settled = [i \in Inputs |-> "none"]
    /\ reports = [i \in Inputs |-> 0]
    /\ events = [i \in Inputs |-> 0]
    /\ shows = [i \in Inputs |-> 0]
    /\ asks = [i \in Inputs |-> 0]
    /\ notices = [i \in Inputs |-> 0]
    /\ posts = [i \in Inputs |-> 0]
    /\ usage = [i \in Inputs |-> 0]
    /\ rev = 0

Consulting == {i \in Inputs : stage[i] = "consulting"}
\* Attempts that hold a slot until their transport returns, cancelled or not.
Running == {i \in Inputs : attempt[i] = "running"}

\* live_steering postDecided: a ready input posts once no input accepted
\* before it is undecided. An open question holds nobody back.
Undecided == {"unchecked", "consulting"}
Posts(s, i) == s[i] = "ready" /\ \A j \in Inputs : j < i => s[j] \notin Undecided

\* Live steering moves input i to `next`, then posts the ready inputs in order.
Decide(i, next) ==
    LET s == [stage EXCEPT ![i] = next]
    IN /\ stage' = [j \in Inputs |-> IF Posts(s, j) THEN "posted" ELSE s[j]]
       /\ posts' = [j \in Inputs |-> posts[j] + (IF Posts(s, j) THEN 1 ELSE 0)]

\* Live steering takes a failure: a notice, and the input goes to the worker.
FailIn(i) ==
    /\ notices' = [notices EXCEPT ![i] = @ + 1]
    /\ Decide(i, "ready")

\* The request an attempt sends.
Request ==
    [model |-> IF Bug = "token-pass-model" /\ TokenPass THEN "reviewer" ELSE "talker",
     tools |-> IF Bug = "extra-tool" THEN {"ask_user_question", "permission_decision"}
               ELSE {"ask_user_question"},
     strict |-> Bug # "drops-strict",
     rev |-> rev]

\* An attempt that fails before it sends anything.
FailAtOnce(i) ==
    /\ attempt' = [attempt EXCEPT ![i] = "reported"]
    /\ reports' = [reports EXCEPT ![i] = 1]
    /\ events' = [events EXCEPT ![i] = 1]
    /\ FailIn(i)

-----------------------------------------------------------------------------
(* The host admits input i. *)
Admit(i) ==
    /\ stage[i] = "unchecked"
    /\ IF Cardinality(Consulting) >= MaxTalker
       THEN \* Live steering: no consult, a busy notice, and a post.
            /\ FailIn(i)
            /\ UNCHANGED <<attempt, fellBack, cancelled, sent, settled, reports, events, shows, asks, usage, rev>>
       ELSE \E route \in Routes :
            /\ fellBack' = [fellBack EXCEPT ![i] = route = "fallback"]
            /\ IF route = "fallback" /\ Bug # "fallback-sends"
               THEN /\ FailAtOnce(i)
                    /\ UNCHANGED <<cancelled, sent, settled, shows, asks, usage, rev>>
               ELSE IF Cardinality(Running) >= MaxTalker /\ Bug # "unbounded"
               THEN \* Every slot is held: busy.
                    /\ FailAtOnce(i)
                    /\ UNCHANGED <<cancelled, sent, settled, shows, asks, usage, rev>>
               ELSE /\ stage' = [stage EXCEPT ![i] = "consulting"]
                    /\ IF Bug = "one-lane" /\ Running # {}
                       THEN /\ attempt' = [attempt EXCEPT ![i] = "queued"]
                            /\ UNCHANGED sent
                       ELSE /\ attempt' = [attempt EXCEPT ![i] = "running"]
                            /\ sent' = [sent EXCEPT ![i] = Request]
                    /\ UNCHANGED <<cancelled, settled, reports, events, shows, asks, notices, posts, usage, rev>>

(* With Bug "one-lane", a queued request goes once no other one runs. *)
Dequeue(i) ==
    /\ attempt[i] = "queued"
    /\ Running = {}
    /\ attempt' = [attempt EXCEPT ![i] = "running"]
    /\ sent' = [sent EXCEPT ![i] = Request]
    /\ UNCHANGED <<stage, fellBack, cancelled, settled, reports, events, shows, asks, notices, posts, usage, rev>>

(* The worker publishes newer facts. *)
Observe ==
    /\ rev < MaxRev
    /\ rev' = rev + 1
    /\ UNCHANGED <<stage, attempt, fellBack, cancelled, sent, settled, reports, events,
                   shows, asks, notices, posts, usage>>

\* What the attempt reports for what its transport returned.
Outcome(kind) ==
    CASE kind \in Valid -> kind
      [] kind = "other_tool" -> IF Bug = "any-tool-clarifies" THEN "clarify" ELSE "malformed"
      [] kind = "bad" -> IF Bug = "malformed-dropped" THEN "dropped" ELSE "malformed"
      [] kind = "http" -> "unavailable"
      [] kind = "timeout" -> "timeout"

\* The provider sent a completion, whose usage counts.
Completed(kind) == kind \in Valid \cup Malformed

\* The facts revision a reply names.
ReplyRev(i) == IF Bug = "newest-facts" THEN rev ELSE sent[i].rev

(* Live steering takes the outcome `out` of input i's attempt. *)
Take(i, out) ==
    IF stage[i] # "consulting"
    THEN \* Stale: nothing changes.
         UNCHANGED <<stage, shows, asks, notices, posts>>
    ELSE IF out \in {"malformed", "unavailable", "timeout"}
    THEN /\ FailIn(i)
         /\ UNCHANGED <<shows, asks>>
    ELSE IF ReplyRev(i) > sent[i].rev
    THEN \* Refused: a reply cannot read newer facts than its consult.
         UNCHANGED <<stage, shows, asks, notices, posts>>
    ELSE IF out = "status"
    THEN /\ shows' = [shows EXCEPT ![i] = @ + 1]
         /\ Decide(i, "gone")
         /\ UNCHANGED <<asks, notices>>
    ELSE IF out = "redirect"
    THEN /\ shows' = [shows EXCEPT ![i] = @ + 1]
         /\ Decide(i, "ready")
         /\ UNCHANGED <<asks, notices>>
    ELSE /\ asks' = [asks EXCEPT ![i] = @ + 1]
         /\ Decide(i, "asking")
         /\ UNCHANGED <<shows, notices>>

(* The transport of input i's attempt returns `kind`. *)
Settle(i, kind) ==
    /\ attempt[i] = "running"
    /\ kind \in Settles
    /\ attempt' = [attempt EXCEPT ![i] =
                     IF Bug = "double-report" /\ kind = "timeout" /\ reports[i] = 0
                     THEN "running" ELSE "reported"]
    /\ settled' = [settled EXCEPT ![i] = kind]
    /\ reports' = [reports EXCEPT ![i] = @ + 1]
    /\ usage' = [usage EXCEPT ![i] = @ +
                   (IF Completed(kind) /\ ~(Bug = "malformed-no-usage" /\ kind \in Malformed) THEN 1 ELSE 0)]
    /\ LET out == Outcome(kind)
       IN IF (cancelled[i] /\ Bug # "cancel-ignored") \/ out = "dropped"
          THEN UNCHANGED <<stage, events, shows, asks, notices, posts>>
          ELSE /\ events' = [events EXCEPT ![i] = @ + 1]
               /\ Take(i, out)
    /\ UNCHANGED <<fellBack, cancelled, sent, rev>>

(* The person withdraws input i while its attempt runs: live steering forgets *)
(* it, and the host cancels that attempt alone.                             *)
Withdraw(i) ==
    /\ stage[i] = "consulting"
    /\ cancelled' = [cancelled EXCEPT ![i] = TRUE]
    /\ Decide(i, "gone")
    /\ UNCHANGED <<attempt, fellBack, sent, settled, reports, events, shows, asks, notices, usage, rev>>

(* The person cancels the turn: every input ends and every attempt is cancelled. *)
CancelTurn ==
    /\ \E i \in Inputs : stage[i] # "gone"
    /\ stage' = [i \in Inputs |-> "gone"]
    /\ cancelled' = [i \in Inputs |-> cancelled[i] \/ attempt[i] \in {"queued", "running"}]
    /\ attempt' = [i \in Inputs |-> IF attempt[i] = "queued" THEN "reported" ELSE attempt[i]]
    /\ UNCHANGED <<fellBack, sent, settled, reports, events, shows, asks, notices, posts, usage, rev>>

Next ==
    \/ \E i \in Inputs : Admit(i) \/ Dequeue(i) \/ Withdraw(i)
    \/ \E i \in Inputs, kind \in Settles : Settle(i, kind)
    \/ Observe
    \/ CancelTurn

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
    /\ stage \in [Inputs -> Stages]
    /\ attempt \in [Inputs -> AttemptStates]
    /\ fellBack \in [Inputs -> BOOLEAN]
    /\ cancelled \in [Inputs -> BOOLEAN]
    /\ sent \in [Inputs -> Requests]
    /\ settled \in [Inputs -> Kinds \cup {"none"}]
    /\ \A f \in {reports, events, shows, asks, notices, posts, usage} : f \in [Inputs -> 0..3]
    /\ rev \in 0..MaxRev

(* Each attempt goes on its own: none waits for another request to end. *)
Independent == \A i \in Inputs : attempt[i] # "queued"

(* At most MaxTalker requests are out at once, cancelled ones included. *)
TalkerBounded == Cardinality(Running) <= MaxTalker

(* Each attempt reports one outcome, and gives live steering one event. *)
OneReport == \A i \in Inputs : reports[i] <= 1 /\ events[i] <= 1

(* A cancelled attempt tells live steering nothing. *)
CancelledSilent == \A i \in Inputs : cancelled[i] => events[i] = 0

(* Every outcome decides an input live steering still holds: a dropped or   *)
(* refused outcome would leave the input waiting for a reply forever.       *)
ReportDecides ==
    \A i \in Inputs : (attempt[i] = "reported" /\ ~cancelled[i]) => stage[i] # "consulting"

(* A failure gives one notice and one post, and no reply. *)
FailureOnce ==
    \A i \in Inputs :
        /\ notices[i] <= 1 /\ posts[i] <= 1 /\ shows[i] <= 1 /\ asks[i] <= 1
        /\ notices[i] = 1 => shows[i] = 0 /\ asks[i] = 0

(* The request keeps the Talker's model and the session's strict routing,  *)
(* and offers only ask_user_question.                                      *)
RequestKept ==
    \A i \in Inputs : sent[i] # NoRequest =>
        /\ sent[i].model = "talker"
        /\ sent[i].tools = {"ask_user_question"}
        /\ sent[i].strict

(* A route with no usable model sends nothing. *)
FallbackSendsNothing == \A i \in Inputs : fellBack[i] => sent[i] = NoRequest

(* Only an ask_user_question call asks the person. *)
OnlyAskClarifies == \A i \in Inputs : asks[i] > 0 => settled[i] = "clarify"

(* Each completion the provider sent is counted once. *)
UsageOnce ==
    \A i \in Inputs :
        /\ usage[i] <= 1
        /\ (attempt[i] = "reported" /\ Completed(settled[i])) => usage[i] = 1

=============================================================================
