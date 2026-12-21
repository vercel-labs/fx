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
\* Each fx runs as root or as the user, with one home folder, as in a
\* devcontainer. The file belongs to the fx that renamed it last. Root reads
\* every file; the user's fx cannot read a file root owns. The lock file itself
\* (store.lock) is created with mode 0o600 and belongs to the user that created
\* it (lock_owner): root can open any lock file, while the user's fx cannot open
\* a root-owned 0o600 lock file and skips the change without altering the file
\* (F-042). Under the design a change that cannot read the file leaves it as it
\* is and saves nothing (store.mayChange), as the file is only a cache.
\*
\* Rules:
\*   NoLostAnswer    every answer an fx saved, and no sign-out forgot after,
\*                   is in the file once every fx is done or killed
\*   NoForgottenBack a forgotten team's answer never comes back unless an fx
\*                   saved it again
\*   KeptAtStart     an answer the file held before these fx started stays,
\*                   unless a sign-out forgot it
\*
\* Planted mutants (check.sh): Unlocked writes without the lock, as fx did
\* before the lock. Mode = "overwrite_unread" writes over a file the fx
\* cannot read as if it were empty, as fx did before the store's rule.
EXTENDS Naturals, FiniteSets

CONSTANTS Procs, Teams, Locked, Mode

ASSUME Mode \in {"design", "overwrite_unread"}

Users == {"root", "user"}

\* Each fx saves the answer of its own team, or forgets it.
Op == [Procs -> {"save", "forget"}]
Team == CHOOSE f \in [Procs -> Teams] : \A p, q \in Procs : p # q => f[p] # f[q]

VARIABLES file, owner, start, pc, seen, lock, lock_owner, op, done, as

vars == <<file, owner, start, pc, seen, lock, lock_owner, op, done, as>>

\* The file holds some teams' answers before any of these fx start. The lock
\* file may not exist yet ("none") or may already be owned by root or the user.
Init ==
    /\ file \in SUBSET Teams
    /\ owner \in Users
    /\ start = file
    /\ pc = [p \in Procs |-> "start"]
    /\ seen = [p \in Procs |-> {}]
    /\ lock = "none"
    /\ lock_owner \in Users \cup {"none"}
    /\ op \in Op
    /\ done = [p \in Procs |-> "none"]
    /\ as \in [Procs -> Users]

\* Root reads every file; the user's fx reads only a file the user owns.
CanRead(p) == as[p] = "root" \/ owner = as[p]

\* Lock files are created 0o600: root can open any lock file, while the user's
\* fx can create a missing one or open one the user owns, never root's.
CanLock(p) == as[p] = "root" \/ lock_owner \in {"none", as[p]}

\* The fx takes the lock, when it uses one. When a user process cannot open a
\* root-owned 0o600 lock file, open fails immediately and the change is skipped.
Lock(p) ==
    /\ pc[p] = "start"
    /\ IF ~Locked
         THEN /\ pc' = [pc EXCEPT ![p] = "read"]
              /\ UNCHANGED <<lock, lock_owner, done>>
       ELSE IF ~CanLock(p)
         THEN /\ pc' = [pc EXCEPT ![p] = "end"]
              /\ done' = [done EXCEPT ![p] = "skipped"]
              /\ UNCHANGED <<lock, lock_owner>>
       ELSE /\ lock = "none"
            /\ lock' = p
            /\ lock_owner' = IF lock_owner = "none" THEN as[p] ELSE lock_owner
            /\ pc' = [pc EXCEPT ![p] = "read"]
            /\ UNCHANGED done
    /\ UNCHANGED <<file, owner, start, seen, op, as>>

\* It reads the file as it is now. A file it cannot read stays as it is,
\* and this change saves nothing.
Read(p) ==
    /\ pc[p] = "read"
    /\ IF CanRead(p) \/ Mode = "overwrite_unread"
       THEN /\ seen' = [seen EXCEPT ![p] = IF CanRead(p) THEN file ELSE {}]
            /\ pc' = [pc EXCEPT ![p] = "write"]
            /\ UNCHANGED <<lock, done>>
       ELSE /\ pc' = [pc EXCEPT ![p] = "end"]
            /\ done' = [done EXCEPT ![p] = "skipped"]
            /\ lock' = IF lock = p THEN "none" ELSE lock
            /\ UNCHANGED seen
    /\ UNCHANGED <<file, owner, start, lock_owner, op, as>>

\* It replaces the file with what it read, changed, by one rename, so the
\* new file belongs to its user.
Write(p) ==
    /\ pc[p] = "write"
    /\ file' = IF op[p] = "save" THEN seen[p] \cup {Team[p]} ELSE seen[p] \ {Team[p]}
    /\ owner' = as[p]
    /\ done' = [done EXCEPT ![p] = op[p]]
    /\ pc' = [pc EXCEPT ![p] = "end"]
    /\ lock' = IF lock = p THEN "none" ELSE lock
    /\ UNCHANGED <<start, seen, lock_owner, op, as>>

\* A kill at any step: the kernel drops its lock; a rename that never ran
\* changed nothing.
Kill(p) ==
    /\ pc[p] \in {"start", "read", "write"}
    /\ pc' = [pc EXCEPT ![p] = "killed"]
    /\ lock' = IF lock = p THEN "none" ELSE lock
    /\ UNCHANGED <<file, owner, start, seen, lock_owner, op, done, as>>

Next == \E p \in Procs : Lock(p) \/ Read(p) \/ Write(p) \/ Kill(p)

Spec == Init /\ [][Next]_vars

Finished == \A p \in Procs : pc[p] \in {"end", "killed"}

TypeOK ==
    /\ file \subseteq Teams
    /\ owner \in Users
    /\ lock \in Procs \cup {"none"}
    /\ lock_owner \in Users \cup {"none"}
    /\ lock # "none" => lock_owner # "none"
    /\ pc \in [Procs -> {"start", "read", "write", "end", "killed"}]
    /\ done \in [Procs -> {"none", "save", "forget", "skipped"}]

\* Each fx has its own team, so a save is lost only by another fx's write.
NoLostAnswer == Finished => \A p \in Procs : done[p] = "save" => Team[p] \in file

NoForgottenBack == Finished => \A p \in Procs : done[p] = "forget" => Team[p] \notin file

KeptAtStart ==
    Finished => \A t \in start :
        (\A p \in Procs : ~(done[p] = "forget" /\ Team[p] = t)) => t \in file
====
