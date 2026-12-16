----------------------------- MODULE BillingWait -----------------------------
(***************************************************************************)
(* Requests that wait on a billing refusal: out of credits, a used-up      *)
(* AI Gateway budget, or a Codex or Grok plan limit (FXC-4249, FXC-4246,   *)
(* FXC-4251).                                                              *)
(*                                                                         *)
(* A request is refused, and fx shows a picker (`waitForUser` in           *)
(* src/core/agent/runtime/orchestrator.zig; the picker blocks the worker   *)
(* in `requestRouteRecoveryAnswerBlocking`, worker_runtime.zig). Today     *)
(* ("current") only the person's answer moves it. The design heals it:     *)
(*   - a timer tries the request again: 5 minutes after the refusal, or at *)
(*     the plan limit's reset time (`TimePasses`, `TimerFires`);           *)
(*   - a request on the same login, account, team and billing source that  *)
(*     works, in any fx window, bumps that key's signal, and every other   *)
(*     wait of that key tries again once (`Reply`, `SignalSeen`);          *)
(*   - "Retry all affected (N)" retries this wait and bumps the signal     *)
(*     (`PersonRetryAll`).                                                 *)
(* No try changes the wait's account or team, and a cancelled wait never   *)
(* tries again.                                                            *)
(*                                                                         *)
(* The timer has landed for a Codex or Grok plan limit (FXC-4251), a      *)
(* used-up AI Gateway budget (FXC-4246), and out of credits (FXC-4249):    *)
(* `sendAfterReset` in src/core/recovery/recovery.zig. The signal between  *)
(* windows and "Retry all affected (N)" (FXC-4249) are                     *)
(* src/core/billing_signal/billing_signal.zig, which each wait reads once  *)
(* a second, and the `billing_signal` event in recovery.zig.               *)
(*                                                                         *)
(* `Design` "a": an automatic try closes the picker first; a refusal opens *)
(* a new one. "b": the picker stays open while the try runs behind it, so  *)
(* a person's answer can meet a try in flight.                            *)
(*                                                                         *)
(* Three waits: "a" and "b" share key "k1" in two fx windows, "c" has key  *)
(* "k2". Time is abstract: `TimePasses(w)` stands for the 5 minutes or the *)
(* reset, so a timer try needs it and the model has no clock.              *)
(*                                                                         *)
(* `Mutant` plants one defect, and the rule named for it must catch it:    *)
(*   signal-any-key    a wait takes another key's signal      OnlyMatching *)
(*   resend-twice      a wait takes one signal twice         OncePerSignal *)
(*   cancelled-resend  a timer tries a cancelled wait    NoCancelledResend *)
(*   no-interval       a timer tries before its time         BoundedRate   *)
(*   answer-after-done design b withdraws the picker a step after the try  *)
(*                     worked                              NoAnswerToEnded *)
(*   account-switch    a try takes the newest saved account  SameAccount   *)
(*   retell-own-try    a refusal of fx's own try tells the parent of the   *)
(*                     wait again                          ParentToldOnce  *)
(*   signal-storm      a wait whose signal's try was refused takes the     *)
(*                     next signal too                 SignalTriesBounded  *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
  Design,   \* "current" | "a" | "b"
  Mutant,   \* "none" or one defect from the list above
  Hazards,  \* "none": funds only come back; "all": they can go again too
  MaxGen    \* how many signals one key may raise in a behavior

Waits == {"a", "b", "c"}
Keys == {"k1", "k2"}
KeyOf(w) == IF w = "c" THEN "k2" ELSE "k1"
Phases == {"idle", "sending", "blocked", "done", "cancelled"}

ASSUME Design \in {"current", "a", "b"}
ASSUME Mutant \in {"none", "signal-any-key", "resend-twice", "cancelled-resend",
                   "no-interval", "answer-after-done", "account-switch",
                   "retell-own-try", "signal-storm"}
ASSUME Hazards \in {"none", "all"}

VARIABLES
  phase,        \* each wait's state
  picker,       \* each wait: its picker is open
  funded,       \* each key: the billing source works now
  gen,          \* each key: how many times its signal was raised
  seen,         \* each wait: the last signal it acted on
  due,          \* each wait: its timer's time has come
  sig_sends,    \* each wait: tries a signal started
  bad_signal,   \* a wait took a signal of another key
  bad_timer,    \* a timer tried before its time
  cancel_tried, \* a cancelled wait tried again
  answered_ended, \* a person's answer met a wait that had already ended
  account,      \* each wait: the account its tries use
  stale,        \* design b mutant: a picker left open after its try worked
  try_by,       \* each wait: who sent its try in flight or its last one
  retold,       \* the parent heard again of a wait it knew of
  sig_fails     \* each wait: its signals' tries refused in a row

\* A subagent's parent hears of a wait when it blocks after the first send or
\* the person's try (`noteChildWaiting` in src/core/app/app_agents_runtime.zig).
\* A refusal of fx's own try is the same wait (`RouteRecoveryStatus.repeat`).
\* A wait whose signal's try was refused takes no signal until its timer's or
\* the person's try is refused too: requests on its key work while it does
\* not, such as on a model the account may not use, so each of their signals
\* would send it again (`takes_signal` in orchestrator.zig).
refusalVars == <<retold, sig_fails>>
noteVars == <<try_by, refusalVars>>

vars == <<phase, picker, funded, gen, seen, due, sig_sends, bad_signal,
          bad_timer, cancel_tried, answered_ended, account, stale, noteVars>>

Healing == Design # "current"
Blocked(w) == phase[w] = "blocked"
\* A blocked wait that takes signals, and that "Retry all affected (N)" counts.
Listening(w) == Blocked(w) /\ sig_fails[w] = 0
\* The picker a person can answer: design a only while the wait is blocked;
\* design b also while a try runs behind it.
Answerable(w) == picker[w]

Init ==
  /\ phase = [w \in Waits |-> "idle"]
  /\ picker = [w \in Waits |-> FALSE]
  /\ funded = [k \in Keys |-> FALSE]
  /\ gen = [k \in Keys |-> 0]
  /\ seen = [w \in Waits |-> 0]
  /\ due = [w \in Waits |-> FALSE]
  /\ sig_sends = [w \in Waits |-> 0]
  /\ bad_signal = FALSE
  /\ bad_timer = FALSE
  /\ cancel_tried = FALSE
  /\ answered_ended = FALSE
  /\ account = [w \in Waits |-> "own"]
  /\ stale = [w \in Waits |-> FALSE]
  /\ try_by = [w \in Waits |-> "start"]
  /\ retold = FALSE
  /\ sig_fails = [w \in Waits |-> 0]

\* The person sends a prompt; its request goes out.
Start(w) ==
  /\ phase[w] = "idle"
  /\ phase' = [phase EXCEPT ![w] = "sending"]
  /\ UNCHANGED <<picker, funded, gen, seen, due, sig_sends, bad_signal, bad_timer,
                 cancel_tried, answered_ended, account, stale, noteVars>>

\* The provider answers the try in flight. It works when the key is funded,
\* and then raises the key's signal while another wait of the key is
\* blocked, so those waits try again. Else the wait blocks and its picker
\* opens (design a) or stays open (design b); its timer starts again.
Reply(w) ==
  /\ phase[w] = "sending"
  /\ LET k == KeyOf(w)
         others == {v \in Waits : v # w /\ KeyOf(v) = k /\ Blocked(v)}
     IN IF funded[k]
        THEN /\ phase' = [phase EXCEPT ![w] = "done"]
             /\ gen' = IF Healing /\ others # {} /\ gen[k] < MaxGen
                       THEN [gen EXCEPT ![k] = gen[k] + 1] ELSE gen
             (* Design b must withdraw the picker in the same step. *)
             /\ picker' = IF Design = "b" /\ Mutant = "answer-after-done"
                          THEN picker ELSE [picker EXCEPT ![w] = FALSE]
             /\ stale' = IF Design = "b" /\ Mutant = "answer-after-done" /\ picker[w]
                         THEN [stale EXCEPT ![w] = TRUE] ELSE stale
             /\ sig_fails' = [sig_fails EXCEPT ![w] = 0]
             /\ UNCHANGED retold
        ELSE /\ phase' = [phase EXCEPT ![w] = "blocked"]
             /\ picker' = [picker EXCEPT ![w] = TRUE]
             (* The parent hears of the wait unless fx's own try failed. *)
             /\ retold' = (retold \/ (Mutant = "retell-own-try" /\ try_by[w] \in {"timer", "signal"}))
             /\ sig_fails' = [sig_fails EXCEPT ![w] = IF try_by[w] = "signal" THEN @ + 1 ELSE 0]
             /\ UNCHANGED <<gen, stale>>
  /\ due' = [due EXCEPT ![w] = FALSE]
  /\ UNCHANGED <<funded, seen, sig_sends, bad_signal, bad_timer, cancel_tried,
                 answered_ended, account, try_by>>

\* Starts a try for w, for `why`. Design a closes the picker first.
Try(w, why) ==
  /\ phase' = [phase EXCEPT ![w] = "sending"]
  /\ picker' = IF Design = "b" /\ why \in {"timer", "signal"}
               THEN picker ELSE [picker EXCEPT ![w] = FALSE]
  /\ account' = IF Mutant = "account-switch" THEN [account EXCEPT ![w] = "newest"] ELSE account
  /\ try_by' = [try_by EXCEPT ![w] = why]

\* The person picks "retry" on the picker.
PersonRetry(w) ==
  /\ Answerable(w)
  /\ answered_ended' = (answered_ended \/ phase[w] \in {"done", "cancelled"})
  /\ IF Blocked(w)
     THEN Try(w, "person")
     ELSE /\ picker' = [picker EXCEPT ![w] = FALSE]
          /\ UNCHANGED <<phase, account, try_by>>
  /\ UNCHANGED <<funded, gen, seen, due, sig_sends, bad_signal, bad_timer,
                 cancel_tried, stale, refusalVars>>

\* "Retry all affected (N)": shown while 2 or more waits of the key block.
\* It retries this wait and raises the key's signal for the others.
PersonRetryAll(w) ==
  /\ Healing
  /\ Answerable(w)
  /\ Listening(w)
  /\ Cardinality({v \in Waits : KeyOf(v) = KeyOf(w) /\ Listening(v)}) >= 2
  /\ gen[KeyOf(w)] < MaxGen
  /\ gen' = [gen EXCEPT ![KeyOf(w)] = gen[KeyOf(w)] + 1]
  /\ seen' = [seen EXCEPT ![w] = gen[KeyOf(w)] + 1]
  /\ Try(w, "person")
  /\ UNCHANGED <<funded, due, sig_sends, bad_signal, bad_timer, cancel_tried,
                 answered_ended, stale, refusalVars>>

\* The person cancels the turn from the picker, or with Esc. In design b a
\* try may be in flight; its answer is then dropped.
PersonCancel(w) ==
  /\ Answerable(w)
  /\ answered_ended' = (answered_ended \/ phase[w] \in {"done", "cancelled"})
  /\ phase' = [phase EXCEPT ![w] = IF phase[w] \in {"blocked", "sending"} THEN "cancelled" ELSE phase[w]]
  /\ picker' = [picker EXCEPT ![w] = FALSE]
  /\ UNCHANGED <<funded, gen, seen, due, sig_sends, bad_signal, bad_timer,
                 cancel_tried, account, stale, noteVars>>

\* The 5 minutes, or the reset time, pass for a blocked wait.
TimePasses(w) ==
  /\ Healing
  /\ Blocked(w)
  /\ ~due[w]
  /\ due' = [due EXCEPT ![w] = TRUE]
  /\ UNCHANGED <<phase, picker, funded, gen, seen, sig_sends, bad_signal,
                 bad_timer, cancel_tried, answered_ended, account, stale, noteVars>>

\* The timer tries the wait again.
TimerFires(w) ==
  /\ Healing
  /\ Blocked(w) \/ (Mutant = "cancelled-resend" /\ phase[w] = "cancelled")
  /\ due[w] \/ Mutant = "no-interval"
  /\ bad_timer' = (bad_timer \/ ~due[w])
  /\ cancel_tried' = (cancel_tried \/ phase[w] = "cancelled")
  /\ due' = [due EXCEPT ![w] = FALSE]
  /\ Try(w, "timer")
  /\ UNCHANGED <<funded, gen, seen, sig_sends, bad_signal, answered_ended, stale, refusalVars>>

\* A wait reads its key's signal and tries again, once for each signal.
SignalSeen(w) ==
  /\ Healing
  /\ Blocked(w)
  /\ (sig_fails[w] = 0 \/ Mutant = "signal-storm")
  /\ \E k \in Keys :
       /\ (k = KeyOf(w) \/ Mutant = "signal-any-key")
       /\ gen[k] > seen[w]
       /\ bad_signal' = (bad_signal \/ k # KeyOf(w))
       /\ seen' = IF Mutant = "resend-twice" THEN seen ELSE [seen EXCEPT ![w] = gen[k]]
  /\ sig_sends' = [sig_sends EXCEPT ![w] = sig_sends[w] + 1]
  /\ Try(w, "signal")
  /\ UNCHANGED <<funded, gen, due, bad_timer, cancel_tried, answered_ended, stale, refusalVars>>

\* The billing source works again: credits added, a budget raised or reset,
\* a plan limit reset. With hazards, it can also run out again.
Fund(k) ==
  /\ ~funded[k]
  /\ funded' = [funded EXCEPT ![k] = TRUE]
  /\ UNCHANGED <<phase, picker, gen, seen, due, sig_sends, bad_signal,
                 bad_timer, cancel_tried, answered_ended, account, stale, noteVars>>

Unfund(k) ==
  /\ Hazards = "all"
  /\ funded[k]
  /\ funded' = [funded EXCEPT ![k] = FALSE]
  /\ UNCHANGED <<phase, picker, gen, seen, due, sig_sends, bad_signal,
                 bad_timer, cancel_tried, answered_ended, account, stale, noteVars>>

\* Every wait ended: nothing more to do.
Finished == \A w \in Waits : phase[w] \in {"done", "cancelled"}
Rest == Finished /\ UNCHANGED vars

Next ==
  \/ \E w \in Waits :
       \/ Start(w) \/ Reply(w) \/ PersonRetry(w) \/ PersonRetryAll(w)
       \/ PersonCancel(w) \/ TimePasses(w) \/ TimerFires(w) \/ SignalSeen(w)
  \/ \E k \in Keys : Fund(k) \/ Unfund(k)
  \/ Rest

\* The person may never answer. The provider answers, time passes, timers
\* fire, and signals are read. A key that is funded for good stays funded
\* (`Unfund` is not fair).
Fairness ==
  /\ \A w \in Waits : WF_vars(Reply(w)) /\ WF_vars(TimePasses(w))
                      /\ WF_vars(TimerFires(w)) /\ WF_vars(SignalSeen(w))
                      /\ WF_vars(Start(w))
  /\ \A k \in Keys : WF_vars(Fund(k))

Spec == Init /\ [][Next]_vars /\ Fairness

TypeOK ==
  /\ phase \in [Waits -> Phases]
  /\ picker \in [Waits -> BOOLEAN]
  /\ funded \in [Keys -> BOOLEAN]
  /\ gen \in [Keys -> 0..MaxGen]
  /\ seen \in [Waits -> 0..MaxGen]
  /\ due \in [Waits -> BOOLEAN]
  /\ sig_sends \in [Waits -> Nat]
  /\ account \in [Waits -> {"own", "newest"}]
  /\ try_by \in [Waits -> {"start", "person", "timer", "signal"}]
  /\ retold \in BOOLEAN
  /\ sig_fails \in [Waits -> 0..MaxGen]

\* A signal moves only the waits of its own key.
OnlyMatching == ~bad_signal

\* A wait tries again at most once for each signal of its key.
OncePerSignal == \A w \in Waits : sig_sends[w] <= gen[KeyOf(w)]

\* A cancelled wait never tries again.
NoCancelledResend == ~cancel_tried

\* A timer tries only when its time came: never a retry storm.
BoundedRate == ~bad_timer

\* A person's answer never meets a wait that already ended.
NoAnswerToEnded == ~answered_ended

\* Every try uses the wait's own account and team.
SameAccount == \A w \in Waits : account[w] = "own"

\* A refusal of fx's own try is the wait the parent heard of: it tells the
\* parent nothing new, so the parent runs no turn for it.
ParentToldOnce == ~retold

\* A wait takes no signal after its signal's try was refused, until another
\* try of its own is refused: no request on its key drives it in a loop.
SignalTriesBounded == \A w \in Waits : sig_fails[w] <= 1

\* A picker shows only for a wait that has not ended.
PickerOnlyWhileWaiting == \A w \in Waits : picker[w] => phase[w] \in {"blocked", "sending"}

\* Once a key is funded for good, each of its waits ends without the person.
Heals == \A w \in Waits : (<>[]funded[KeyOf(w)]) => <>(phase[w] \in {"done", "cancelled"})
=============================================================================
