---- MODULE HostSteer ----
\* A libfx host steer that no turn takes (src/protocol/spec/sh-fx.md "Steers"). A
\* steer the turn never takes, with no journal to hold it, runs in the next turn: the
\* turn that opens next joins it, ahead of anything it is sent after it opens. fx keeps
\* it in the native steering runtime (`held` in src/acp/libfx_steering.zig) and in the
\* wasm host's queue (`keepUntaken` in sdk/wasm-runtime.js). `Keep` FALSE is the history:
\* a turn's end dropped the steers it never took (`clearLocked`, and the wasm cancel's
\* `closeSteering`). `Join` FALSE is a held steer that the next turn never takes.
\* host-steer.cfg is the design. host-steer-today.cfg and host-steer-stuck.cfg plant
\* those two defects, and each must break its named invariant.
\*
\* A steer joins only a running turn. A steer sent after the turn stops is refused
\* with an error, which the SDK reports, so no steer is lost in silence.
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS Steers, Keep, Join, MaxTurns

ASSUME Keep \in BOOLEAN /\ Join \in BOOLEAN /\ MaxTurns \in Nat

VARIABLES phase, queue, held, accepted, taken, lost, turns

vars == <<phase, queue, held, accepted, taken, lost, turns>>

Range(s) == {s[i] : i \in 1..Len(s)}

Init ==
    /\ phase = "idle"
    /\ queue = <<>>
    /\ held = <<>>
    /\ accepted = {}
    /\ taken = {}
    /\ lost = {}
    /\ turns = 0

\* A turn opens. It joins the held steers ahead of anything it is sent later.
Open ==
    /\ phase # "running"
    /\ turns < MaxTurns
    /\ phase' = "running"
    /\ turns' = turns + 1
    /\ IF Join
       THEN (queue' = held \o queue /\ held' = <<>>)
       ELSE (queue' = queue /\ held' = held)
    /\ UNCHANGED <<accepted, taken, lost>>

\* A steer joins the running turn.
Accept(s) ==
    /\ phase = "running"
    /\ s \notin accepted
    /\ accepted' = accepted \cup {s}
    /\ queue' = Append(queue, s)
    /\ UNCHANGED <<phase, held, taken, lost, turns>>

\* The turn takes the first queued steer at a boundary.
Take ==
    /\ phase = "running"
    /\ queue # <<>>
    /\ taken' = taken \cup {Head(queue)}
    /\ queue' = Tail(queue)
    /\ UNCHANGED <<phase, held, accepted, lost, turns>>

\* The turn stops taking steers, by a cancel or on its own. The steers it never took
\* are kept for the next turn, or, with `Keep` FALSE, dropped.
Stop ==
    /\ phase = "running"
    /\ phase' = "ended"
    /\ queue' = <<>>
    /\ IF Keep
       THEN (held' = held \o queue /\ lost' = lost)
       ELSE (held' = held /\ lost' = lost \cup Range(queue))
    /\ UNCHANGED <<accepted, taken, turns>>

Next == Open \/ (\E s \in Steers : Accept(s)) \/ Take \/ Stop

Spec == Init /\ [][Next]_vars

\* No accepted steer is dropped: a steer the turn never took is kept.
NoLoss == lost = {}

\* Every accepted steer is taken, queued, or held.
Accounted == accepted \subseteq (taken \cup Range(queue) \cup Range(held))

\* A running turn holds no steer from before it opened: the turn joined them.
HeldJoins == phase = "running" => held = <<>>

====
