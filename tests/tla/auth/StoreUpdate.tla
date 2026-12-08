---- MODULE StoreUpdate ----
\* fx processes that change one shared profile file of the credential store
\* (src/core/auth/store.zig) by reading it, changing what they read, and
\* replacing it by an atomic rename: token-pass.json, where each fx saves one
\* team's answer (src/core/gateway/token_pass_memory.zig save) or a sign-out
\* forgets one (forget). Under the design each change holds the file's lock
\* (store.lock) from its read to its rename; without it two changes that read
\* the same file each write back what they read, and one undoes the other.
\* The environment kills an fx at any step; the kernel drops a killed
\* holder's lock, and a rename that never ran leaves the file as it was.
\*
\* Rules:
\*   NoLostAnswer   every answer an fx saved, and no sign-out forgot after,
\*                  is in the file once every fx is done or killed
\*   NoForgottenBack a forgotten team's answer never comes back unless an fx
\*                  saved it again
\*
\* Planted mutant (check.sh): Unlocked writes without the lock, as fx did
\* before (FXC-3086).
EXTENDS Naturals, FiniteSets

CONSTANTS Procs, Teams, Locked

\* Each fx saves the answer of its own team, or forgets it.
Op == [Procs -> {"save", "forget"}]
Team == CHOOSE f \in [Procs -> Teams] : \A p, q \in Procs : p # q => f[p] # f[q]

VARIABLES file, pc, seen, lock, op, done

vars == <<file, pc, seen, lock, op, done>>

\* The file holds some teams' answers before any of these fx start.
Init ==
    /\ file \in SUBSET Teams
    /\ pc = [p \in Procs |-> "start"]
    /\ seen = [p \in Procs |-> {}]
    /\ lock = "none"
    /\ op \in Op
    /\ done = [p \in Procs |-> "none"]

\* The fx takes the lock, when it uses one.
Lock(p) ==
    /\ pc[p] = "start"
    /\ IF Locked THEN lock = "none" /\ lock' = p ELSE UNCHANGED lock
    /\ pc' = [pc EXCEPT ![p] = "read"]
    /\ UNCHANGED <<file, seen, op, done>>

\* It reads the file as it is now.
Read(p) ==
    /\ pc[p] = "read"
    /\ seen' = [seen EXCEPT ![p] = file]
    /\ pc' = [pc EXCEPT ![p] = "write"]
    /\ UNCHANGED <<file, lock, op, done>>

\* It replaces the file with what it read, changed, by one rename.
Write(p) ==
    /\ pc[p] = "write"
    /\ file' = IF op[p] = "save" THEN seen[p] \cup {Team[p]} ELSE seen[p] \ {Team[p]}
    /\ done' = [done EXCEPT ![p] = op[p]]
    /\ pc' = [pc EXCEPT ![p] = "end"]
    /\ lock' = IF lock = p THEN "none" ELSE lock
    /\ UNCHANGED <<seen, op>>

\* A kill at any step: the kernel drops its lock; a rename that never ran
\* changed nothing.
Kill(p) ==
    /\ pc[p] \in {"start", "read", "write"}
    /\ pc' = [pc EXCEPT ![p] = "killed"]
    /\ lock' = IF lock = p THEN "none" ELSE lock
    /\ UNCHANGED <<file, seen, op, done>>

Next == \E p \in Procs : Lock(p) \/ Read(p) \/ Write(p) \/ Kill(p)

Spec == Init /\ [][Next]_vars

Finished == \A p \in Procs : pc[p] \in {"end", "killed"}

TypeOK ==
    /\ file \subseteq Teams
    /\ lock \in Procs \cup {"none"}
    /\ pc \in [Procs -> {"start", "read", "write", "end", "killed"}]

\* Each fx has its own team, so a save is lost only by another fx's write.
NoLostAnswer == Finished => \A p \in Procs : done[p] = "save" => Team[p] \in file

NoForgottenBack == Finished => \A p \in Procs : done[p] = "forget" => Team[p] \notin file
====
