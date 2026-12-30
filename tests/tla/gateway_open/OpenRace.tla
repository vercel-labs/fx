----------------------------- MODULE OpenRace -----------------------------
(* A model request's connection open as a race of open jobs, in
   src/gateway/client.zig raceOpens and OpenRace.

   The worker starts one open job, and more later while every started job
   still runs (open_race_start_ms). Each job may connect, fail, or hang
   forever, so a job's own steps have no fairness. The first job that hands
   over a connection wins: the worker sends the request on it and stops
   every other job. A stopped job that still runs is abandoned and, once it
   finishes, gives its unused connection to the pool; a job that already
   handed over is closed by the worker. The setup deadline and Esc stop the
   whole race. Each job's own hand-off is the swap that OpenCancel.tla
   checks; this model checks what the race adds.

   Constants select the design or a planted defect:
     StopLosers     FALSE leaves the jobs that lost the race running and
                    their handed connections with nobody.
     TakeAfterStop  TRUE lets the worker take a handed connection after the
                    deadline or Esc stopped the race, and send on it. *)
EXTENDS Naturals, FiniteSets, TLC

CONSTANTS Jobs, StopLosers, TakeAfterStop

ASSUME Jobs = 1..Cardinality(Jobs) /\ Cardinality(Jobs) >= 2

VARIABLES worker,   \* "racing", "using", "returned", "done"
          job,      \* [Jobs -> "idle", "opening", "finished", "published"]
          result,   \* [Jobs -> "none", "conn", "err"]
          state,    \* [Jobs -> "running", "handed", "abandoned", "taken"]
          conn,     \* [Jobs -> "none", "open", "used", "pooled", "closed"]
          winner,   \* the job whose connection carries the request, or 0
          sent,     \* requests sent
          stopped   \* the deadline or Esc came while the worker raced

vars == <<worker, job, result, state, conn, winner, sent, stopped>>

TypeOK ==
    /\ worker \in {"racing", "using", "returned", "done"}
    /\ job \in [Jobs -> {"idle", "opening", "finished", "published"}]
    /\ result \in [Jobs -> {"none", "conn", "err"}]
    /\ state \in [Jobs -> {"running", "handed", "abandoned", "taken"}]
    /\ conn \in [Jobs -> {"none", "open", "used", "pooled", "closed"}]
    /\ winner \in Jobs \cup {0}
    /\ sent \in 0..1
    /\ stopped \in BOOLEAN

Init ==
    /\ worker = "racing"
    /\ job = [j \in Jobs |-> IF j = 1 THEN "opening" ELSE "idle"]
    /\ result = [j \in Jobs |-> "none"]
    /\ state = [j \in Jobs |-> "running"]
    /\ conn = [j \in Jobs |-> "none"]
    /\ winner = 0 /\ sent = 0 /\ stopped = FALSE

Live(j) == job[j] # "idle" /\ state[j] \in {"running", "handed"}

\* The next job starts while the worker still races, in order.
Launch(j) ==
    /\ worker = "racing" /\ ~stopped /\ job[j] = "idle"
    /\ j > 1 /\ job[j - 1] # "idle"
    /\ job' = [job EXCEPT ![j] = "opening"]
    /\ UNCHANGED <<worker, result, state, conn, winner, sent, stopped>>

\* A job's lookup, connect and TLS setup end: maybe soon, maybe never.
OpenConnects(j) ==
    /\ job[j] = "opening"
    /\ job' = [job EXCEPT ![j] = "finished"]
    /\ result' = [result EXCEPT ![j] = "conn"]
    /\ conn' = [conn EXCEPT ![j] = "open"]
    /\ UNCHANGED <<worker, state, winner, sent, stopped>>

OpenFails(j) ==
    /\ job[j] = "opening"
    /\ job' = [job EXCEPT ![j] = "finished"]
    /\ result' = [result EXCEPT ![j] = "err"]
    /\ UNCHANGED <<worker, state, conn, winner, sent, stopped>>

\* An abandoned job stops its connect or TLS setup (OpenCancel StopConnect).
JobStops(j) ==
    /\ job[j] = "opening" /\ state[j] = "abandoned"
    /\ job' = [job EXCEPT ![j] = "finished"]
    /\ result' = [result EXCEPT ![j] = "err"]
    /\ UNCHANGED <<worker, state, conn, winner, sent, stopped>>

\* The job publishes. Abandoned, it gives an unused connection to the pool.
Publish(j) ==
    /\ job[j] = "finished"
    /\ job' = [job EXCEPT ![j] = "published"]
    /\ IF state[j] = "running"
          THEN state' = [state EXCEPT ![j] = "handed"] /\ UNCHANGED conn
          ELSE /\ conn' = [conn EXCEPT ![j] = IF conn[j] = "open" THEN "pooled" ELSE conn[j]]
               /\ UNCHANGED state
    /\ UNCHANGED <<worker, result, winner, sent, stopped>>

\* What stopping does to each other job: abandon one that runs, close what
\* one already handed over.
StopState(k, keep) ==
    IF k = keep \/ job[k] = "idle" THEN state[k]
    ELSE IF state[k] = "running" THEN "abandoned"
    ELSE IF state[k] = "handed" THEN "taken"
    ELSE state[k]
StopConn(k, keep) ==
    IF k # keep /\ job[k] # "idle" /\ state[k] = "handed" /\ conn[k] = "open" THEN "closed" ELSE conn[k]

\* The first handed connection wins; the worker sends on it.
Take(j) ==
    /\ worker = "racing" /\ (~stopped \/ TakeAfterStop)
    /\ state[j] = "handed" /\ result[j] = "conn"
    /\ worker' = "using" /\ winner' = j /\ sent' = sent + 1
    /\ IF StopLosers
          THEN /\ state' = [k \in Jobs |-> IF k = j THEN "taken" ELSE StopState(k, j)]
               /\ conn' = [k \in Jobs |-> IF k = j THEN "used" ELSE StopConn(k, j)]
          ELSE /\ state' = [state EXCEPT ![j] = "taken"]
               /\ conn' = [conn EXCEPT ![j] = "used"]
    /\ UNCHANGED <<job, result, stopped>>

\* A handed failure leaves the race.
DropFailed(j) ==
    /\ worker = "racing"
    /\ state[j] = "handed" /\ result[j] = "err"
    /\ state' = [state EXCEPT ![j] = "taken"]
    /\ UNCHANGED <<worker, job, result, conn, winner, sent, stopped>>

\* Every started job failed: the race returns the newest error.
AllFailed ==
    /\ worker = "racing"
    /\ \A k \in Jobs : ~Live(k)
    /\ worker' = "returned"
    /\ UNCHANGED <<job, result, state, conn, winner, sent, stopped>>

\* The setup deadline always comes; Esc may come sooner.
Deadline ==
    /\ worker = "racing" /\ ~stopped
    /\ stopped' = TRUE
    /\ UNCHANGED <<worker, job, result, state, conn, winner, sent>>

\* The stopped worker stops every job and returns.
StopRace ==
    /\ worker = "racing" /\ stopped
    /\ worker' = "returned"
    /\ state' = [k \in Jobs |-> StopState(k, 0)]
    /\ conn' = [k \in Jobs |-> StopConn(k, 0)]
    /\ UNCHANGED <<job, result, winner, sent, stopped>>

\* The request ends; its connection goes back to the pool.
Done ==
    /\ worker = "using"
    /\ worker' = "done"
    /\ conn' = [conn EXCEPT ![winner] = "pooled"]
    /\ UNCHANGED <<job, result, state, winner, sent, stopped>>

JobStep(j) == OpenConnects(j) \/ OpenFails(j) \/ JobStops(j) \/ Publish(j)
WorkerStep ==
    \/ \E j \in Jobs : Launch(j) \/ Take(j) \/ DropFailed(j)
    \/ AllFailed \/ StopRace \/ Done

Next == WorkerStep \/ Deadline \/ \E j \in Jobs : JobStep(j)

\* A job's open has no fairness: it can hang forever. Only stopping it and
\* publishing what it has are fair, as the job's thread always gets there.
Spec ==
    /\ Init /\ [][Next]_vars
    /\ WF_vars(WorkerStep) /\ WF_vars(Deadline)
    /\ \A j \in Jobs : WF_vars(JobStops(j)) /\ WF_vars(Publish(j))

\* The request goes out at most once, and only on the winner's connection.
SentOnce == sent <= 1
SentOnWinner == sent = 1 => winner # 0 /\ conn[winner] \in {"used", "pooled"}

\* Nothing is sent once the deadline or Esc stopped the race first.
NoSendAfterStop == stopped => sent = 0

\* The race always ends, however many opens hang.
RaceEnds == <>(worker # "racing")

\* Once every job published, no connection is left open with nobody.
NothingLeftOpen ==
    <>[](worker \in {"done", "returned"} /\ (\A k \in Jobs : job[k] \in {"idle", "published"})
           => \A k \in Jobs : conn[k] # "open")
=============================================================================
