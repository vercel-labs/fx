------------------------------ MODULE TeamPick ------------------------------
(***************************************************************************)
(* Choosing a Vercel team for an fx login, in the TUI team column          *)
(* (`/login` or `/provider`, then vercel, then oauth) and in `fx teams`.   *)
(*                                                                         *)
(* The decisions of design A live in src/core/team_readiness/            *)
(* team_readiness.zig. Design = "current" is the code before it.           *)
(*                                                                         *)
(* One scenario fixes, for each team, what AI Gateway answers to           *)
(* GET /coding-agent/v1/models?teamId=<team>, which team the login has     *)
(* saved, whether the login itself is still valid, whether a SAML sign-in  *)
(* for a limited team lifts its limit, and whether the network is slow.    *)
(* The person opens the team list, may move the cursor, picks a row,       *)
(* finishes or abandons a browser sign-in, or cancels.                     *)
(*                                                                         *)
(*   current:    preselect the saved team; on a pick send one request;     *)
(*               anything but a model list refuses the team; nothing is    *)
(*               recorded; the picker closes; nothing opens for a SAML     *)
(*               team.                                                     *)
(*   pick_gate:  design B. The check stays at the pick, but a passing      *)
(*               failure is retried within a cap and then accepted with a  *)
(*               warning, each refusal is recorded, and the default moves  *)
(*               off a refused team.                                       *)
(*   list_check: design A. Every team is checked when the list loads, the  *)
(*               default follows the answers, a pick of a known team needs *)
(*               no second request, and the rest is as in pick_gate.       *)
(*                                                                         *)
(* Both designs read `limited` from /v2/teams: such a team needs a SAML    *)
(* sign-in. Picking it starts Vercel's own step-up, the device sign-in     *)
(* with `team_id` on the verification URL (as `vercel` CLI's               *)
(* reauthenticate.ts does): fx opens the page, waits, checks the team with *)
(* the new token, and selects it. The old login stays until the team       *)
(* works. A 401 on one team is that team's refusal; only a 401 on every    *)
(* team fx can check is a login problem.                                   *)
(*                                                                         *)
(* With Fresh, the person may also sign in again with `fx login vercel`    *)
(* while the saved login works, and pick a team for the new login. The new *)
(* login has no SAML grant. fx asks AI Gateway about that team with the    *)
(* new login and saves it only when the check passes, a model list; a      *)
(* refusal, no answer, or a Ctrl+C or hang-up during the check keeps the   *)
(* saved login (`team_readiness.afterSignIn`).                             *)
(* Design = "current" saved the new login before it asked.                 *)
(*                                                                         *)
(* Mutant plants one bug in list_check so each invariant is shown to fail  *)
(* when its rule is broken.                                                *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS
  Design,    \* "current" | "pick_gate" | "list_check"
  Mutant,    \* "none" | "default_saved" | "busy_refuses" | "no_cap" | "no_record"
             \* | "yank_cursor" | "commit_refused" | "late_commit"
             \* | "sso_link_only" | "sso_replace_on_fail" | "sso_no_recheck"
             \* | "sso_no_select" | "any401_login" | "silent_swap"
             \* | "fresh_save_first" | "fresh_save_unanswered" | "fresh_save_on_stop"
  Class,     \* "all" | "default_presser": a person who only presses Enter
             \* and finishes any sign-in fx opens
  N,         \* number of teams
  MaxTries,  \* requests fx sends for one team before it stops retrying
  MaxOpens,  \* how many times the person opens the team list
  Fresh      \* the person may sign in again with `fx login vercel`

Mutants == {"none", "default_saved", "busy_refuses", "no_cap", "no_record",
            "yank_cursor", "commit_refused", "late_commit", "sso_link_only",
            "sso_replace_on_fail", "sso_no_recheck", "sso_no_select", "any401_login",
            "silent_swap", "fresh_save_first", "fresh_save_unanswered",
            "fresh_save_on_stop"}

ASSUME Design \in {"current", "pick_gate", "list_check"}
ASSUME Mutant \in Mutants
ASSUME Class \in {"all", "default_presser"}
ASSUME N \in 1..4 /\ MaxTries \in 1..3 /\ MaxOpens \in 1..4 /\ Fresh \in BOOLEAN

Teams == 1..N

(* ----------------------------- Scenarios -------------------------------- *)

(* ok:           a model list.                                             *)
(* no_access:    HTTP 403 for this team.                                   *)
(* team_401:     HTTP 401 for this team while the login works elsewhere.   *)
(* limited:      /v2/teams marks the team limited (SAML, `scope`); AI      *)
(*               Gateway answers 401 for it until a SAML sign-in.          *)
(* no_models:    200 with an empty model list.                             *)
(* busy_then_ok: a 429 or 5xx first, then a model list.                    *)
(* busy:         a 429 or 5xx on every try.                                *)
(* saml_ok:      a SAML team the saved login was signed in to: a model     *)
(*               list, until a step-up for another team replaces the login *)
(*               (a SAML grant belongs to one token; a real account,      *)
(*               Dec 3).                                                   *)
Answers == {"ok", "no_access", "team_401", "limited", "no_models", "busy_then_ok", "busy", "saml_ok"}
Lasting == {"no_access", "team_401", "limited", "no_models"}

Scenarios ==
  [saved: Teams, answer: [Teams -> Answers], loginOk: BOOLEAN, ssoWorks: BOOLEAN, slow: BOOLEAN]

VARIABLES
  sc,          \* the scenario, fixed by Init
  open,        \* the team list is on screen
  opens,       \* times the person opened it
  aged,        \* one network round trip has passed since the list opened
  cursor,      \* the row the cursor is on
  moved,       \* the person moved the cursor since the list opened
  known,       \* what fx knows of each team
  tries,       \* requests fx sent for each team
  replies,     \* answers fx got for each team
  pending,     \* the team a pick waits on, or 0
  pendingDefault, \* that pick was the untouched default row
  pendingAged,    \* that pick came after a round trip
  sso,         \* the team a browser sign-in runs for, or 0
  ssoLifted,   \* teams whose limit a finished sign-in lifted
  tokenReplaced, \* fx saved the sign-in's new login
  committed,   \* the team fx switched to, or 0
  warned,      \* fx switched with a warning (no answer for the team)
  loginBad,    \* fx concluded the login itself is refused
  records,     \* teams whose refusal fx recorded with its status
  refusalsShown,
  knowableDefaultRefusal, \* a default row fx could have checked was refused
  yanked,      \* fx moved the cursor after the person moved it
  lateCommit,  \* fx switched after the person closed the list
  ssoPickIgnored,        \* a pick of a SAML team opened no sign-in
  ssoWorkedNotSelected,  \* a sign-in made the team work, but fx did not select it
  lossTold,    \* fx said which teams the new login cannot use
  freshDone,   \* the person signed in again with `fx login vercel`
  freshTarget, \* the team that sign-in picked, or 0
  freshReplaced, \* that sign-in replaced the saved login
  freshStopped \* a Ctrl+C or a hang-up stopped that sign-in's check

vars == <<sc, open, opens, aged, cursor, moved, known, tries, replies, pending,
          pendingDefault, pendingAged, sso, ssoLifted, tokenReplaced, committed, warned,
          loginBad, records, refusalsShown, knowableDefaultRefusal, yanked, lateCommit,
          ssoPickIgnored, ssoWorkedNotSelected, lossTold, freshDone, freshTarget, freshReplaced,
          freshStopped>>

freshVars == <<freshDone, freshTarget, freshReplaced, freshStopped>>

Knowledge == {"none", "checking", "usable", "refused", "refused401", "needs_sso", "unknown"}
Blocked == {"refused", "refused401", "needs_sso"}

(* What fx knows from the list itself: the teams it is allowed to ask about. *)
Checkable == {t \in Teams : sc.answer[t] # "limited"}

(* A SAML team the saved login was signed in to does not serve a new login. *)
LostSaml(t) == sc.answer[t] = "saml_ok" /\ freshReplaced

AnyMayServe ==
  sc.loginOk /\ \E t \in Teams :
    (sc.answer[t] \notin Lasting /\ ~LostSaml(t)) \/ (sc.answer[t] = "limited" /\ sc.ssoWorks)

(* ------------------------------ Rules ----------------------------------- *)

FirstNotBlocked(k) ==
  IF \E t \in Teams : k[t] \notin Blocked
  THEN CHOOSE t \in Teams : k[t] \notin Blocked /\ \A u \in Teams : u < t => k[u] \in Blocked
  ELSE sc.saved

FirstNeedsSso(k) ==
  CHOOSE t \in Teams : k[t] = "needs_sso" /\ \A u \in Teams : u < t => k[u] # "needs_sso"

(* The saved team when fx can use it; else the first team it can use; else, *)
(* when only a SAML sign-in can help, a team that needs one, so Enter starts *)
(* that sign-in; else the saved team.                                       *)
DefaultRow(k) ==
  IF Design = "current" \/ Mutant = "default_saved" THEN sc.saved
  ELSE IF k[sc.saved] \notin Blocked THEN sc.saved
  ELSE IF \E t \in Teams : k[t] \notin Blocked THEN FirstNotBlocked(k)
  ELSE IF k[sc.saved] = "needs_sso" THEN sc.saved
  ELSE IF \E t \in Teams : k[t] = "needs_sso" THEN FirstNeedsSso(k)
  ELSE sc.saved

(* The HTTP answer to the next request for team t. *)
ReplyCode(t) ==
  IF ~sc.loginOk THEN "401"
  ELSE CASE sc.answer[t] = "ok"           -> "200"
         [] sc.answer[t] = "no_access"    -> "403"
         [] sc.answer[t] = "team_401"     -> "401"
         [] sc.answer[t] = "limited"      -> (IF t \in ssoLifted THEN "200" ELSE "401")
         [] sc.answer[t] = "no_models"    -> "empty"
         [] sc.answer[t] = "busy_then_ok" -> IF replies[t] = 0 THEN "429" ELSE "200"
         [] sc.answer[t] = "busy"         -> "429"
         [] sc.answer[t] = "saml_ok"      -> (IF tokenReplaced \/ freshReplaced THEN "401" ELSE "200")

(* What fx concludes from that answer, after `tries[t]` + 1 requests. *)
Verdict(t) ==
  LET code == ReplyCode(t) IN
  IF Design = "current" THEN (IF code = "200" THEN "usable" ELSE "refused")
  ELSE CASE code = "200"   -> "usable"
         [] code = "403"   -> "refused"
         [] code = "empty" -> "refused"
         [] code = "401"   -> "refused401"
         [] code = "429"   ->
              IF Mutant = "busy_refuses" THEN "refused"
              ELSE IF Mutant = "no_cap" /\ tries[t] <= MaxTries THEN "retry"
              ELSE IF tries[t] + 1 < MaxTries THEN "retry"
              ELSE "unknown"

(* The login is refused only when every team fx may ask about answered 401. *)
LoginBadAfter(k, v) ==
  \/ loginBad
  \/ (v = "refused401" /\ Mutant = "any401_login")
  \/ (v = "refused401" /\ \A u \in Checkable : k[u] = "refused401")

Records(t, v) ==
  IF v \in {"refused", "refused401"} /\ Design # "current" /\ Mutant # "no_record"
  THEN records \cup {t} ELSE records

(* The cursor after fx learns `k`: it follows the default only while the   *)
(* person has not moved it.                                                *)
CursorAfter(k) ==
  IF Design = "current" THEN cursor
  ELSE IF ~moved /\ k[cursor] \in Blocked THEN DefaultRow(k)
  ELSE IF Mutant = "yank_cursor" /\ k[cursor] \in Blocked THEN DefaultRow(k)
  ELSE cursor

YankedAfter(k) ==
  yanked \/ (moved /\ CursorAfter(k) # cursor)

(* ------------------------------ Init ------------------------------------ *)

Init ==
  /\ sc \in Scenarios
  /\ open = FALSE
  /\ opens = 0
  /\ aged = FALSE
  /\ cursor = sc.saved
  /\ moved = FALSE
  /\ known = [t \in Teams |-> "none"]
  /\ tries = [t \in Teams |-> 0]
  /\ replies = [t \in Teams |-> 0]
  /\ pending = 0
  /\ pendingDefault = FALSE
  /\ pendingAged = FALSE
  /\ sso = 0
  /\ ssoLifted = {}
  /\ tokenReplaced = FALSE
  /\ committed = 0
  /\ warned = FALSE
  /\ loginBad = FALSE
  /\ records = {}
  /\ refusalsShown = 0
  /\ knowableDefaultRefusal = FALSE
  /\ yanked = FALSE
  /\ lateCommit = FALSE
  /\ ssoPickIgnored = FALSE
  /\ ssoWorkedNotSelected = FALSE
  /\ lossTold = FALSE
  /\ freshDone = FALSE
  /\ freshTarget = 0
  /\ freshReplaced = FALSE
  /\ freshStopped = FALSE

(* ----------------------------- Actions ---------------------------------- *)

(* The person opens the team list. The list reply marks `limited` teams. *)
Open ==
  /\ ~open /\ committed = 0 /\ ~loginBad /\ pending = 0 /\ sso = 0 /\ opens < MaxOpens
  /\ LET listed == [t \in Teams |->
                      IF Design # "current" /\ sc.answer[t] = "limited" /\ t \notin ssoLifted THEN "needs_sso"
                      ELSE IF Design = "list_check" /\ known[t] \in {"none", "unknown", "needs_sso"} THEN "checking"
                      ELSE known[t]]
         fresh == {t \in Teams : Design = "list_check" /\ listed[t] = "checking" /\ known[t] # "checking"}
     IN /\ known' = listed
        /\ tries' = [t \in Teams |-> IF t \in fresh THEN 0 ELSE tries[t]]
        /\ records' = IF Design = "current" \/ Mutant = "no_record" THEN records
                      ELSE records \cup {t \in Teams : listed[t] = "needs_sso"}
        /\ cursor' = DefaultRow(listed)
  /\ open' = TRUE
  /\ opens' = opens + 1
  /\ aged' = FALSE
  /\ moved' = FALSE
  /\ UNCHANGED <<sc, replies, pending, pendingDefault, pendingAged, sso, ssoLifted,
                 tokenReplaced, committed, warned, loginBad, refusalsShown,
                 knowableDefaultRefusal, yanked, lateCommit, ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* One round trip passes. On a normal network every first check fx sent   *)
(* when the list opened has its answer by then.                            *)
RoundTrip ==
  /\ open /\ ~aged
  /\ (Design = "list_check" /\ ~sc.slow) => \A t \in Teams : known[t] = "checking" => tries[t] > 0
  /\ aged' = TRUE
  /\ UNCHANGED <<sc, open, opens, cursor, moved, known, tries, replies, pending,
                 pendingDefault, pendingAged, sso, ssoLifted, tokenReplaced, committed,
                 warned, loginBad, records, refusalsShown, knowableDefaultRefusal, yanked,
                 lateCommit, ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

Move(t) ==
  /\ Class = "all"
  /\ open /\ pending = 0 /\ sso = 0 /\ t # cursor
  /\ cursor' = t
  /\ moved' = TRUE
  /\ UNCHANGED <<sc, open, opens, aged, known, tries, replies, pending, pendingDefault,
                 pendingAged, sso, ssoLifted, tokenReplaced, committed, warned, loginBad,
                 records, refusalsShown, knowableDefaultRefusal, yanked, lateCommit,
                 ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* Esc: closes the list, and with it any check or sign-in it waits on. *)
Cancel ==
  /\ Class = "all"
  /\ open
  /\ open' = FALSE
  /\ known' = [t \in Teams |-> IF known[t] = "checking" THEN "none" ELSE known[t]]
  /\ pending' = IF Mutant = "late_commit" THEN pending ELSE 0
  /\ sso' = 0
  /\ UNCHANGED <<sc, opens, aged, cursor, moved, tries, replies, pendingDefault,
                 pendingAged, ssoLifted, tokenReplaced, committed, warned, loginBad,
                 records, refusalsShown, knowableDefaultRefusal, yanked, lateCommit,
                 ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* A refusal that the person sees. The count stops at 2 so a person who     *)
(* keeps pressing Enter on a refused row leaves the state space finite.     *)
ShowRefusal(isDefault, wasAged) ==
  /\ refusalsShown' = IF refusalsShown < 2 THEN refusalsShown + 1 ELSE 2
  /\ knowableDefaultRefusal' =
       (knowableDefaultRefusal \/ (isDefault /\ wasAged /\ ~sc.slow /\ AnyMayServe))

(* The person presses Enter on the cursor row. *)
Pick ==
  /\ open /\ pending = 0 /\ sso = 0 /\ committed = 0
  /\ LET t == cursor
         isDefault == ~moved
     IN
     \/ /\ Design = "current"
        \* One request now; the reply decides at once.
        /\ LET v == Verdict(t) IN
           IF v = "usable"
           THEN /\ committed' = t /\ open' = FALSE
                /\ UNCHANGED <<known, refusalsShown, knowableDefaultRefusal>>
           ELSE /\ known' = [known EXCEPT ![t] = "refused"]
                /\ open' = FALSE
                /\ committed' = 0
                /\ ShowRefusal(isDefault, aged)
        /\ ssoPickIgnored' = (ssoPickIgnored \/ sc.answer[t] = "limited")
        /\ tries' = [tries EXCEPT ![t] = @ + 1]
        /\ replies' = [replies EXCEPT ![t] = @ + 1]
        /\ UNCHANGED <<pending, pendingDefault, pendingAged, sso, warned, loginBad, records,
                       cursor, yanked>>
     \/ /\ Design # "current"
        /\ CASE known[t] = "needs_sso" ->
                  \* Vercel's step-up: open the sign-in page and wait.
                  /\ IF Mutant = "sso_link_only"
                     THEN /\ ssoPickIgnored' = TRUE /\ ShowRefusal(isDefault, aged)
                          /\ UNCHANGED sso
                     ELSE /\ sso' = t
                          /\ UNCHANGED <<ssoPickIgnored, refusalsShown, knowableDefaultRefusal>>
                  /\ UNCHANGED <<committed, open, pending, pendingDefault, pendingAged, warned,
                                 cursor, yanked>>
             [] known[t] \in {"refused", "refused401"} ->
                  /\ IF Mutant = "commit_refused"
                     THEN /\ committed' = t /\ open' = FALSE
                          /\ UNCHANGED <<refusalsShown, knowableDefaultRefusal>>
                     ELSE /\ ShowRefusal(isDefault, aged)
                          /\ UNCHANGED <<committed, open>>
                  /\ cursor' = IF moved THEN cursor ELSE DefaultRow(known)
                  /\ UNCHANGED <<pending, pendingDefault, pendingAged, warned, yanked, sso,
                                 ssoPickIgnored>>
             [] known[t] = "usable" ->
                  /\ committed' = t /\ open' = FALSE
                  /\ UNCHANGED <<pending, pendingDefault, pendingAged, warned, cursor,
                                 refusalsShown, knowableDefaultRefusal, yanked, sso, ssoPickIgnored>>
             [] known[t] = "unknown" ->
                  /\ committed' = t /\ warned' = TRUE /\ open' = FALSE
                  /\ UNCHANGED <<pending, pendingDefault, pendingAged, cursor,
                                 refusalsShown, knowableDefaultRefusal, yanked, sso, ssoPickIgnored>>
             [] OTHER ->
                  \* pick_gate checks now; list_check waits for the check it sent.
                  /\ pending' = t
                  /\ pendingDefault' = isDefault
                  /\ pendingAged' = aged
                  /\ UNCHANGED <<committed, open, warned, cursor, refusalsShown,
                                 knowableDefaultRefusal, yanked, sso, ssoPickIgnored>>
        /\ known' = IF Design = "pick_gate" /\ known[t] = "none"
                    THEN [known EXCEPT ![t] = "checking"] ELSE known
        /\ tries' = IF Design = "pick_gate" /\ known[t] = "none"
                    THEN [tries EXCEPT ![t] = 0] ELSE tries
        /\ UNCHANGED <<replies, loginBad, records>>
  /\ UNCHANGED <<sc, opens, aged, moved, lateCommit, ssoLifted, tokenReplaced, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* The person finishes the browser sign-in. fx checks the team with the    *)
(* new login and, when AI Gateway serves it, saves that login and selects  *)
(* the team in one step.                                                   *)
SignInDone ==
  /\ open /\ sso # 0
  /\ LET t == sso
         lifted == sc.ssoWorks /\ sc.loginOk
     IN
     /\ sso' = 0
     /\ IF lifted \/ Mutant = "sso_no_recheck"
        THEN /\ ssoLifted' = IF lifted THEN ssoLifted \cup {t} ELSE ssoLifted
             /\ IF Mutant = "sso_no_select"
                THEN /\ known' = [known EXCEPT ![t] = "usable"]
                     /\ ssoWorkedNotSelected' = TRUE
                     /\ UNCHANGED <<committed, open, tokenReplaced>>
                ELSE /\ committed' = t /\ open' = FALSE /\ tokenReplaced' = TRUE
                     /\ known' = [known EXCEPT ![t] = "usable"]
                     /\ UNCHANGED ssoWorkedNotSelected
             \* fx lists the teams with the new login before it saves it,
             \* so it can name the ones the new login cannot use.
             /\ lossTold' = (Mutant # "silent_swap" /\ \E u \in Teams : u # t /\ sc.answer[u] = "saml_ok")
             /\ UNCHANGED <<refusalsShown, knowableDefaultRefusal>>
        ELSE \* The limit stays: say so, and keep the old login.
             /\ ShowRefusal(FALSE, FALSE)
             /\ tokenReplaced' = (Mutant = "sso_replace_on_fail")
             /\ UNCHANGED <<committed, open, known, ssoLifted, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED <<sc, opens, aged, cursor, moved, tries, replies, pending, pendingDefault,
                 pendingAged, warned, loginBad, records, yanked, lateCommit, ssoPickIgnored>>
  /\ UNCHANGED freshVars

(* The person gives up on the browser page; the list stays open. *)
SignInAbandoned ==
  /\ Class = "all"
  /\ open /\ sso # 0
  /\ sso' = 0
  /\ UNCHANGED <<sc, open, opens, aged, cursor, moved, known, tries, replies, pending,
                 pendingDefault, pendingAged, ssoLifted, tokenReplaced, committed, warned,
                 loginBad, records, refusalsShown, knowableDefaultRefusal, yanked, lateCommit,
                 ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* AI Gateway answers the check for team t: a list check, or in pick_gate *)
(* the check of the pick.                                                  *)
Answer(t) ==
  /\ open
  /\ Design # "current"
  /\ known[t] = "checking"
  /\ Design = "pick_gate" => pending = t
  /\ LET v == Verdict(t)
         k == [known EXCEPT ![t] = CASE v = "usable"     -> "usable"
                                     [] v = "refused"    -> "refused"
                                     [] v = "refused401" -> "refused401"
                                     [] v = "unknown"    -> "unknown"
                                     [] v = "retry"      -> "checking"]
         bad == LoginBadAfter(k, v)
         forPick == pending = t
     IN
     /\ known' = k
     /\ tries' = [tries EXCEPT ![t] = @ + 1]
     /\ replies' = [replies EXCEPT ![t] = @ + 1]
     /\ records' = Records(t, v)
     /\ loginBad' = bad
     /\ IF bad
        THEN /\ open' = FALSE /\ pending' = 0
             /\ UNCHANGED <<committed, warned, cursor, refusalsShown, knowableDefaultRefusal, yanked>>
        ELSE IF forPick /\ v = "usable"
        THEN /\ committed' = t /\ open' = FALSE /\ pending' = 0
             /\ UNCHANGED <<warned, cursor, refusalsShown, knowableDefaultRefusal, yanked>>
        ELSE IF forPick /\ v = "unknown"
        THEN /\ committed' = t /\ warned' = TRUE /\ open' = FALSE /\ pending' = 0
             /\ UNCHANGED <<cursor, refusalsShown, knowableDefaultRefusal, yanked>>
        ELSE IF forPick /\ v \in {"refused", "refused401"}
        THEN /\ pending' = 0
             /\ ShowRefusal(pendingDefault, pendingAged)
             /\ cursor' = IF moved THEN cursor ELSE DefaultRow(k)
             /\ UNCHANGED <<committed, warned, open, yanked>>
        ELSE /\ cursor' = CursorAfter(k)
             /\ yanked' = YankedAfter(k)
             /\ UNCHANGED <<committed, warned, open, pending, refusalsShown, knowableDefaultRefusal>>
  /\ UNCHANGED <<sc, opens, aged, moved, pendingDefault, pendingAged, sso, ssoLifted,
                 tokenReplaced, lateCommit, ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* Planted bug only: a check that outlived Cancel still switches. *)
LateAnswer ==
  /\ Mutant = "late_commit"
  /\ ~open /\ pending # 0 /\ committed = 0
  /\ committed' = pending
  /\ pending' = 0
  /\ lateCommit' = TRUE
  /\ UNCHANGED <<sc, open, opens, aged, cursor, moved, known, tries, replies, pendingDefault,
                 pendingAged, sso, ssoLifted, tokenReplaced, warned, loginBad, records,
                 refusalsShown, knowableDefaultRefusal, yanked, ssoPickIgnored, ssoWorkedNotSelected, lossTold>>
  /\ UNCHANGED freshVars

(* What the new login's check of team t ends with, after up to MaxTries    *)
(* requests: a model list, a lasting refusal, or no answer fx can read on  *)
(* any try (a 429, a 5xx, a timeout, a refused connection, or a body fx    *)
(* cannot read, all `busy` here). The new login has no SAML grant, so a    *)
(* saml_ok team refuses it.                                                *)
FreshCheck(t) ==
  CASE sc.answer[t] = "ok"           -> "served"
    [] sc.answer[t] = "busy_then_ok" -> IF MaxTries > 1 THEN "served" ELSE "unanswered"
    [] sc.answer[t] = "busy"         -> "unanswered"
    [] OTHER                         -> "refused"

(* AI Gateway sends the new login a model list for team t within MaxTries. *)
NewLoginGetsModels(t) ==
  sc.answer[t] = "ok" \/ (sc.answer[t] = "busy_then_ok" /\ MaxTries > 1)

(* The person signs in again with `fx login vercel` and picks team t. A    *)
(* Ctrl+C or a hang-up may stop the check (`stopped`): fx then keeps the   *)
(* saved login and keeps the new one to revoke.                            *)
FreshSignIn(t) ==
  /\ Fresh /\ Class = "all"
  /\ sc.loginOk /\ ~freshDone
  /\ ~open /\ pending = 0 /\ sso = 0 /\ committed = 0 /\ ~loginBad
  /\ \E stopped \in BOOLEAN :
     LET passed == FreshCheck(t) = "served"
         saves ==
           \/ Design = "current"
           \/ Mutant = "fresh_save_first"
           \/ (~stopped /\ passed)
           \/ (~stopped /\ Mutant = "fresh_save_unanswered" /\ FreshCheck(t) = "unanswered")
           \/ (stopped /\ Mutant = "fresh_save_on_stop" /\ passed)
     IN /\ freshReplaced' = saves
        /\ freshStopped' = stopped
        \* A new login starts with nothing known about its teams.
        /\ known' = IF saves THEN [u \in Teams |-> "none"] ELSE known
        /\ tries' = IF saves THEN [u \in Teams |-> 0] ELSE tries
        /\ replies' = IF saves THEN [u \in Teams |-> 0] ELSE replies
        /\ IF saves \/ stopped THEN UNCHANGED <<refusalsShown, knowableDefaultRefusal>>
           ELSE ShowRefusal(FALSE, FALSE)
  /\ freshDone' = TRUE
  /\ freshTarget' = t
  /\ UNCHANGED <<sc, open, opens, aged, cursor, moved, pending, pendingDefault, pendingAged,
                 sso, ssoLifted, tokenReplaced, committed, warned, loginBad, records, yanked,
                 lateCommit, ssoPickIgnored, ssoWorkedNotSelected, lossTold>>

Settled ==
  /\ (committed # 0 \/ loginBad \/ (~open /\ opens = MaxOpens /\ pending = 0))
  /\ UNCHANGED vars

Next ==
  \/ Open \/ RoundTrip \/ Pick \/ Cancel \/ SignInDone \/ SignInAbandoned
  \/ LateAnswer \/ Settled
  \/ \E t \in Teams : Move(t) \/ Answer(t) \/ FreshSignIn(t)

Spec == Init /\ [][Next]_vars

(* ---------------------------- Invariants -------------------------------- *)

TypeOK ==
  /\ sc \in Scenarios
  /\ cursor \in Teams
  /\ known \in [Teams -> Knowledge]
  /\ pending \in Teams \cup {0}
  /\ sso \in Teams \cup {0}
  /\ committed \in Teams \cup {0}
  /\ records \subseteq Teams
  /\ ssoLifted \subseteq Teams
  /\ freshDone \in BOOLEAN /\ freshReplaced \in BOOLEAN /\ freshStopped \in BOOLEAN
  /\ freshTarget \in Teams \cup {0}

(* Brief 2: fx never offers a team it knows will be refused or needs a      *)
(* sign-in as the default, while some other team is not blocked.            *)
NeverDefaultKnownRefused ==
  (open /\ ~moved /\ \E t \in Teams : known[t] \notin Blocked) => known[cursor] \notin Blocked

(* Brief 2: on a normal network, a default row that fx had time to check is *)
(* never refused while some team may serve.                                 *)
KnowableDefaultNotRefused == ~knowableDefaultRefusal

(* Brief 3 and 4: only a lasting reason blocks a team; a passing failure    *)
(* never does. A refused login may mark teams refused401 on its way to the  *)
(* login notice.                                                            *)
PassingNeverRefused ==
  \A t \in Teams :
    /\ known[t] = "needs_sso" => sc.answer[t] = "limited"
    /\ known[t] = "refused" => (sc.loginOk /\ sc.answer[t] \in {"no_access", "no_models"})
    /\ known[t] = "refused401" => (~sc.loginOk \/ sc.answer[t] = "team_401" \/ LostSaml(t))

RefusedNeverCommitted ==
  committed # 0 =>
    /\ sc.loginOk
    /\ \/ sc.answer[committed] \notin Lasting
       \/ (sc.answer[committed] = "limited" /\ committed \in ssoLifted)

(* Brief 5: each refusal is recorded. *)
RefusalRecorded ==
  \A t \in Teams : known[t] \in Blocked => t \in records

RetriesBounded ==
  \A t \in Teams : tries[t] <= MaxTries

UserCursorRespected == ~yanked

NoCommitAfterCancel == ~lateCommit

(* Brief 1: a person who only presses Enter on what fx offers, and finishes *)
(* any sign-in fx opens, ends on a team whenever some team may serve.       *)
DefaultPresserSwitches ==
  (Class = "default_presser" /\ ~open /\ pending = 0 /\ opens = MaxOpens)
    => (committed # 0 \/ ~AnyMayServe)

(* The Dec 2 report: picking a team that needs SAML sign-in opens that    *)
(* sign-in (not only a link or a refusal) ...                               *)
SsoPickStartsSignIn == ~ssoPickIgnored

(* ... and a sign-in that makes the team work selects it, with no second   *)
(* /login.                                                                  *)
SsoSuccessSelectsTeam == ~ssoWorkedNotSelected

(* The old login stays until a team works with the new one. *)
OldLoginKeptOnFailedSso == tokenReplaced => committed # 0

(* A 401 on one team while fx can still ask about another is that team's   *)
(* refusal, never "sign in again".                                          *)
(* Dec 3: a step-up replaces the login, and the new one can lose a SAML     *)
(* team the old one could use; fx names those teams when it switches.       *)
SwapLossTold ==
  (tokenReplaced /\ \E u \in Teams : u # committed /\ sc.answer[u] = "saml_ok") => lossTold

TeamLevel401NotLogin ==
  loginBad => (~sc.loginOk \/ \A u \in Checkable : sc.answer[u] = "team_401" \/ LostSaml(u))

(* `fx login vercel`: a new login replaces a working saved login only when *)
(* its check passes: AI Gateway sends a model list for the team it is      *)
(* saved with, and no Ctrl+C or hang-up stopped the check.                 *)
RefusedTeamNeverReplacesLogin ==
  freshReplaced => (~freshStopped /\ NewLoginGetsModels(freshTarget))
=============================================================================
