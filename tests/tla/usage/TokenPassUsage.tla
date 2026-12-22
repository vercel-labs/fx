--------------------------- MODULE TokenPassUsage ---------------------------
(***************************************************************************)
(* The Token Pass block of /usage (src/usage/usage.zig, `collect`,         *)
(* `fetchTokenPass` and `publishTokenPass`).                               *)
(*                                                                         *)
(* One fx process reads usage for its AI Gateway sign-in (src/usage/).     *)
(* Each fetch asks AI Gateway two things: the credits reply                *)
(* (`/coding-agent/v1/credits`), whose `token_pass` says whether the team  *)
(* has a pass, whether a 5-hour window object came (the $5 plan with the   *)
(* window enforced), and whether monthly credit is left; and the usage     *)
(* report (`/v1/report`), which a Hobby team is refused (403). AI          *)
(* Gateway's answer moves on its own: a window opens, fills and resets,    *)
(* the pass ends. The host opens the reader with the sign-in it finds (0:  *)
(* none), closes it, refreshes on Ctrl+R and on its tick, and a sign-in    *)
(* may change or end while a request is out. As in ConnectedAccounts.tla,  *)
(* a new sign-in starts over with its own floor and owes its first fetch   *)
(* while the last sign-in's fetch runs, a failed report holds the floor,   *)
(* and a sign-out cancels the fetch, which then ends at its next request.  *)
(* The Token Pass answer lives in memory only.                             *)
(*                                                                         *)
(* Variant selects the design or a planted defect; check.sh lists them.    *)
(*   "design-a"  the credits request is one more part of the AI Gateway    *)
(*               fetch, asked first, with its own outcome (as the budget   *)
(*               part); fx builds this one                                 *)
(*   "design-b"  Token Pass is its own row with its own fetch and floor    *)
(*   "current"   /usage with no Token Pass block                           *)
(*   "mutant-*"  design a with one guard removed, named in check.sh        *)
(* Time is abstract: one tick is longer than the 60-second floor and       *)
(* TIMER ticks are at least the 15-minute timer.                           *)
(* bun tests/tla/drivers/usage/tokenpass/walk.ts walks the real reader     *)
(* along design a.                                                         *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    N,        \* sign-ins the process may switch between
    None,
    FLOOR, TIMER, MAXT,
    Hostile,  \* requests may fail, and the sign-in may change or end
    Variant

ASSUME N \in Nat \ {0} /\ FLOOR \in Nat \ {0} /\ TIMER > FLOOR /\ Hostile \in BOOLEAN
ASSUME Variant \in {"design-a", "design-b", "current",
                    "mutant-report-first", "mutant-null-window", "mutant-fail-clears",
                    "mutant-fail-hides-report", "mutant-install-any", "mutant-startup-fetch"}

Times == 0..MAXT
Opt(S) == S \cup {None}

\* What the credits reply says. `pass` FALSE is `token_pass: null`, which
\* carries neither a window nor credit.
Answers == {a \in [pass : BOOLEAN, window : BOOLEAN, left : BOOLEAN] :
               a.pass \/ (~a.window /\ ~a.left)}
Shown == [owner : 1..N, at : Times, ans : Answers]
ReportOutcomes == {"none", "ok", "refused", "failed"}

\* The fetch kinds of a design: one fetch with both parts, or one per part.
Kinds == IF Variant = "design-b" THEN {"report", "credits"} ELSE {"both"}

\* Design a asks the credits before the report, so a refused report never
\* stops it.
CreditsFirst == Variant \notin {"design-b", "current", "mutant-report-first"}

\* A request in flight. `rep` and `cred` are a part's state: "pending",
\* "held" (waits for the report; a planted defect), "done", or "none" (the
\* fetch has no such part). A cancelled fetch ends at its next answer and
\* changes nothing.
Fetch == [n : 1..N, at : Times, kind : {"both", "report", "credits"}, cancelled : BOOLEAN,
          rep : {"pending", "done", "none"}, cred : {"pending", "held", "done", "none"}]

\* The sign-ins the host may open the reader with; 0 is none.
SignIns == IF Hostile THEN 0..N ELSE {1}

VARIABLES
    now,
    open,        \* /usage is on screen
    ever,        \* ghost: /usage has been opened
    signed,      \* the sign-in in use, 0 for none
    truth,       \* per sign-in: what AI Gateway would answer now
    fetch,       \* the requests in flight
    lastStart,   \* per fetch kind: when its last fetch started, or None
    failedAt,    \* per fetch kind: when its last fetch failed, or None
    owed,        \* per fetch kind: a new sign-in's first fetch waits to start
    shownTP,     \* the Token Pass answer the block draws from, or None
    shownRep,    \* the report outcome the screen shows
    lastAnswer,  \* ghost: the newest credits answer for the sign-in in use
    lastReport,  \* ghost: the newest report outcome for the sign-in in use
    hobbyMiss,   \* ghost: a refused report left the credits unasked
    missedPass   \* ghost: a refresh ended without asking about the team's pass

vars == <<now, open, ever, signed, truth, fetch, lastStart, failedAt, owed,
          shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

TypeOK ==
    /\ now \in Times
    /\ open \in BOOLEAN /\ ever \in BOOLEAN
    /\ signed \in 0..N
    /\ truth \in [1..N -> Answers]
    /\ fetch \subseteq Fetch
    /\ lastStart \in [Kinds -> Opt(Times)]
    /\ failedAt \in [Kinds -> Opt(Times)]
    /\ owed \in [Kinds -> BOOLEAN]
    /\ shownTP \in Opt(Shown)
    /\ shownRep \in ReportOutcomes
    /\ lastAnswer \in Opt(Shown)
    /\ lastReport \in ReportOutcomes
    /\ hobbyMiss \in BOOLEAN
    /\ missedPass \in BOOLEAN

Init ==
    /\ now = 0
    /\ open = FALSE /\ ever = FALSE
    /\ signed = 0
    /\ truth \in [1..N -> Answers]
    /\ fetch = {}
    /\ lastStart = [k \in Kinds |-> None]
    /\ failedAt = [k \in Kinds |-> None]
    /\ owed = [k \in Kinds |-> FALSE]
    /\ shownTP = None /\ shownRep = "none"
    /\ lastAnswer = None /\ lastReport = "none"
    /\ hobbyMiss = FALSE
    /\ missedPass = FALSE

Since(t, d) == t = None \/ now - t >= d

NewFetch(n, k) ==
    [n |-> n, at |-> now, kind |-> k, cancelled |-> FALSE,
     rep |-> IF k \in {"both", "report"} THEN "pending" ELSE "none",
     cred |-> IF Variant = "current" \/ k = "report" THEN "none"
              ELSE IF Variant = "mutant-report-first" THEN "held"
              ELSE "pending"]

Busy(F, k) == \E f \in F : f.kind = k

FloorClear(k) == ~Busy(fetch, k) /\ Since(lastStart[k], FLOOR) /\ Since(failedAt[k], FLOOR)

Finished(f) == f.rep \in {"done", "none"} /\ f.cred \in {"done", "none"}

\* Replaces f with g, and drops g once both of its parts are settled.
Replace(f, g) == fetch' = (fetch \ {f}) \cup (IF Finished(g) THEN {} ELSE {g})

\* A cancelled fetch ends at its next answer and stores nothing.
EndCancelled(f) ==
    /\ fetch' = fetch \ {f}
    /\ UNCHANGED <<now, open, ever, signed, truth, lastStart, failedAt, owed,
                   shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

\* The host opens the reader with sign-in n. A changed sign-in starts over:
\* its floor, its owed first fetch, and an empty screen. A dropped sign-in
\* cancels its fetch. Then every kind whose floor is clear starts a fetch.
Open(n) ==
    LET changed == n # signed
        ls(k) == IF changed THEN None ELSE lastStart[k]
        fa(k) == IF changed THEN None ELSE failedAt[k]
        fe == IF changed /\ n = 0
              THEN {[f EXCEPT !.cancelled = TRUE] : f \in fetch}
              ELSE fetch
        clear(k) == ~Busy(fe, k) /\ (ls(k) = None \/ now - ls(k) >= FLOOR)
                                 /\ (fa(k) = None \/ now - fa(k) >= FLOOR)
        starts == IF n = 0 THEN {} ELSE {k \in Kinds : clear(k)}
    IN /\ open' = TRUE /\ ever' = TRUE
       /\ signed' = n
       /\ fetch' = fe \cup {NewFetch(n, k) : k \in starts}
       /\ lastStart' = [k \in Kinds |-> IF k \in starts THEN now ELSE ls(k)]
       /\ failedAt' = [k \in Kinds |-> fa(k)]
       /\ owed' = [k \in Kinds |-> IF k \in starts \/ n = 0 THEN FALSE
                                   ELSE IF changed THEN TRUE ELSE owed[k]]
       /\ shownTP' = IF changed THEN None ELSE shownTP
       /\ shownRep' = IF changed THEN "none" ELSE shownRep
       /\ lastAnswer' = IF changed THEN None ELSE lastAnswer
       /\ lastReport' = IF changed THEN "none" ELSE lastReport
       /\ UNCHANGED <<now, truth, hobbyMiss, missedPass>>

CloseReader ==
    /\ open
    /\ open' = FALSE
    /\ UNCHANGED <<now, ever, signed, truth, fetch, lastStart, failedAt, owed,
                   shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

\* Starts a fetch of each kind in S for the sign-in in use.
Start(S) ==
    /\ fetch' = fetch \cup {NewFetch(signed, k) : k \in S}
    /\ lastStart' = [k \in Kinds |-> IF k \in S THEN now ELSE lastStart[k]]
    /\ owed' = [k \in Kinds |-> IF k \in S THEN FALSE ELSE owed[k]]

\* Ctrl+R: every idle kind starts; the floor never holds it.
Manual ==
    LET S == {k \in Kinds : ~Busy(fetch, k)}
    IN /\ open /\ signed # 0 /\ S # {}
       /\ Start(S)
       /\ UNCHANGED <<now, open, ever, signed, truth, failedAt, shownTP, shownRep,
                      lastAnswer, lastReport, hobbyMiss, missedPass>>

\* The reader's tick while open: an owed first fetch, and the timer's
\* refresh, each held by the floor.
Poll ==
    LET S == {k \in Kinds : FloorClear(k) /\ (owed[k] \/ (lastStart[k] # None /\ Since(lastStart[k], TIMER)))}
    IN /\ open /\ signed # 0 /\ S # {}
       /\ Start(S)
       /\ UNCHANGED <<now, open, ever, signed, truth, failedAt, shownTP, shownRep,
                      lastAnswer, lastReport, hobbyMiss, missedPass>>

\* A planted defect: a request before /usage was ever opened.
Warm ==
    /\ Variant = "mutant-startup-fetch"
    /\ ~ever /\ fetch = {}
    /\ fetch' = {NewFetch(1, k) : k \in Kinds}
    /\ UNCHANGED <<now, open, ever, signed, truth, lastStart, failedAt, owed,
                   shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

\* AI Gateway's answer for a sign-in moves on: a window opens, fills or
\* resets, the monthly credit runs out, or the pass ends.
Change(n, a) ==
    /\ truth[n] # a
    /\ truth' = [truth EXCEPT ![n] = a]
    /\ UNCHANGED <<now, open, ever, signed, fetch, lastStart, failedAt, owed,
                   shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

\* The report part answers: a report, a refusal (a Hobby team), or a
\* failure. Its outcome is the fetch's: a refusal or failure of the sign-in
\* in use holds the floor, and a report clears it.
Report(f, r) ==
    /\ f \in fetch /\ f.rep = "pending"
    /\ CreditsFirst => f.cred # "pending"
    /\ r \in (IF Hostile THEN {"ok", "refused", "failed"} ELSE {"ok", "refused"})
    /\ IF f.cancelled
       THEN EndCancelled(f)
       ELSE LET mine == f.n = signed
                bad == r # "ok"
                cred2 == IF f.cred = "held" THEN (IF r = "ok" THEN "pending" ELSE "none") ELSE f.cred
            IN /\ Replace(f, [f EXCEPT !.rep = "done", !.cred = cred2])
               /\ shownRep' = IF mine THEN r ELSE shownRep
               /\ lastReport' = IF mine THEN r ELSE lastReport
               /\ failedAt' = [failedAt EXCEPT ![f.kind] = IF ~bad THEN None ELSE IF mine THEN now ELSE @]
               /\ owed' = IF mine THEN [owed EXCEPT ![f.kind] = FALSE] ELSE owed
               /\ hobbyMiss' = (hobbyMiss \/ (mine /\ r = "refused" /\ f.cred = "held"))
               /\ missedPass' = (missedPass \/ (mine /\ f.kind = "both" /\ f.cred = "none" /\ truth[f.n].pass))
               /\ UNCHANGED <<now, open, ever, signed, truth, lastStart, shownTP, lastAnswer>>

\* The credits part answers with what AI Gateway holds now. The block takes
\* it only for the sign-in that asked, and only when it is not older.
CreditsOk(f) ==
    /\ f \in fetch /\ f.cred = "pending"
    /\ IF f.cancelled
       THEN EndCancelled(f)
       ELSE LET mine == f.n = signed
                own == f.kind = "credits"
                got == [owner |-> f.n, at |-> f.at, ans |-> truth[f.n]]
                newer(x) == x = None \/ x.at <= f.at
                takes == (mine \/ (Variant = "mutant-install-any" /\ signed # 0)) /\ newer(shownTP)
            IN /\ Replace(f, [f EXCEPT !.cred = "done"])
               /\ shownTP' = IF takes THEN got ELSE shownTP
               /\ lastAnswer' = IF mine /\ newer(lastAnswer) THEN got ELSE lastAnswer
               /\ failedAt' = IF own THEN [failedAt EXCEPT !["credits"] = None] ELSE failedAt
               /\ owed' = IF own /\ mine THEN [owed EXCEPT !["credits"] = FALSE] ELSE owed
               /\ UNCHANGED <<now, open, ever, signed, truth, lastStart, shownRep, lastReport, hobbyMiss, missedPass>>

\* The credits part fails: no answer in time, a refusal, or bytes fx cannot
\* read. The block keeps its last answer, and the report is not touched.
CreditsFail(f) ==
    /\ Hostile
    /\ f \in fetch /\ f.cred = "pending"
    /\ IF f.cancelled
       THEN EndCancelled(f)
       ELSE LET mine == f.n = signed
                own == f.kind = "credits"
            IN /\ Replace(f, [f EXCEPT !.cred = "done"])
               /\ shownTP' = IF Variant = "mutant-fail-clears" /\ mine THEN None ELSE shownTP
               /\ shownRep' = IF Variant = "mutant-fail-hides-report" /\ mine THEN "failed" ELSE shownRep
               /\ failedAt' = IF own /\ mine THEN [failedAt EXCEPT !["credits"] = now] ELSE failedAt
               /\ owed' = IF own /\ mine THEN [owed EXCEPT !["credits"] = FALSE] ELSE owed
               /\ UNCHANGED <<now, open, ever, signed, truth, lastStart, lastAnswer, lastReport, hobbyMiss, missedPass>>

Tick ==
    /\ now < MAXT
    /\ now' = now + 1
    /\ UNCHANGED <<open, ever, signed, truth, fetch, lastStart, failedAt, owed,
                   shownTP, shownRep, lastAnswer, lastReport, hobbyMiss, missedPass>>

\* One named step per kind of action, so a state graph's edges say which.
OpenStep == \E n \in SignIns : Open(n)
CloseStep == CloseReader
ManualStep == Manual
PollStep == Poll
WarmStep == Warm
ChangeStep == \E n \in 1..N, a \in Answers : Change(n, a)
ReportStep == \E f \in fetch, r \in ReportOutcomes \ {"none"} : Report(f, r)
CreditsOkStep == \E f \in fetch : CreditsOk(f)
CreditsFailStep == \E f \in fetch : CreditsFail(f)

Next ==
    \/ Tick \/ OpenStep \/ CloseStep \/ ManualStep \/ PollStep \/ WarmStep
    \/ ChangeStep \/ ReportStep \/ CreditsOkStep \/ CreditsFailStep

Spec == Init /\ [][Next]_vars

---------------------------------------------------------------------------
(* What /usage draws, as the readme spec of the Token Pass rows says.      *)

\* The Token Pass block shows: the monthly line.
TokenPassShown == open /\ Variant # "current" /\ shownTP # None /\ shownTP.ans.pass

\* The 5-hour line shows. The planted defect draws it from any pass, as a
\* null window read as 0% would.
FiveHourShown ==
    /\ TokenPassShown
    /\ IF Variant = "mutant-null-window"
       THEN shownTP.ans.left
       ELSE shownTP.ans.window /\ shownTP.ans.left

---------------------------------------------------------------------------
(* Requirements.                                                           *)

\* A 5-hour line only from an answer that sent a window and has credit left:
\* never on Token Pass Plus, the $30 plan, or a used-up month.
WindowOnlyWhenSent == FiveHourShown => shownTP.ans.window /\ shownTP.ans.left

\* An answer shows only for the sign-in that asked for it, and none after a
\* sign-out.
StampOwnIdentity == shownTP # None => shownTP.owner = signed

\* The newest answer that names a pass shows while /usage is open.
AnsweredPassShown ==
    (open /\ lastAnswer # None /\ lastAnswer.ans.pass) => TokenPassShown

\* Every refresh of the AI Gateway account asks about the team's pass.
RefreshAsksTokenPass == ~missedPass

\* A refused report (a Hobby team) never leaves the credits unasked.
CreditsSurviveReportRefusal == ~hobbyMiss

\* A failed credits request never changes what the report part shows.
ReportSurvivesCreditsFailure == shownRep = lastReport

\* Nothing is asked before /usage first opens.
NoFetchBeforeOpen == fetch # {} => ever

\* At most one request per part.
OneFetchPerPart == \A k \in Kinds : Cardinality({f \in fetch : f.kind = k}) <= 1

\* A shown answer goes only when a newer one replaces it or the sign-in
\* changes.
KeepLastAnswer == [][shownTP # None /\ signed' = signed => shownTP' # None]_vars
=============================================================================
