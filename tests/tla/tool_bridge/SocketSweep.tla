---------------------------- MODULE SocketSweep ----------------------------
(***************************************************************************)
(* The sweep of stale `fx mcp call` socket folders:                        *)
(* src/core/tool_bridge/sweep.zig, which bridge.zig `startLocked` calls    *)
(* before it makes its own folder. Without it, the folder of an fx that    *)
(* was killed stays forever.                                               *)
(*                                                                         *)
(* Each bridge start makes `fx-mcp-<hex>` in the shared temp folder, then  *)
(* creates its `live` file, then locks it, then binds its socket `s`. The  *)
(* create and the lock are two steps. The system lets the lock go when     *)
(* the process ends, even when it is killed, but leaves the files.         *)
(*                                                                         *)
(* Before it makes its own folder, a start sweeps the others, one folder   *)
(* and one step at a time, while other processes take their own steps:     *)
(* it looks at a folder (this user's real folder, with a socket and a      *)
(* live file), tries the live file's lock without waiting, and, holding    *)
(* it, removes the socket, the live file, and the folder. The socket       *)
(* check makes this safe: an owner binds only after it holds its lock, so  *)
(* a socket with a free lock means its owner is gone, while a live file    *)
(* with a free lock can belong to a start that has not locked it yet.      *)
(* Any process can crash at any step, a sweeper too.                       *)
(*                                                                         *)
(* Folder "x" stands for one the sweep must never touch: another user's    *)
(* folder, or a link, which can look stale from here. Folder "h" is this   *)
(* user's real folder with a socket, but its live file is not a regular    *)
(* file with one name: a FIFO, which an open without a writer waits on     *)
(* forever, a link to a file outside, or a second name of one. The sweep   *)
(* opens a live file without following a link and without waiting, then    *)
(* sees what it is, so it leaves "h" and goes on.                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Owners,  \* the fx processes; each starts its bridge once
    Bug      \* "none", or the planted defect to check

Bugs == {"none", "no-socket-check", "lock-ignored", "follow-foreign", "open-blocks", "follow-live"}
ASSUME Bug \in Bugs
ASSUME "x" \notin Owners /\ "h" \notin Owners

\* Each owner's own folder has the owner's name.
Folders == Owners \cup {"x", "h"}
\* A sweeper whose open of a live file waits forever is "stuck".
Phases == {"idle", "sweep", "made", "opened", "locked", "running", "stopped", "crashed", "failed", "stuck"}
\* The phases in which an owner relies on its folder.
Alive == {"made", "opened", "locked", "running"}

VARIABLES
    phase,  \* each owner's step
    dir,    \* whether each folder exists
    live,   \* whether its live file exists
    sock,   \* whether its socket exists
    lock,   \* who holds its live file's lock, or "none"
    todo,   \* the folders each sweeper still has to look at
    picked, \* the folders each sweeper looked at and will try
    bound   \* whether each owner ever bound its socket (history)

vars == <<phase, dir, live, sock, lock, todo, picked, bound>>

Init ==
    /\ phase = [p \in Owners |-> "idle"]
    \* Another user's folder, and this user's folder whose live file is not a
    \* regular file, look stale: a socket, a live file, a free lock.
    /\ dir = [f \in Folders |-> f \in {"x", "h"}]
    /\ live = [f \in Folders |-> f \in {"x", "h"}]
    /\ sock = [f \in Folders |-> f \in {"x", "h"}]
    /\ lock = [f \in Folders |-> "none"]
    /\ todo = [p \in Owners |-> {}]
    /\ picked = [p \in Owners |-> {}]
    /\ bound = [p \in Owners |-> FALSE]

\* A start lists the folders that exist now.
StartSweep(p) ==
    /\ phase[p] = "idle"
    /\ phase' = [phase EXCEPT ![p] = "sweep"]
    /\ todo' = [todo EXCEPT ![p] = {f \in Folders : dir[f]}]
    /\ UNCHANGED <<dir, live, sock, lock, picked, bound>>

\* It looks at one folder: this user's real folder, with a socket and a
\* live file, is one to try.
Look(p, f) ==
    /\ phase[p] = "sweep"
    /\ f \in todo[p]
    /\ todo' = [todo EXCEPT ![p] = @ \ {f}]
    /\ LET ours == f # "x" \/ Bug = "follow-foreign"
           bound_once == sock[f] \/ Bug = "no-socket-check"
       IN picked' = IF dir[f] /\ live[f] /\ bound_once /\ ours
                    THEN [picked EXCEPT ![p] = @ \cup {f}]
                    ELSE picked
    /\ UNCHANGED <<phase, dir, live, sock, lock, bound>>

\* It opens the live file without following a link and without waiting,
\* and tries its lock without waiting. A live file that is not a regular
\* file, or a held lock, means the folder stays.
TryLock(p, f) ==
    /\ phase[p] = "sweep"
    /\ f \in picked[p]
    /\ lock[f] # p
    /\ IF f = "h" /\ Bug = "open-blocks"
       THEN /\ phase' = [phase EXCEPT ![p] = "stuck"]
            /\ UNCHANGED <<lock, picked>>
       ELSE /\ IF /\ live[f]
                  /\ (f # "h" \/ Bug = "follow-live")
                  /\ (lock[f] = "none" \/ Bug = "lock-ignored")
               THEN /\ lock' = [lock EXCEPT ![f] = p]
                    /\ UNCHANGED picked
               ELSE /\ picked' = [picked EXCEPT ![p] = @ \ {f}]
                    /\ UNCHANGED lock
            /\ UNCHANGED phase
    /\ UNCHANGED <<dir, live, sock, todo, bound>>

\* Holding the lock, it removes the socket, then the live file, then the
\* folder, one step each. A crash between them leaves what is left, which
\* no later sweep takes without its socket and live file: a rare leak,
\* never the removal of a live folder.
RemoveSocket(p, f) ==
    /\ phase[p] = "sweep" /\ f \in picked[p] /\ lock[f] = p /\ sock[f]
    /\ sock' = [sock EXCEPT ![f] = FALSE]
    /\ UNCHANGED <<phase, dir, live, lock, todo, picked, bound>>

RemoveLive(p, f) ==
    /\ phase[p] = "sweep" /\ f \in picked[p] /\ lock[f] = p /\ ~sock[f] /\ live[f]
    /\ live' = [live EXCEPT ![f] = FALSE]
    /\ UNCHANGED <<phase, dir, sock, lock, todo, picked, bound>>

\* The lock goes with the file's last link and the sweeper's descriptor.
RemoveDir(p, f) ==
    /\ phase[p] = "sweep" /\ f \in picked[p] /\ lock[f] = p /\ ~sock[f] /\ ~live[f]
    /\ dir' = [dir EXCEPT ![f] = FALSE]
    /\ lock' = [lock EXCEPT ![f] = "none"]
    /\ picked' = [picked EXCEPT ![p] = @ \ {f}]
    /\ UNCHANGED <<phase, live, sock, todo, bound>>

\* The sweep is done: the start makes its own folder.
MakeDir(p) ==
    /\ phase[p] = "sweep" /\ todo[p] = {} /\ picked[p] = {}
    /\ phase' = [phase EXCEPT ![p] = "made"]
    /\ dir' = [dir EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<live, sock, lock, todo, picked, bound>>

OpenLive(p) ==
    /\ phase[p] = "made"
    /\ phase' = [phase EXCEPT ![p] = "opened"]
    /\ live' = [live EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<dir, sock, lock, todo, picked, bound>>

\* Its own lock, without waiting. Taken by a sweeper, the start fails.
LockLive(p) ==
    /\ phase[p] = "opened"
    /\ IF lock[p] = "none"
       THEN /\ phase' = [phase EXCEPT ![p] = "locked"]
            /\ lock' = [lock EXCEPT ![p] = p]
       ELSE /\ phase' = [phase EXCEPT ![p] = "failed"]
            /\ UNCHANGED lock
    /\ UNCHANGED <<dir, live, sock, todo, picked, bound>>

Bind(p) ==
    /\ phase[p] = "locked"
    /\ phase' = [phase EXCEPT ![p] = "running"]
    /\ sock' = [sock EXCEPT ![p] = TRUE]
    /\ bound' = [bound EXCEPT ![p] = TRUE]
    /\ UNCHANGED <<dir, live, lock, todo, picked>>

\* A stop removes its own files.
Stop(p) ==
    /\ phase[p] = "running"
    /\ phase' = [phase EXCEPT ![p] = "stopped"]
    /\ dir' = [dir EXCEPT ![p] = FALSE]
    /\ live' = [live EXCEPT ![p] = FALSE]
    /\ sock' = [sock EXCEPT ![p] = FALSE]
    /\ lock' = [lock EXCEPT ![p] = "none"]
    /\ UNCHANGED <<todo, picked, bound>>

\* A kill at any step: every lock it held goes, and its files stay.
Crash(p) ==
    /\ phase[p] \in {"sweep"} \cup Alive
    /\ phase' = [phase EXCEPT ![p] = "crashed"]
    /\ lock' = [f \in Folders |-> IF lock[f] = p THEN "none" ELSE lock[f]]
    /\ todo' = [todo EXCEPT ![p] = {}]
    /\ picked' = [picked EXCEPT ![p] = {}]
    /\ UNCHANGED <<dir, live, sock, bound>>

Next ==
    \E p \in Owners :
        \/ StartSweep(p) \/ MakeDir(p) \/ OpenLive(p) \/ LockLive(p) \/ Bind(p) \/ Stop(p) \/ Crash(p)
        \/ \E f \in Folders : Look(p, f) \/ TryLock(p, f) \/ RemoveSocket(p, f) \/ RemoveLive(p, f) \/ RemoveDir(p, f)

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
TypeOK ==
    /\ phase \in [Owners -> Phases]
    /\ dir \in [Folders -> BOOLEAN]
    /\ live \in [Folders -> BOOLEAN]
    /\ sock \in [Folders -> BOOLEAN]
    /\ lock \in [Folders -> Owners \cup {"none"}]
    /\ todo \in [Owners -> SUBSET Folders]
    /\ picked \in [Owners -> SUBSET Folders]
    /\ bound \in [Owners -> BOOLEAN]

\* A sweep never removes anything of a folder whose owner relies on it.
NoLiveFolderRemoved ==
    \A p \in Owners :
        /\ phase[p] \in Alive => dir[p]
        /\ phase[p] \in Alive \ {"made"} => live[p]
        /\ phase[p] = "running" => sock[p]

\* Another user's folder, or a link, is never touched.
ForeignUntouched == dir["x"] /\ live["x"] /\ sock["x"]

\* A folder whose live file is not a regular file is never touched.
HostileUntouched == dir["h"] /\ live["h"] /\ sock["h"]

\* No sweep waits forever on a folder, so a bridge start always goes on.
NeverStuck == \A p \in Owners : phase[p] # "stuck"

\* Must be violated (socket-sweep-witness.cfg): a killed fx's folder does
\* get removed, so the sweep is not vacuous.
NeverSwept == \A p \in Owners : ~(bound[p] /\ phase[p] = "crashed" /\ ~dir[p])
=============================================================================
