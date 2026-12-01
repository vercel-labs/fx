---------------------------- MODULE ConfiguredAuth ----------------------------
(***************************************************************************)
(* Models the `command` auth type of a custom model connection,            *)
(* "auth": {"type": "command", "command": [...]}, in                       *)
(* src/core/auth/command_token.zig, src/core/auth/command_auth.zig,        *)
(* src/core/auth/command_helper.zig, and                                   *)
(* src/gateway/configured_transport.zig.                                   *)
(*                                                                         *)
(* A connection's helper program prints a token, and the connection's      *)
(* requests send it. The server takes only tokens printed since it last    *)
(* revoked them, and fx learns when a cached token passes the expiry its   *)
(* helper printed. Requests run at once: r1 and r2 on connection c1, and   *)
(* r3, when Requests holds it, on c2.                                      *)
(*                                                                         *)
(* Design "a" runs the helper once for every request and caches nothing.   *)
(* Design "b" keeps each connection's token in memory, runs at most one    *)
(* helper per connection at a time, and gives every request that waits on  *)
(* a run the token it prints. In both designs fx's deadline stops a helper *)
(* that hangs, and cancelling the last request that waits on a run stops   *)
(* the run.                                                                *)
(*                                                                         *)
(* A 401 is handled in two places, as in fx. The transport drops the       *)
(* refused token from the connection's cache. The agent's replay decision  *)
(* (src/core/auth/auth_transition.zig decideAuthReplay) sends the request  *)
(* once more as a new attempt, and that attempt asks for a token the way a *)
(* new request does: phase "replay", then Replay.                          *)
(*                                                                         *)
(* Bug plants one defect; check.sh names the rule that must catch each.    *)
(* "none" is the design. "today" is fx before the change: a connection     *)
(* sends the same token from an environment variable and gives up on the   *)
(* first 401. Nonideal turns on the bad events: revoked and expired        *)
(* tokens, failing helpers, and cancels.                                   *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

\* Exits turns on the one-way shutdown step. It multiplies the state space, so a
\* config that checks token generations and not shutdown turns it off.
\* Awaits turns on the window in which a new run waits for the task a stopped run
\* left, and the shutdown that waits for that task. It turns the state space up
\* too, so only the configs that check those steps turn it on.
CONSTANTS Requests, MaxGen, Design, Bug, Nonideal, Exits, Awaits

Conns == {"c1", "c2"}
ConnOf(r) == IF r = "r3" THEN "c2" ELSE "c1"
Owners == Requests \cup Conns
\* Who owns the helper run a request waits on: the request itself in design
\* "a", its connection in design "b".
Owner(r) == IF Design = "a" THEN r ELSE ConnOf(r)
ConnOfOwner(o) == IF o \in Conns THEN o ELSE ConnOf(o)

Tokens == [conn: Conns, gen: 1..MaxGen]
NoToken == [conn |-> "none", gen |-> 0]
Phases == {"idle", "waiting", "woken", "starting", "sending", "replay", "done", "failed", "cancelled"}
Reasons == {"none", "helper", "rejected", "cancelled", "lost"}
\* Two runs at once can only happen under the no_single_flight defect.
MaxRuns == 2

ASSUME Requests \subseteq {"r1", "r2", "r3"} /\ Requests # {}
ASSUME MaxGen \in Nat /\ MaxGen >= 1
ASSUME Design \in {"a", "b"}
ASSUME Bug \in {"none", "today", "no_single_flight", "refresh_loop",
                "resend_same", "send_expired", "no_deadline", "orphan_helper",
                "shared_cache", "silent_failure", "stale_collect",
                "rejoin_no_run", "shutdown_race", "shutdown_keeps_run",
                "collect_expired", "today_await", "commit_no_recheck",
                "shutdown_no_wait"}
ASSUME Nonideal \in BOOLEAN
ASSUME Exits \in BOOLEAN
ASSUME Awaits \in BOOLEAN

VARIABLES
    phase,        \* each request: idle, waiting for a token, sending, or ended
    reason,       \* why an ended request ended
    used,         \* the token each request sends, or NoToken
    rejected,     \* the token the server refused for each request, or NoToken
    refreshes,    \* how many times each request ran the helper after a 401
    cache,        \* design "b": the token fx holds for each connection
    expired,      \* tokens fx knows have passed their expiry
    runs,         \* helper runs in flight for each owner
    issued,       \* the newest token generation each connection's helper printed
    valid_from,   \* the oldest generation each connection's server still takes
    sent_expired, \* whether a request ever sent a token fx knew had expired
    closing,      \* fx is exiting: no helper run may start from now on
    winding,      \* per connection: a stopped run's task is still running (Awaits)
    done          \* shutdown has returned (Awaits)

vars == <<phase, reason, used, rejected, refreshes, cache, expired, runs,
          issued, valid_from, sent_expired, closing, winding, done>>

TypeOK ==
    /\ phase \in [Requests -> Phases]
    /\ reason \in [Requests -> Reasons]
    /\ used \in [Requests -> Tokens \cup {NoToken}]
    /\ rejected \in [Requests -> Tokens \cup {NoToken}]
    /\ refreshes \in [Requests -> 0..2]
    /\ cache \in [Conns -> Tokens \cup {NoToken}]
    /\ expired \subseteq Tokens
    /\ runs \in [Owners -> 0..MaxRuns]
    /\ issued \in [Conns -> 0..MaxGen]
    /\ valid_from \in [Conns -> 1..(MaxGen + 1)]
    /\ sent_expired \in BOOLEAN
    /\ closing \in BOOLEAN
    /\ winding \in [Conns -> BOOLEAN]
    /\ done \in BOOLEAN

Init ==
    /\ phase = [r \in Requests |-> "idle"]
    /\ reason = [r \in Requests |-> "none"]
    /\ used = [r \in Requests |-> NoToken]
    /\ rejected = [r \in Requests |-> NoToken]
    /\ refreshes = [r \in Requests |-> 0]
    /\ cache = [c \in Conns |-> NoToken]
    /\ expired = {}
    /\ runs = [o \in Owners |-> 0]
    /\ issued = [c \in Conns |-> 0]
    /\ valid_from = [c \in Conns |-> 1]
    /\ sent_expired = FALSE
    /\ closing = FALSE
    /\ winding = [c \in Conns |-> FALSE]
    /\ done = FALSE

Waiters(o) == {r \in Requests : phase[r] = "waiting" /\ Owner(r) = o}

\* The request that started a run and now awaits the task a stopped run left.
\* It counts for the run, but no helper runs for it yet, so the run cannot print.
Pending(o) == {r \in Requests : phase[r] = "starting" /\ Owner(r) = o}

\* The token fx holds for a request's connection.
Cached(r) == IF Bug = "shared_cache" THEN cache["c1"] ELSE cache[ConnOf(r)]
Usable(t) == t # NoToken /\ (t \notin expired \/ Bug = "send_expired")

\* A woken request may take the token its connection holds only while that
\* token has not expired. The planted defect collect_expired takes it anyway,
\* as waitLocked did before it re-planned on an expired token.
CollectUsable(r) == Usable(Cached(r)) \/ (Bug = "collect_expired" /\ Cached(r) # NoToken)

\* The runs after asking owner o for a token: a new run unless one runs.
WithRun(o) ==
    IF runs[o] = 0 \/ (Bug = "no_single_flight" /\ runs[o] < MaxRuns)
        THEN [runs EXCEPT ![o] = @ + 1]
        ELSE runs

\* A request asks for a token: it sends a usable cached one, or waits on a
\* helper run, starting one unless one runs.
Acquire(r) ==
    /\ IF Bug = "today"
          THEN /\ phase' = [phase EXCEPT ![r] = "sending"]
               /\ used' = [used EXCEPT ![r] = [conn |-> ConnOf(r), gen |-> 1]]
               /\ UNCHANGED <<runs, sent_expired, reason>>
       ELSE IF closing /\ Bug # "shutdown_race"
          THEN /\ phase' = [phase EXCEPT ![r] = "failed"]
               /\ reason' = [reason EXCEPT ![r] = "helper"]
               /\ UNCHANGED <<used, runs, sent_expired>>
       ELSE IF Design = "b" /\ Usable(Cached(r))
          THEN /\ phase' = [phase EXCEPT ![r] = "sending"]
               /\ used' = [used EXCEPT ![r] = Cached(r)]
               /\ sent_expired' = (sent_expired \/ Cached(r) \in expired)
               /\ UNCHANGED <<runs, reason>>
       ELSE IF Awaits /\ Design = "b" /\ runs[Owner(r)] = 0 /\ winding[ConnOf(r)]
          THEN /\ phase' = [phase EXCEPT ![r] = "starting"]
               /\ runs' = WithRun(Owner(r))
               /\ UNCHANGED <<used, reason, sent_expired>>
       ELSE /\ phase' = [phase EXCEPT ![r] = "waiting"]
            /\ runs' = WithRun(Owner(r))
            /\ UNCHANGED <<used, reason, sent_expired>>
    /\ UNCHANGED <<rejected, refreshes, cache, expired, issued, valid_from, closing, winding, done>>

\* A request needs a token.
Begin(r) == phase[r] = "idle" /\ Acquire(r)

\* The agent sends a request the server refused once more, as a new attempt.
Replay(r) == phase[r] = "replay" /\ Acquire(r)

\* A woken request takes the token its connection holds now. When a refusal or
\* an expiry has dropped that token since the run printed it, the request asks
\* again as a new request does: it joins a run or starts one, and when its
\* connection's stopped run is still winding down it takes the same Awaits
\* window as Acquire (command_auth.zig's loop re-plans through startRunLocked,
\* which awaits the old task). The planted defects stale_collect (the request
\* fails with "lost") and rejoin_no_run (it waits with no run to answer it) are
\* the two ways to get this wrong.
Collect(r) ==
    /\ phase[r] = "woken"
    /\ IF CollectUsable(r)
          THEN /\ phase' = [phase EXCEPT ![r] = "sending"]
               /\ used' = [used EXCEPT ![r] = Cached(r)]
               /\ sent_expired' = (sent_expired \/ Cached(r) \in expired)
               /\ UNCHANGED <<runs, reason>>
          ELSE IF Bug = "stale_collect"
          THEN /\ phase' = [phase EXCEPT ![r] = "failed"]
               /\ reason' = [reason EXCEPT ![r] = "lost"]
               /\ UNCHANGED <<used, runs, sent_expired>>
          ELSE IF Awaits /\ Design = "b" /\ runs[Owner(r)] = 0 /\ winding[ConnOf(r)] /\ Bug # "rejoin_no_run"
          THEN /\ phase' = [phase EXCEPT ![r] = "starting"]
               /\ runs' = WithRun(Owner(r))
               /\ UNCHANGED <<used, reason, sent_expired>>
          ELSE /\ phase' = [phase EXCEPT ![r] = "waiting"]
               /\ runs' = IF Bug = "rejoin_no_run" THEN runs ELSE WithRun(Owner(r))
               /\ UNCHANGED <<used, reason, sent_expired>>
    /\ UNCHANGED <<rejected, refreshes, cache, expired, issued, valid_from, closing, winding, done>>

\* fx begins to exit. Every helper run stops and every request that waits on a
\* run ends with "helper". A stopped run's task may still be running afterwards,
\* which winding records (Awaits). Acquire starts nothing from now on. The
\* process then ends with _exit, which runs no hook that could stop a run, so a
\* run left going (shutdown_keeps_run) outlives fx.
Shutdown ==
    /\ Nonideal
    /\ Exits
    /\ ~closing
    /\ closing' = TRUE
    /\ runs' = IF Bug = "shutdown_keeps_run" THEN runs ELSE [o \in Owners |-> 0]
    /\ winding' = [c \in Conns |-> winding[c] \/ (Awaits /\ Design = "b" /\ Waiters(c) # {})]
    /\ phase' = [r \in Requests |-> IF phase[r] \in {"waiting", "woken"} THEN "failed" ELSE phase[r]]
    /\ reason' = [r \in Requests |-> IF phase[r] \in {"waiting", "woken"} THEN "helper" ELSE reason[r]]
    /\ UNCHANGED <<used, rejected, refreshes, cache, expired, issued, valid_from, sent_expired, done>>

\* The request that started a run awaits the task a stopped run left. Once that
\* task has ended, the request takes the lock again. Unless fx has begun to
\* exit, it then waits for the run to answer. The planted defects commit_no_recheck
\* and today_await skip that check, so they start the run after shutdown, and
\* the run goes on with nothing to stop it (NoRunAfterShutdown).
Commit(r) ==
    /\ phase[r] = "starting"
    /\ ~winding[ConnOf(r)]
    /\ IF closing
          THEN /\ phase' = [phase EXCEPT ![r] = "failed"]
               /\ reason' = [reason EXCEPT ![r] = "helper"]
               /\ runs' = IF Bug \in {"commit_no_recheck", "today_await"}
                             THEN [runs EXCEPT ![Owner(r)] = @ + 1]
                             ELSE runs
          ELSE /\ phase' = [phase EXCEPT ![r] = "waiting"]
               /\ UNCHANGED <<runs, reason>>
    /\ UNCHANGED <<used, rejected, refreshes, cache, expired, issued, valid_from, sent_expired, closing, winding, done>>

\* The task of a stopped run ends: its helper has exited.
WindDown(c) ==
    /\ winding[c]
    /\ winding' = [winding EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<phase, reason, used, rejected, refreshes, cache, expired, runs, issued, valid_from, sent_expired, closing, done>>

\* Shutdown returns, and then the process may end. The fix returns only once
\* every task a stopped run left has ended and no request is still starting a
\* run. The planted defects today_await and shutdown_no_wait return at once.
FinishShutdown ==
    /\ Awaits
    /\ closing
    /\ ~done
    /\ (Bug \in {"today_await", "shutdown_no_wait"}
        \/ ((\A c \in Conns : ~winding[c]) /\ (\A r \in Requests : phase[r] # "starting")))
    /\ done' = TRUE
    /\ UNCHANGED <<phase, reason, used, rejected, refreshes, cache, expired, runs, issued, valid_from, sent_expired, closing, winding>>

\* A helper run exits 0 and prints a new token for its connection. In design
\* "a" the one request that waits on the run gets the token. In design "b"
\* every request waiting on the run wakes, and each takes the token its
\* connection holds when it wakes (Collect), as fx reads it.
HelperPrints(o) ==
    LET c == ConnOfOwner(o)
        t == [conn |-> c, gen |-> issued[c] + 1]
    IN /\ runs[o] > 0
       /\ Pending(o) = {}
       /\ issued[c] < MaxGen
       /\ issued' = [issued EXCEPT ![c] = @ + 1]
       /\ runs' = [runs EXCEPT ![o] = @ - 1]
       /\ cache' = IF Design = "b" THEN [cache EXCEPT ![c] = t] ELSE cache
       /\ phase' = [r \in Requests |-> IF r \in Waiters(o)
                                         THEN IF Design = "b" THEN "woken" ELSE "sending"
                                         ELSE phase[r]]
       /\ used' = [r \in Requests |-> IF r \in Waiters(o) /\ Design = "a" THEN t ELSE used[r]]
       /\ UNCHANGED <<reason, rejected, refreshes, expired, valid_from, sent_expired, closing, winding, done>>

\* A helper run ends without a token, and every request waiting on it fails.
EndRunFailed(o) ==
    /\ runs' = [runs EXCEPT ![o] = @ - 1]
    /\ phase' = [r \in Requests |-> IF r \in Waiters(o) THEN "failed" ELSE phase[r]]
    /\ reason' = [r \in Requests |->
                     IF r \in Waiters(o)
                         THEN IF Bug = "silent_failure" THEN "none" ELSE "helper"
                         ELSE reason[r]]
    /\ UNCHANGED <<used, rejected, refreshes, cache, expired, issued, valid_from, sent_expired, closing, winding, done>>

\* The helper exits non-zero, prints something that is not a token, or
\* prints more than fx reads.
HelperFails(o) == Nonideal /\ runs[o] > 0 /\ Pending(o) = {} /\ EndRunFailed(o)

\* fx's deadline stops a helper that has not finished.
Deadline(o) == Bug # "no_deadline" /\ runs[o] > 0 /\ Pending(o) = {} /\ EndRunFailed(o)

\* The server takes a token printed for its own connection since it last
\* revoked its tokens.
Valid(r) == used[r].conn = ConnOf(r) /\ used[r].gen >= valid_from[ConnOf(r)]

Accept(r) ==
    /\ phase[r] = "sending"
    /\ Valid(r)
    /\ phase' = [phase EXCEPT ![r] = "done"]
    /\ UNCHANGED <<reason, used, rejected, refreshes, cache, expired, runs,
                   issued, valid_from, sent_expired, closing, winding, done>>

\* The server answers 401. The transport drops the refused token when the
\* connection still holds it, on every 401; another request may already hold
\* a newer one. The replay decision allows one replay for each request.
Reject(r) ==
    LET c == ConnOf(r) IN
    /\ phase[r] = "sending"
    /\ ~Valid(r)
    /\ cache' = IF Design = "b" /\ cache[c] = used[r] /\ Bug # "resend_same"
                   THEN [cache EXCEPT ![c] = NoToken]
                   ELSE cache
    /\ IF Bug # "today" /\ (refreshes[r] = 0 \/ (Bug = "refresh_loop" /\ refreshes[r] < 2))
          THEN /\ phase' = [phase EXCEPT ![r] = "replay"]
               /\ refreshes' = [refreshes EXCEPT ![r] = @ + 1]
               /\ rejected' = [rejected EXCEPT ![r] = used[r]]
               /\ UNCHANGED reason
          ELSE /\ phase' = [phase EXCEPT ![r] = "failed"]
               /\ reason' = [reason EXCEPT ![r] =
                                IF Bug = "silent_failure" THEN "none" ELSE "rejected"]
               /\ UNCHANGED <<refreshes, rejected>>
    /\ UNCHANGED <<used, runs, expired, issued, valid_from, sent_expired, closing, winding, done>>

\* The newest token a connection may have sent: under "today", the one token
\* from its environment variable.
Newest(c) == IF Bug = "today" THEN 1 ELSE issued[c]

\* The server stops taking every token a connection has sent so far: they
\* were revoked, or expired before fx learned it.
Revoke(c) ==
    /\ Nonideal
    /\ valid_from[c] <= Newest(c)
    /\ valid_from' = [valid_from EXCEPT ![c] = Newest(c) + 1]
    /\ UNCHANGED <<phase, reason, used, rejected, refreshes, cache, expired,
                   runs, issued, sent_expired, closing, winding, done>>

\* The token fx holds for a connection passes the expiry its helper printed.
Expire(c) ==
    /\ Nonideal
    /\ cache[c] # NoToken
    /\ cache[c] \notin expired
    /\ expired' = expired \cup {cache[c]}
    /\ UNCHANGED <<phase, reason, used, rejected, refreshes, cache, runs,
                   issued, valid_from, sent_expired, closing, winding, done>>

\* The person cancels a request. Cancelling the last request that waits on
\* a run stops the helper.
Cancel(r) ==
    LET o == Owner(r)
        stops == phase[r] = "waiting" /\ Waiters(o) = {r} /\ Pending(o) = {} /\ Bug # "orphan_helper"
    IN /\ Nonideal
       /\ phase[r] \in {"waiting", "woken", "sending", "replay"}
       /\ phase' = [phase EXCEPT ![r] = "cancelled"]
       /\ reason' = [reason EXCEPT ![r] = "cancelled"]
       /\ runs' = IF stops THEN [runs EXCEPT ![o] = 0] ELSE runs
       \* A stopped run's helper dies, but its task winds down after this (Awaits).
       /\ winding' = IF stops /\ Awaits /\ Design = "b" THEN [winding EXCEPT ![ConnOf(r)] = TRUE] ELSE winding
       /\ UNCHANGED <<used, rejected, refreshes, cache, expired, issued, valid_from, sent_expired, closing, done>>

Next ==
    \/ \E r \in Requests : Begin(r) \/ Replay(r) \/ Collect(r) \/ Commit(r) \/ Accept(r) \/ Reject(r) \/ Cancel(r)
    \/ \E o \in Owners : HelperPrints(o) \/ HelperFails(o) \/ Deadline(o)
    \/ \E c \in Conns : Revoke(c) \/ Expire(c) \/ WindDown(c)
    \/ Shutdown
    \/ FinishShutdown

\* The helper itself may hang, so only fx's deadline, the server's answer and
\* the agent's replay are fair.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A o \in Owners : WF_vars(Deadline(o))
    /\ \A r \in Requests : WF_vars(Accept(r) \/ Reject(r))
    /\ \A r \in Requests : WF_vars(Replay(r))
    /\ \A r \in Requests : WF_vars(Collect(r))
    /\ \A r \in Requests : WF_vars(Commit(r))
    /\ \A c \in Conns : WF_vars(WindDown(c))

\* Every token a request sends was printed by its connection's helper.
TokenFromHelper ==
    \A r \in Requests : used[r] # NoToken => used[r].gen <= issued[used[r].conn]

\* A request sends only its own connection's token.
TokenStaysWithItsConnection ==
    \A r \in Requests : used[r] # NoToken => used[r].conn = ConnOf(r)

\* Design "b" runs at most one helper per connection at a time.
OneRunPerConnection == Design = "b" => \A c \in Conns : runs[c] <= 1

\* A request runs the helper again at most once after a 401.
RefreshCapped == \A r \in Requests : refreshes[r] <= 1

\* After a 401, a request sends a newer token than the one refused.
ResendHasNewToken ==
    \A r \in Requests :
        (phase[r] = "sending" /\ refreshes[r] > 0) => used[r].gen > rejected[r].gen

\* fx never sends a token it knows has expired.
NoExpiredTokenSent == ~sent_expired

\* A helper runs only while a request waits on it, so cancelling stops it.
NoOrphanRun == \A o \in Owners : runs[o] > 0 => (Waiters(o) \cup Pending(o)) # {}

\* A request that waits always has a run that will answer it.
WaitingHasRun == \A r \in Requests : phase[r] = "waiting" => runs[Owner(r)] > 0

\* Once fx is exiting, no helper run is in flight. The process ends with _exit,
\* so a run that outlives shutdown outlives fx.
NoRunAfterShutdown == closing => \A o \in Owners : runs[o] = 0

\* Shutdown returns only when no task a stopped run left is still running and
\* no request is still starting a run (its await has to finish first).
ShutdownWaits ==
    done => ((\A c \in Conns : ~winding[c]) /\ (\A r \in Requests : phase[r] # "starting"))

\* A failed request says why.
FailureSaysSo ==
    \A r \in Requests : phase[r] = "failed" => reason[r] \in {"helper", "rejected", "lost"}

\* A request that a run woke never fails for want of the token that run
\* printed. Another request's refusal may drop the token before the woken
\* request takes it; the request then asks again instead of failing.
NoLostDelivery == \A r \in Requests : reason[r] # "lost"

\* fx gives up on a 401 only after it tried one new token.
RejectedOnlyAfterRefresh ==
    \A r \in Requests :
        (phase[r] = "failed" /\ reason[r] = "rejected") => refreshes[r] >= 1

\* Every request that waits, sends or replays ends: done, failed with a
\* reason, or cancelled.
RequestSettles ==
    \A r \in Requests :
        phase[r] \in {"waiting", "woken", "starting", "sending", "replay"} ~> phase[r] \in {"done", "failed", "cancelled"}
=============================================================================
