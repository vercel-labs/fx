------------------------------ MODULE ModCleanup ------------------------------
(***************************************************************************)
(* Models the store cleanup jobs that an owner starts when it releases mod *)
(* versions: a skill catalog's pins (src/core/skills/skill_runtime.zig) and *)
(* the MCP pin tracker (src/core/mcp_host/runtime.zig). The code is        *)
(* mods.mod_pins.CleanupGroup in src/core/mods/mod_pins.zig.               *)
(*                                                                         *)
(* A job runs the store cleanup and frees its own memory with the owner's  *)
(* allocator as its last step, so a job that ends after the owner has      *)
(* freed its memory touches freed memory.                                  *)
(*                                                                         *)
(* Design "today": each job is a detached thread, and the owner's deinit   *)
(* frees its memory at once while jobs still run.                          *)
(* Design "group": each job is a task in a std.Io.Group the owner holds.   *)
(* deinit awaits every job, or cancels them, and cancel returns only after *)
(* every job has run. No job starts once deinit has begun.                 *)
(* Bug "no_await": the group design, but the owner frees without waiting.  *)
(*                                                                         *)
(* mods-cleanup-group.cfg must pass. mods-cleanup-today.cfg and           *)
(* mods-cleanup-mutant-no-await.cfg must violate NoUseAfterFree.           *)
(***************************************************************************)
EXTENDS Naturals

CONSTANTS MaxJobs, Design, Bug

ASSUME MaxJobs \in Nat /\ MaxJobs >= 1
ASSUME Design \in {"today", "group"}
ASSUME Bug \in {"none", "no_await"}

Jobs == 1..MaxJobs

VARIABLES
    state,     \* "alive" or "freed": the owner's memory
    closing,   \* deinit has begun
    active,    \* jobs that are running
    job_pc,    \* each job: idle, running, or done
    uaf        \* TRUE if a job freed memory with the owner's freed allocator

vars == <<state, closing, active, job_pc, uaf>>

TypeOK ==
    /\ state \in {"alive", "freed"}
    /\ closing \in BOOLEAN
    /\ active \subseteq Jobs
    /\ job_pc \in [Jobs -> {"idle", "running", "done"}]
    /\ uaf \in BOOLEAN

Init ==
    /\ state = "alive"
    /\ closing = FALSE
    /\ active = {}
    /\ job_pc = [j \in Jobs |-> "idle"]
    /\ uaf = FALSE

\* The owner releases a version, and its job starts. No job starts after deinit.
StartJob(j) ==
    /\ state = "alive"
    /\ ~closing
    /\ job_pc[j] = "idle"
    /\ job_pc' = [job_pc EXCEPT ![j] = "running"]
    /\ active' = active \cup {j}
    /\ UNCHANGED <<state, closing, uaf>>

\* A job ends. Its last step frees its memory with the owner's allocator.
FinishJob(j) ==
    /\ job_pc[j] = "running"
    /\ job_pc' = [job_pc EXCEPT ![j] = "done"]
    /\ active' = active \ {j}
    /\ uaf' = (uaf \/ state = "freed")
    /\ UNCHANGED <<state, closing>>

BeginDeinit ==
    /\ state = "alive"
    /\ ~closing
    /\ closing' = TRUE
    /\ UNCHANGED <<state, active, job_pc, uaf>>

\* Design today, and the planted bug, free the owner's memory without waiting.
FreeNoWait ==
    /\ state = "alive"
    /\ closing
    /\ (Design = "today" \/ Bug = "no_await")
    /\ state' = "freed"
    /\ UNCHANGED <<closing, active, job_pc, uaf>>

\* Design group frees only after every job has ended.
FreeAfterJobs ==
    /\ state = "alive"
    /\ closing
    /\ Design = "group"
    /\ Bug = "none"
    /\ active = {}
    /\ state' = "freed"
    /\ UNCHANGED <<closing, active, job_pc, uaf>>

Next ==
    \/ BeginDeinit
    \/ FreeNoWait
    \/ FreeAfterJobs
    \/ \E j \in Jobs : StartJob(j) \/ FinishJob(j)

Spec ==
    /\ Init /\ [][Next]_vars
    /\ \A j \in Jobs : WF_vars(FinishJob(j))
    /\ WF_vars(FreeNoWait) /\ WF_vars(FreeAfterJobs)

NoUseAfterFree == ~uaf
StopDrainsJobs == closing ~> (state = "freed" /\ active = {})
=============================================================================
