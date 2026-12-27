---------------------------- MODULE CacheWarming ----------------------------
(***************************************************************************)
(* Claude cache warming (src/core/agent/runtime/cache_warming.zig and the  *)
(* warmer in cache_warmer.zig). Anthropic keeps a prompt cache entry for   *)
(* TTL after the start of the newest request that read or wrote it. While *)
(* fx waits for the user, or for a long tool run, the warmer resends the   *)
(* last real request with a one-token reply just before the entry expires, *)
(* so the next real request reads the conversation instead of writing it   *)
(* again. Pings stop Cap after the real request that armed them.           *)
(*                                                                         *)
(* Time is a discrete clock. Every age counts ticks since an event and     *)
(* saturates, so the state space is finite. The planner is armed by a      *)
(* completed real request and disarmed by the next send, a session change, *)
(* or shutdown. It wakes at the planned time; a wake can come late after   *)
(* the machine sleeps. The provider side is the entry's age: it is alive   *)
(* while cacheAge < TTL, a request that starts on a live entry refreshes   *)
(* it, and the provider may evict it early. A ping's answer can take up to *)
(* SlowPing ticks, as on a large context; fx gives up on it at MaxPing.    *)
(* The gateway can refuse a ping's credential with 401, which touches no   *)
(* entry; fx then sends it once more with the login another fx stored, but *)
(* only for the request it still holds and before the late cutoff.         *)
(*                                                                         *)
(* Bug plants one defect for the mutation configs:                         *)
(*   ping_at_ttl        pings when the entry expires, not before           *)
(*   no_cap             keeps pinging past Cap                             *)
(*   no_late_check      pings after a sleep that outlived the entry        *)
(*   stale_finish       applies a ping's answer after the session moved on *)
(*   ping_while_sending wakes and pings while a real request is out        *)
(*   no_shutdown_cancel leaves a ping running after shutdown               *)
(*   resend_stale       resends a refused ping after the session moved on  *)
(*   resend_late        resends a refused ping past the late cutoff        *)
(*   rearm_after_reset  arms a send that started before Reset or Cancel    *)
(*   no_cancel_inflight fails to mark an in-flight ping canceled on Cancel *)
(*   free_while_sending drops awake while a real request is still sending  *)
(*   keep_every_copy    leaks a body copy on each Complete arm             *)
(*   free_sending_body  frees a detached body while a ping still sends it  *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS
    TTL,       \* the entry's lifetime, in ticks
    Cap,       \* pings stop this long after the real request that armed them
    MaxSend,   \* ticks a real request may stay on the wire
    MaxSleep,  \* the longest the machine sleeps at once
    MaxPing,   \* ticks fx waits for a ping's answer before it counts as failed
    SlowPing,  \* ticks the provider may take to answer a ping that reads the entry
    Bug

ASSUME /\ TTL \in 10..40 /\ Cap \in TTL..(4 * TTL)
       /\ MaxSend \in 1..TTL /\ MaxSleep \in 2..(2 * TTL)
       /\ MaxPing \in 1..(TTL \div 2) /\ SlowPing \in 1..(TTL \div 2)

\* cache_warming.zig Timing: ping a tenth of the lifetime before expiry, and
\* give up on a wake later than half the remaining margin.
Interval == IF Bug = "ping_at_ttl" THEN TTL ELSE TTL - TTL \div 10
Late == (TTL - (TTL - TTL \div 10)) \div 2
MaxPings == Cap \div (TTL - TTL \div 10)

Stops == {"none", "disarmed", "cap", "late", "failed", "missed"}

VARIABLES
    awake,      \* the session is open
    sending,    \* a real request is on the wire
    sendAge,    \* ticks since it started
    armed,      \* the planner holds a request to keep warm
    touchAge,   \* ticks since the start of the newest request the planner
                \* knows touched the entry (the armed request or an answered ping)
    reqAge,     \* ticks since the armed real request started
    pings,      \* pings since the planner was armed
    inflight,   \* a ping is on the wire
    pingAge,    \* ticks since it started
    pingStale,  \* the planner was disarmed or re-armed since it started
    pingHit,    \* it started on a live entry
    cacheAge,   \* ticks since the provider last refreshed the entry
    slept,      \* the machine slept since the planner's last touch
    evicted,    \* the provider evicted the entry since the planner's last touch
    stopped,    \* why the planner last stopped
    staleStop,  \* the planner stopped on the answer of a stale ping
    writes,     \* pings that started on an expired entry without an eviction
    timedOut,   \* fx gave up on a current ping the provider was still answering
    pingRefused,\* the gateway refused the ping's credential; it touched no entry
    staleResend,\* fx resent a refused ping after the session moved on
    sendStale,  \* Reset or Cancel occurred while the current send was in flight
    pingCanceled,\* Cancel marked the in-flight ping's Snapshot.cancel flag
    staleArm,   \* a stale send armed the planner after Reset or Cancel
    uncanceledPing, \* Cancel left an in-flight ping without Snapshot.cancel set
    sendBody,   \* orchestrator holds owned prepared_request_body for sending
    armedBody,  \* Warmer.armed owns a snapshot body
    staleBodies,\* Warmer.sending holds a detached body distinct from armed
    leakedBodies,\* leaked body copies under keep_every_copy
    uafBody     \* detached body freed while an in-flight ping still read it

vars == <<awake, sending, sendAge, armed, touchAge, reqAge, pings, inflight,
          pingAge, pingStale, pingHit, cacheAge, slept, evicted, stopped,
          staleStop, writes, timedOut, pingRefused, staleResend, sendStale,
          pingCanceled, staleArm, uncanceledPing, sendBody, armedBody,
          staleBodies, leakedBodies, uafBody>>

Sat(n, max) == IF n > max THEN max ELSE n
Alive == cacheAge < TTL
bodyVars == <<sendBody, armedBody, staleBodies, leakedBodies, uafBody>>

DetachArmed ==
    /\ armedBody' = 0
    /\ IF armedBody = 1 /\ inflight /\ ~pingStale
       THEN IF Bug = "free_sending_body"
            THEN staleBodies' = 0 /\ uafBody' = TRUE
            ELSE staleBodies' = 1 /\ UNCHANGED uafBody
       ELSE UNCHANGED <<staleBodies, uafBody>>

TypeOK ==
    /\ awake \in BOOLEAN /\ sending \in BOOLEAN /\ sendAge \in 0..(TTL + 1)
    /\ armed \in BOOLEAN /\ touchAge \in 0..(TTL + 1) /\ reqAge \in 0..(Cap + TTL + 1)
    /\ pings \in 0..(MaxPings + 2) /\ inflight \in BOOLEAN /\ pingAge \in 0..MaxPing
    /\ pingStale \in BOOLEAN /\ pingHit \in BOOLEAN /\ cacheAge \in 0..TTL
    /\ slept \in BOOLEAN /\ evicted \in BOOLEAN /\ stopped \in Stops
    /\ staleStop \in BOOLEAN /\ writes \in 0..1 /\ timedOut \in BOOLEAN
    /\ pingRefused \in BOOLEAN /\ staleResend \in BOOLEAN
    /\ sendStale \in BOOLEAN /\ pingCanceled \in BOOLEAN
    /\ staleArm \in BOOLEAN /\ uncanceledPing \in BOOLEAN
    /\ sendBody \in 0..1 /\ armedBody \in 0..1 /\ staleBodies \in 0..1
    /\ leakedBodies \in 0..2 /\ uafBody \in BOOLEAN

Init ==
    /\ awake = TRUE /\ sending = FALSE /\ sendAge = 0
    /\ armed = FALSE /\ touchAge = 0 /\ reqAge = 0 /\ pings = 0
    /\ inflight = FALSE /\ pingAge = 0 /\ pingStale = FALSE /\ pingHit = FALSE
    /\ cacheAge = TTL /\ slept = FALSE /\ evicted = FALSE
    /\ stopped = "none" /\ staleStop = FALSE /\ writes = 0 /\ timedOut = FALSE
    /\ pingRefused = FALSE /\ staleResend = FALSE
    /\ sendStale = FALSE /\ pingCanceled = FALSE
    /\ staleArm = FALSE /\ uncanceledPing = FALSE
    /\ sendBody = 0 /\ armedBody = 0 /\ staleBodies = 0
    /\ leakedBodies = 0 /\ uafBody = FALSE

\* After an arm or an answered ping, the planner plans its next ping. A ping
\* that would start past Cap is never planned (cache_warming.zig next).
PastCap(touch, req) == Bug # "no_cap" /\ (req - touch) + Interval > Cap

\* --- the user and the agent loop ---------------------------------------

\* A real request goes out: the planner is disarmed first, and the request
\* refreshes or rewrites the entry at its start.
Send ==
    /\ awake /\ ~sending
    /\ sending' = TRUE /\ sendAge' = 0 /\ sendStale' = FALSE /\ sendBody' = 1
    /\ armed' = FALSE /\ DetachArmed
    /\ stopped' = IF armed THEN "disarmed" ELSE stopped
    /\ pingStale' = (inflight \/ pingStale)
    /\ cacheAge' = 0 /\ evicted' = FALSE
    /\ UNCHANGED <<awake, touchAge, reqAge, pings, inflight, pingAge, pingHit,
                   slept, staleStop, writes, timedOut, pingRefused, staleResend,
                   pingCanceled, staleArm, uncanceledPing, leakedBodies>>

\* It completes: the planner is armed with the request's start time unless
\* Reset or Cancel invalidated its epoch while it was in flight.
Complete ==
    /\ sending
    /\ sending' = FALSE /\ sendStale' = FALSE /\ sendBody' = 0
    /\ IF sendStale /\ Bug # "rearm_after_reset"
       THEN UNCHANGED <<armed, touchAge, reqAge, pings, stopped, slept,
                       staleStop, pingStale, staleArm, armedBody, leakedBodies>>
       ELSE /\ IF PastCap(sendAge, sendAge) \/ sendAge > Interval + Late
               THEN /\ armed' = FALSE
                    /\ stopped' = IF sendAge > Interval + Late THEN "late" ELSE "cap"
               ELSE /\ armed' = TRUE /\ stopped' = "none"
            /\ armedBody' = IF armed' THEN 1 ELSE 0
            /\ leakedBodies' = IF Bug = "keep_every_copy" /\ (armed' \/ armedBody = 1)
                               THEN Sat(leakedBodies + 1, 2) ELSE leakedBodies
            /\ touchAge' = sendAge /\ reqAge' = sendAge /\ pings' = 0
            /\ pingStale' = (inflight \/ pingStale)
            \* the touch is the request's start, so an eviction while it streamed stays
            /\ slept' = FALSE /\ staleStop' = FALSE
            /\ staleArm' = (staleArm \/ sendStale)
    /\ UNCHANGED <<awake, sendAge, inflight, pingAge, pingHit, cacheAge, evicted,
                   writes, timedOut, pingRefused, staleResend, pingCanceled,
                   uncanceledPing, staleBodies, uafBody>>

\* It fails: nothing is armed.
Fail ==
    /\ sending
    /\ sending' = FALSE /\ sendStale' = FALSE /\ sendBody' = 0
    /\ UNCHANGED <<awake, sendAge, armed, touchAge, reqAge, pings, inflight,
                   pingAge, pingStale, pingHit, cacheAge, slept, evicted,
                   stopped, staleStop, writes, timedOut, pingRefused, staleResend,
                   pingCanceled, staleArm, uncanceledPing,
                   armedBody, staleBodies, leakedBodies, uafBody>>

\* Turn settings changed (model, effort, fast, ultrafast): soft invalidation
\* disarms and advances epoch so a running send cannot re-arm.
Reset ==
    /\ awake /\ (armed \/ (sending /\ ~sendStale) \/ (inflight /\ ~pingStale))
    /\ armed' = FALSE /\ DetachArmed
    /\ stopped' = IF armed THEN "disarmed" ELSE stopped
    /\ pingStale' = (inflight \/ pingStale)
    /\ sendStale' = (sending \/ sendStale)
    /\ UNCHANGED <<awake, sending, sendAge, touchAge, reqAge, pings, inflight,
                   pingAge, pingHit, cacheAge, slept, evicted, staleStop, writes,
                   timedOut, pingRefused, staleResend, pingCanceled, staleArm,
                   uncanceledPing, sendBody, leakedBodies>>

\* Auth or route changed: invalidates epoch and cancels any in-flight ping
\* through its Snapshot.cancel without freeing the warmer (awake stays TRUE).
Cancel ==
    /\ awake /\ (armed \/ (sending /\ ~sendStale) \/ (inflight /\ (~pingStale \/ ~pingCanceled)))
    /\ awake' = IF Bug = "free_while_sending" /\ sending THEN FALSE ELSE awake
    /\ armed' = FALSE /\ DetachArmed
    /\ stopped' = IF armed THEN "disarmed" ELSE stopped
    /\ pingStale' = (inflight \/ pingStale)
    /\ sendStale' = (sending \/ sendStale)
    /\ pingCanceled' = (inflight /\ (pingCanceled \/ Bug # "no_cancel_inflight"))
    /\ uncanceledPing' = (uncanceledPing \/ (inflight /\ ~pingCanceled'))
    /\ UNCHANGED <<sending, sendAge, touchAge, reqAge, pings, inflight,
                   pingAge, pingHit, cacheAge, slept, evicted, staleStop, writes,
                   timedOut, pingRefused, staleResend, staleArm,
                   sendBody, leakedBodies>>

\* fx closes the session: the warmer cancels its ping and stops.
Shutdown ==
    /\ awake
    /\ awake' = FALSE /\ armed' = FALSE /\ sending' = FALSE /\ sendStale' = FALSE
    /\ sendBody' = 0 /\ armedBody' = 0
    /\ inflight' = (Bug = "no_shutdown_cancel" /\ inflight)
    /\ staleBodies' = IF Bug = "no_shutdown_cancel" /\ inflight
                      THEN (IF staleBodies = 1 \/ (armedBody = 1 /\ ~pingStale) THEN 1 ELSE 0)
                      ELSE 0
    /\ pingCanceled' = (inflight' /\ pingCanceled)
    /\ stopped' = IF armed THEN "disarmed" ELSE stopped
    /\ UNCHANGED <<sendAge, touchAge, reqAge, pings, pingAge, pingStale,
                   pingHit, cacheAge, slept, evicted, staleStop, writes,
                   timedOut, pingRefused, staleResend, staleArm, uncanceledPing,
                   leakedBodies, uafBody>>

\* --- the planner ------------------------------------------------------

\* The timer fires at the planned time, or later after a sleep.
CanWake ==
    /\ awake /\ ~inflight /\ touchAge >= Interval
    /\ (armed \/ (Bug = "ping_while_sending" /\ sending))

Wake ==
    /\ CanWake
    /\ IF touchAge > Interval + Late /\ Bug # "no_late_check"
       THEN /\ armed' = FALSE /\ armedBody' = 0 /\ stopped' = "late"
            /\ UNCHANGED <<inflight, pingAge, pingStale, pingHit, pings, cacheAge,
                           writes, slept, evicted, pingRefused, pingCanceled>>
       ELSE /\ inflight' = TRUE /\ pingAge' = 0 /\ pingStale' = FALSE /\ pingCanceled' = FALSE
            /\ pings' = Sat(pings + 1, MaxPings + 2)
            /\ \E refused \in BOOLEAN :
                 /\ pingRefused' = refused
                 /\ IF refused
                    \* a refused ping reaches no entry
                    THEN /\ pingHit' = FALSE
                         /\ UNCHANGED <<cacheAge, writes, slept, evicted>>
                    ELSE /\ pingHit' = Alive
                         \* the provider refreshes a live entry, or rewrites an expired one
                         /\ cacheAge' = 0
                         /\ writes' = IF ~Alive /\ ~evicted THEN 1 ELSE writes
                         \* the ping touches the entry at its start
                         /\ slept' = FALSE /\ evicted' = FALSE
            /\ UNCHANGED <<armed, armedBody, stopped>>
    /\ UNCHANGED <<awake, sending, sendAge, touchAge, reqAge, staleStop, timedOut,
                   staleResend, sendStale, staleArm, uncanceledPing,
                   sendBody, staleBodies, leakedBodies, uafBody>>

\* The ping's answer, which the provider gives within SlowPing; a refusal
\* can come at any time before the deadline and counts as a failure. A stale
\* answer changes nothing the planner holds.
Answer(outcome) ==
    /\ inflight /\ (pingRefused \/ pingAge <= SlowPing)
    /\ outcome \in (IF pingRefused THEN {"failed"}
                    ELSE IF pingHit THEN {"read", "failed"} ELSE {"missed", "failed"})
    /\ inflight' = FALSE /\ pingRefused' = FALSE /\ pingCanceled' = FALSE
    /\ staleBodies' = 0
    /\ IF pingStale /\ Bug # "stale_finish"
       THEN UNCHANGED <<armed, touchAge, stopped, staleStop>>
       ELSE IF outcome = "read"
            THEN /\ touchAge' = pingAge
                 /\ IF armed /\ PastCap(pingAge, reqAge)
                    THEN armed' = FALSE /\ stopped' = "cap"
                    ELSE UNCHANGED <<armed, stopped>>
                 /\ UNCHANGED staleStop
            ELSE /\ armed' = FALSE
                 /\ stopped' = IF armed \/ pingStale THEN outcome ELSE stopped
                 /\ staleStop' = (pingStale /\ armed)
                 /\ UNCHANGED touchAge
    /\ armedBody' = IF armed' THEN 1 ELSE 0
    /\ UNCHANGED <<awake, sending, sendAge, reqAge, pings, pingAge, pingStale,
                   pingHit, cacheAge, slept, evicted, writes, timedOut, staleResend,
                   sendStale, staleArm, uncanceledPing,
                   sendBody, leakedBodies, uafBody>>

\* fx sends a refused ping once more with the login another fx stored
\* (cache_warming.zig resend). The resend is the ping now: it touches the
\* entry at its start and has its own deadline. Only a request the planner
\* still holds, before the late cutoff, is resent; a refused ping that is not
\* resent fails (Answer).
ResendAllowed ==
    /\ ~pingCanceled
    /\ (Bug = "resend_stale" \/ (armed /\ ~pingStale))
    /\ (Bug = "resend_late" \/ touchAge <= Interval + Late)

Resend ==
    /\ awake /\ inflight /\ pingRefused /\ ResendAllowed
    /\ pingRefused' = FALSE /\ pingAge' = 0 /\ pingHit' = Alive
    /\ cacheAge' = 0
    /\ writes' = IF ~Alive /\ ~evicted THEN 1 ELSE writes
    /\ slept' = FALSE /\ evicted' = FALSE
    /\ staleResend' = (staleResend \/ pingStale \/ ~armed)
    /\ UNCHANGED <<awake, sending, sendAge, armed, touchAge, reqAge, pings,
                   inflight, pingStale, stopped, staleStop, timedOut,
                   sendStale, pingCanceled, staleArm, uncanceledPing,
                   sendBody, armedBody, staleBodies, leakedBodies, uafBody>>

\* fx stops waiting for a ping at MaxPing (max_ping_ms in cache_warmer.zig)
\* and steps the planner as if the ping failed.
PingTimeout ==
    /\ inflight /\ pingAge = MaxPing
    /\ inflight' = FALSE /\ pingRefused' = FALSE /\ pingCanceled' = FALSE
    /\ staleBodies' = 0
    /\ timedOut' = (timedOut \/ (~pingStale /\ ~pingRefused /\ pingAge <= SlowPing))
    /\ IF pingStale /\ Bug # "stale_finish"
       THEN UNCHANGED <<armed, stopped, staleStop>>
       ELSE /\ armed' = FALSE
            /\ stopped' = IF armed \/ pingStale THEN "failed" ELSE stopped
            /\ staleStop' = (pingStale /\ armed)
    /\ armedBody' = IF armed' THEN 1 ELSE 0
    /\ UNCHANGED <<awake, sending, sendAge, touchAge, reqAge, pings, pingAge,
                   pingStale, pingHit, cacheAge, slept, evicted, writes, staleResend,
                   sendStale, staleArm, uncanceledPing,
                   sendBody, leakedBodies, uafBody>>

\* --- the world --------------------------------------------------------

\* The planner's timer, the ping's answer, and a real request's answer are
\* due: time does not pass them (the deadlines in cache_warmer.zig).
Urgent ==
    \/ CanWake
    \/ (inflight /\ (pingAge = MaxPing \/ (pingAge = SlowPing /\ ~pingRefused)))
    \/ (sending /\ sendAge = MaxSend)

Age(d) ==
    /\ touchAge' = Sat(touchAge + d, TTL + 1)
    /\ reqAge' = Sat(reqAge + d, Cap + TTL + 1)
    /\ sendAge' = IF sending THEN Sat(sendAge + d, TTL + 1) ELSE sendAge
    /\ pingAge' = IF inflight THEN Sat(pingAge + d, MaxPing) ELSE pingAge
    /\ cacheAge' = Sat(cacheAge + d, TTL)

Tick ==
    /\ awake /\ ~Urgent
    /\ Age(1)
    /\ UNCHANGED <<awake, sending, armed, pings, inflight, pingStale, pingHit,
                   slept, evicted, stopped, staleStop, writes, timedOut, pingRefused,
                   staleResend, sendStale, pingCanceled, staleArm, uncanceledPing, bodyVars>>

\* The machine sleeps: no timer fires and nothing answers meanwhile.
Sleep ==
    /\ awake /\ ~inflight /\ ~sending
    /\ \E d \in 2..MaxSleep : Age(d)
    /\ slept' = TRUE
    /\ UNCHANGED <<awake, sending, armed, pings, inflight, pingStale, pingHit,
                   evicted, stopped, staleStop, writes, timedOut, pingRefused,
                   staleResend, sendStale, pingCanceled, staleArm, uncanceledPing, bodyVars>>

\* The provider drops the entry early.
Evict ==
    /\ awake /\ Alive
    /\ cacheAge' = TTL /\ evicted' = TRUE
    /\ UNCHANGED <<awake, sending, sendAge, armed, touchAge, reqAge, pings,
                   inflight, pingAge, pingStale, pingHit, slept, stopped,
                   staleStop, writes, timedOut, pingRefused, staleResend,
                   sendStale, pingCanceled, staleArm, uncanceledPing, bodyVars>>

\* A closed session stays closed.
Closed == ~awake /\ UNCHANGED vars

Next ==
    \/ Send \/ Complete \/ Fail \/ Reset \/ Cancel \/ Shutdown
    \/ Wake \/ \E o \in {"read", "missed", "failed"} : Answer(o) \/ Resend \/ PingTimeout
    \/ Tick \/ Sleep \/ Evict \/ Closed

Spec == Init /\ [][Next]_vars

\* --- what must hold ---------------------------------------------------

\* A ping never starts on an entry the provider did not evict early: every
\* ping is a cheap read, never a full write.
NoWritingPing == writes = 0

\* While armed, and unless the machine slept, the provider evicted it, or the
\* gateway refused the ping's credential, the entry is alive: the pings come
\* in time.
KeepsAlive == (armed /\ ~slept /\ ~evicted /\ ~(inflight /\ pingRefused /\ ~pingStale)) => Alive

\* Pings start only within Cap of the real request that armed them.
PingWithinCap == [][Wake /\ inflight' => reqAge <= Cap]_vars

\* No more pings per arm than Cap allows.
PingsBounded == pings <= MaxPings

\* A ping never overlaps a real request the planner was disarmed for.
NoPingWhileSending == (inflight /\ ~pingStale) => ~sending

\* After shutdown nothing is armed and no ping is on the wire.
NoPingAfterShutdown == ~awake => (~armed /\ ~inflight)

\* A stale ping's failure never stops the warming of a newer request.
NoStaleStop == ~staleStop

\* fx never gives up on a ping the provider would still answer: a slow ping
\* on a large context keeps warming going.
NoDeadlineOnLivePing == ~timedOut

\* A refused ping goes out again only for the request the planner still holds.
NoStaleResend == ~staleResend

\* A real request that started before Reset or Cancel never arms the planner.
NoStaleArm == ~staleArm

\* Cancel never leaves an in-flight ping without Snapshot.cancel set.
NoUncanceledInflight == ~uncanceledPing

\* The warmer stays alive while a real request is still sending.
NoUseAfterFree == sending => awake

\* Body ownership: at most 1 armed body always, <= 1 total normally, and <= 2
\* transiently only when a stale in-flight ping overlaps a newly armed snapshot.
warmerBodies == armedBody + staleBodies + leakedBodies

BoundedWarmerBodies ==
    warmerBodies <= (IF armed THEN 1 ELSE 0) + (IF inflight /\ (pingStale \/ ~armed) THEN 1 ELSE 0)

NoBodyLeak ==
    leakedBodies = 0 /\ ((~awake /\ ~inflight) => (sendBody = 0 /\ warmerBodies = 0))

NoBodyUAF ==
    ~uafBody /\ (armed => armedBody = 1) /\ (inflight => (IF pingStale THEN staleBodies = 1 ELSE (armedBody = 1 \/ ~armed)))

=============================================================================
