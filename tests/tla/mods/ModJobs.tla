------------------------------ MODULE ModJobs ------------------------------
(***************************************************************************)
(* Models `/mods` background jobs in `src/core/app/app_mods_runtime.zig`.  *)
(*                                                                         *)
(* Design "today": detached `std.Thread` holding `*State`; `stop` waits    *)
(* up to a deadline and frees `State` even if a job is still running, and  *)
(* a job pushes a notice without checking `closing`.                       *)
(* Design "group": jobs run in a `std.Io.Group` owned by `State`; `stop`   *)
(* sets `closing`, cancels and awaits the group before draining notices    *)
(* and freeing `State`, and `pushNotice` drops notices once `closing`.     *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS MaxJobs, Design, Bug

ASSUME MaxJobs \in Nat /\ MaxJobs >= 1
ASSUME Design \in {"today", "group"}
ASSUME Bug \in {"none", "late_notice", "no_await"}

Jobs == 1..MaxJobs

VARIABLES
    state,          \* "alive" or "freed"
    closing,        \* State.closing atomic flag
    active,         \* set of jobs currently running
    job_pc,         \* each job's phase: idle, running, noticing, done
    notices,        \* count of queued notices in State
    uaf,            \* TRUE if a job reads or mutates freed State
    leaked_notice   \* TRUE if a job queues a notice while closing

vars == <<state, closing, active, job_pc, notices, uaf, leaked_notice>>

TypeOK ==
    /\ state \in {"alive", "freed"}
    /\ closing \in BOOLEAN
    /\ active \subseteq Jobs
    /\ job_pc \in [Jobs -> {"idle", "running", "noticing", "done"}]
    /\ notices \in 0..MaxJobs
    /\ uaf \in BOOLEAN
    /\ leaked_notice \in BOOLEAN

Init ==
    /\ state = "alive"
    /\ closing = FALSE
    /\ active = {}
    /\ job_pc = [j \in Jobs |-> "idle"]
    /\ notices = 0
    /\ uaf = FALSE
    /\ leaked_notice = FALSE

StartJob(j) ==
    /\ state = "alive"
    /\ ~closing
    /\ job_pc[j] = "idle"
    /\ job_pc' = [job_pc EXCEPT ![j] = "running"]
    /\ active' = active \cup {j}
    /\ UNCHANGED <<state, closing, notices, uaf, leaked_notice>>

JobWorkDone(j) ==
    /\ job_pc[j] = "running"
    /\ job_pc' = [job_pc EXCEPT ![j] = "noticing"]
    /\ UNCHANGED <<state, closing, active, notices, uaf, leaked_notice>>

JobPushNotice(j) ==
    /\ job_pc[j] = "noticing"
    /\ job_pc' = [job_pc EXCEPT ![j] = "done"]
    /\ active' = active \ {j}
    /\ IF state = "freed"
       THEN /\ uaf' = TRUE
            /\ UNCHANGED <<state, closing, notices, leaked_notice>>
       ELSE IF Design = "today" \/ Bug = "late_notice"
            THEN /\ notices' = notices + 1
                 /\ leaked_notice' = (leaked_notice \/ closing)
                 /\ UNCHANGED <<state, closing, uaf>>
            ELSE IF closing
                 THEN UNCHANGED <<state, closing, notices, uaf, leaked_notice>>
                 ELSE /\ notices' = notices + 1
                      /\ UNCHANGED <<state, closing, uaf, leaked_notice>>

BeginStop ==
    /\ state = "alive"
    /\ ~closing
    /\ closing' = TRUE
    /\ UNCHANGED <<state, active, job_pc, notices, uaf, leaked_notice>>

\* Detached-thread design or missing await can free State while jobs still run.
EarlyStop ==
    /\ state = "alive"
    /\ closing
    /\ (Design = "today" \/ Bug = "no_await")
    /\ state' = "freed"
    /\ notices' = 0
    /\ UNCHANGED <<closing, active, job_pc, uaf, leaked_notice>>

\* Group design awaits all jobs in `std.Io.Group` before freeing State.
GroupStop ==
    /\ state = "alive"
    /\ closing
    /\ Design = "group" /\ Bug # "no_await"
    /\ active = {}
    /\ state' = "freed"
    /\ notices' = 0
    /\ UNCHANGED <<closing, active, job_pc, uaf, leaked_notice>>

Next ==
    \/ BeginStop
    \/ EarlyStop
    \/ GroupStop
    \/ \E j \in Jobs : StartJob(j) \/ JobWorkDone(j) \/ JobPushNotice(j)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A j \in Jobs : WF_vars(JobWorkDone(j)) /\ WF_vars(JobPushNotice(j))
    /\ WF_vars(EarlyStop) /\ WF_vars(GroupStop)

NoUseAfterFree == ~uaf
NoLateNotice == ~leaked_notice
StopDrainsJobs == closing ~> (state = "freed" /\ active = {})
=============================================================================
