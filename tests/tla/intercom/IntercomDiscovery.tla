-------------------------- MODULE IntercomDiscovery --------------------------
(***************************************************************************)
(* Intercom discovery (FXC-4547): an fx with experimental.intercom on      *)
(* finds the other fresh chats of the same profile on this computer before *)
(* either agent gets a prompt, and follows each by its session id.         *)
(*                                                                         *)
(* Actors: fx processes of four kinds (Kind):                              *)
(*   "on"        an interactive fx with Intercom on: it offers its chat    *)
(*               and scans for others                                      *)
(*   "off"       an interactive fx with Intercom off                       *)
(*   "headless"  fx ask, fx acp, or libfx, with Intercom on                *)
(*   "foreign"   a process whose record a reader must skip: another        *)
(*               machine that shares the profile, or a newer format. flock *)
(*               does not reach across machines, so its lock may look free *)
(*               to a reader here while it holds it.                       *)
(* A process launches into a fresh session or a saved one, paints its      *)
(* first frame, renames its chat, takes a turn (the first saves the chat   *)
(* and names it after its prompt when it has no title),                    *)
(* switches with /new or /resume, quits, or crashes. A crash frees the     *)
(* kernel's locks and leaves its files. The title stands for everything a  *)
(* record says of a chat that can change: title, mode, working or idle,    *)
(* and last activity.                                                      *)
(*                                                                         *)
(* Designs:                                                                *)
(*   "current"  fx today: the only list of live chats is the saved index   *)
(*              and the session writer lock (`listLive`), so a chat that   *)
(*              holds no turn is never found.                              *)
(*   "a"        one contact record per process, which lists the chat it    *)
(*              has open, and a lock the process holds for its life.       *)
(*   "b"        one contact record per chat, named by its session id,      *)
(*              beside a lock that the process offering it holds. A        *)
(*              process takes the lock before it writes the record, and    *)
(*              lets it go only after it removed the record. A reader      *)
(*              tries the lock shared, without waiting: when it gets it,   *)
(*              no process of this machine holds the record, so a record   *)
(*              of this machine and format is stale and the reader removes *)
(*              it; any other record stays.                                *)
(* Sync is the main loop's pass that brings a process's records in line    *)
(* with the chat it has open (src/core/app/app_intercom_runtime.zig).      *)
(* Scan is one reader's pass over the records (src/core/intercom/          *)
(* contacts.zig `scan`), folded into what the reader knows of each id      *)
(* (src/core/intercom/availability.zig `fold`): available, lost (its       *)
(* record could not be read this time), or closed (its process let it go   *)
(* or ended).                                                              *)
(*                                                                         *)
(* tests/tla/drivers/intercom/discovery.ts walks the built fx and the real *)
(* scan along the discovery-walk-* configs.                                *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    NProcs,    \* how many fx processes: 1 and 2 are "on", 3 is ThirdKind
    ThirdKind, \* the kind of process 3, see above
    NIds,      \* how many session ids a run may open
    Scanners,  \* the processes that scan, a subset of {1, 2}
    Faults,    \* TRUE: a scan may fail to read some records
    MaxEpoch,  \* TLC explores runs where each process launches at most this often
    Design,    \* "current", "a", or "b"
    Mutant     \* "none", or one planted bug, below

(* Planted bugs, each in design b:
     pre-paint        a process writes its record before its first frame
     off-publishes    an fx with Intercom off, or a headless one, offers its chat
     no-lock-check    a reader trusts a record without trying its lock
     list-self        a reader lists its own chat
     foreign-listed   a reader lists a record of another machine or format
     loss-is-closure  a record the reader could not read counts as closed
     rewrite-gap      a process replaces its record by removing it first
     no-cleanup       a reader leaves a stale record in place
     no-lock          a process writes its record without taking the lock
     keep-old         a process keeps the record of a chat it switched away from
     save-on-paint    a process saves its chat so that the index lists it
     foreign-removed  a reader removes a record of another machine or format
                      whose lock looks free to it                              *)

Procs == 1..NProcs
Kind == [p \in Procs |-> IF p = 3 THEN ThirdKind ELSE "on"]
Ids == 1..NIds
None == 0
Free == 0
Titles == {"none", "t1"}
Statuses == {"never", "available", "lost", "closed"}
\* Process 3 only launches, takes turns, and ends: it stands for its kind,
\* and processes 1 and 2 cover the rest.
Interactive == {p \in Procs : Kind[p] = "on" /\ p # 3}
Writers == {p \in Procs : Kind[p] \in {"on", "foreign"}
                \/ (Mutant = "off-publishes" /\ Kind[p] \in {"off", "headless"})}
Keys == IF Design = "a" THEN Procs ELSE Ids
\* A record names the process that wrote it and which of its launches did,
\* as the code's record holds its pid and start time.
Rec == [owner : Procs, epoch : Nat, id : Ids, title : Titles]
NoRec == [owner |-> Free, epoch |-> 0, id |-> None, title |-> "none"]
Where == [proc : Procs \cup {Free}, epoch : Nat]
Nowhere == [proc |-> Free, epoch |-> 0]

ASSUME Scanners \subseteq {1, 2} \cap Procs

VARIABLES
    up,      \* up[p]: "down", "started", or "painted"
    epoch,   \* epoch[p]: how many times p launched
    cur,     \* cur[p]: the session p has open, or None
    title,   \* title[s]
    saved,   \* saved[s]: the session's log is on disk
    used,    \* every id opened so far; an id is never opened fresh twice
    files,   \* files[k]: the record under key k, or NoRec
    lock,    \* lock[k]: the process that holds key k's lock, or Free
    mine,    \* mine[p][k]: the record p last wrote under k, as p remembers it
    known,   \* known[r][s]: what scanner r knows of id s
    from,    \* from[r][s]: the process launch r last found s at, or Nowhere
    act      \* the step taken; a scan's also holds what it listed and could not read
vars == <<up, epoch, cur, title, saved, used, files, lock, mine, known, from, act>>

TypeOK ==
    /\ up \in [Procs -> {"down", "started", "painted"}]
    /\ epoch \in [Procs -> Nat]
    /\ cur \in [Procs -> Ids \cup {None}]
    /\ title \in [Ids -> Titles]
    /\ saved \in [Ids -> BOOLEAN]
    /\ used \subseteq Ids
    /\ files \in [Keys -> Rec \cup {NoRec}]
    /\ lock \in [Keys -> Procs \cup {Free}]
    /\ mine \in [Procs -> [Keys -> Rec \cup {NoRec}]]
    /\ known \in [Scanners -> [Ids -> Statuses]]
    /\ from \in [Scanners -> [Ids -> Where]]

Init ==
    /\ up = [p \in Procs |-> "down"]
    /\ epoch = [p \in Procs |-> 0]
    /\ cur = [p \in Procs |-> None]
    /\ title = [s \in Ids |-> "none"]
    /\ saved = [s \in Ids |-> FALSE]
    /\ used = {}
    /\ files = [k \in Keys |-> NoRec]
    /\ lock = [k \in Keys |-> Free]
    /\ mine = [p \in Procs |-> [k \in Keys |-> NoRec]]
    /\ known = [r \in Scanners |-> [s \in Ids |-> "never"]]
    /\ from = [r \in Scanners |-> [s \in Ids |-> Nowhere]]
    /\ act = [name |-> "Init"]

Live(p) == up[p] # "down"
\* The process launch w is still running.
Holds(w) == w.proc # Free /\ Live(w.proc) /\ epoch[w.proc] = w.epoch
At(e) == [proc |-> e.owner, epoch |-> e.epoch]
EpochBound == \A p \in Procs : epoch[p] <= MaxEpoch
OpenAt(s) == {p \in Procs : Live(p) /\ cur[p] = s}
Fresh == CHOOSE s \in Ids \ used : \A t \in Ids \ used : s <= t
Snap(p) == [owner |-> p, epoch |-> epoch[p], id |-> cur[p], title |-> title[cur[p]]]

(* Process steps *)

Opened(p, s, how) ==
    /\ up' = [up EXCEPT ![p] = "started"]
    /\ epoch' = [epoch EXCEPT ![p] = @ + 1]
    /\ cur' = [cur EXCEPT ![p] = s]
    /\ mine' = [mine EXCEPT ![p] = [k \in Keys |-> NoRec]]
    \* A scanner keeps what it knows in memory, so a new launch starts empty.
    /\ known' = IF p \in Scanners THEN [known EXCEPT ![p] = [t \in Ids |-> "never"]] ELSE known
    /\ from' = IF p \in Scanners THEN [from EXCEPT ![p] = [t \in Ids |-> Nowhere]] ELSE from
    /\ act' = [name |-> how, proc |-> p]
    /\ UNCHANGED <<title, saved, files, lock>>

Launch(p) ==
    /\ up[p] = "down"
    /\ used # Ids
    /\ used' = used \cup {Fresh}
    /\ Opened(p, Fresh, "Launch")

\* fx --resume: the session writer lock lets one process open a saved session.
LaunchResume(p, s) ==
    /\ p \in Interactive
    /\ up[p] = "down"
    /\ s \in used /\ saved[s] /\ OpenAt(s) = {}
    /\ UNCHANGED used
    /\ Opened(p, s, "LaunchResume")

Paint(p) ==
    /\ up[p] = "started"
    /\ up' = [up EXCEPT ![p] = "painted"]
    /\ act' = [name |-> "Paint", proc |-> p]
    /\ UNCHANGED <<epoch, cur, title, saved, used, files, lock, mine, known, from>>

Rename(p) ==
    /\ p \in Interactive /\ up[p] = "painted"
    /\ title[cur[p]] = "none"
    /\ title' = [title EXCEPT ![cur[p]] = "t1"]
    /\ act' = [name |-> "Rename", proc |-> p]
    /\ UNCHANGED <<up, epoch, cur, saved, used, files, lock, mine, known, from>>

\* A turn. The first one saves the chat, and names an untitled one after
\* its prompt (`ensureCachedSessionTitle`).
Turn(p) ==
    /\ Kind[p] # "foreign" /\ up[p] = "painted"
    /\ saved' = [saved EXCEPT ![cur[p]] = TRUE]
    /\ title' = [title EXCEPT ![cur[p]] = "t1"]
    /\ act' = [name |-> "Turn", proc |-> p]
    /\ UNCHANGED <<up, epoch, cur, used, files, lock, mine, known, from>>

Switched(p, s, how) ==
    /\ cur' = [cur EXCEPT ![p] = s]
    /\ act' = [name |-> how, proc |-> p]
    /\ UNCHANGED <<up, epoch, title, saved, files, lock, mine, known, from>>

\* /new or /clear: a chat never prompted is dropped, a saved one stays saved.
New(p) ==
    /\ p \in Interactive /\ up[p] = "painted"
    /\ used # Ids
    /\ used' = used \cup {Fresh}
    /\ Switched(p, Fresh, "New")

Resume(p, s) ==
    /\ p \in Interactive /\ up[p] = "painted"
    /\ s \in used /\ saved[s] /\ OpenAt(s) = {}
    /\ UNCHANGED used
    /\ Switched(p, s, "Resume")

Down(p) ==
    /\ up' = [up EXCEPT ![p] = "down"]
    /\ cur' = [cur EXCEPT ![p] = None]
    /\ lock' = [k \in Keys |-> IF lock[k] = p THEN Free ELSE lock[k]]
    /\ mine' = [mine EXCEPT ![p] = [k \in Keys |-> NoRec]]

\* A clean exit removes the records the process wrote, then lets their locks go.
Quit(p) ==
    /\ Live(p)
    /\ Down(p)
    /\ files' = [k \in Keys |-> IF mine[p][k] # NoRec THEN NoRec ELSE files[k]]
    /\ act' = [name |-> "Quit", proc |-> p]
    /\ UNCHANGED <<epoch, title, saved, used, known, from>>

\* kill -9: the kernel frees the locks, and the records stay.
Crash(p) ==
    /\ Live(p)
    /\ Down(p)
    /\ act' = [name |-> "Crash", proc |-> p]
    /\ UNCHANGED <<epoch, title, saved, used, files, known, from>>

(* Sync: one main loop pass of process p *)

SyncAllowed(p) ==
    /\ Design \in {"a", "b"}
    /\ p \in Writers
    /\ cur[p] # None
    /\ \/ up[p] = "painted"
       \/ Mutant = "pre-paint" /\ up[p] = "started"

\* Design b, for the chat p has open (Want) and the ones it let go (Drop).
Want(p) == cur[p]
Drop(p) == IF Mutant = "keep-old" THEN {} ELSE {s \in Ids : mine[p][s] # NoRec /\ s # Want(p)}
Have(p) == mine[p][Want(p)] # NoRec
May(p) == Have(p) \/ lock[Want(p)] = Free \/ Mutant = "no-lock"
Write(p) == May(p) /\ mine[p][Want(p)] # Snap(p)
\* rewrite-gap: one pass removes the old record, a later one writes the new.
Gap(p) == Mutant = "rewrite-gap" /\ Have(p) /\ files[Want(p)] = mine[p][Want(p)]

FilesB(p) ==
    [s \in Ids |->
        IF s \in Drop(p) THEN NoRec
        ELSE IF s = Want(p) /\ Write(p) THEN (IF Gap(p) THEN NoRec ELSE Snap(p))
        ELSE files[s]]
LockB(p) ==
    [s \in Ids |->
        IF s \in Drop(p) THEN Free
        ELSE IF s = Want(p) /\ Write(p) /\ lock[s] = Free THEN p
        ELSE lock[s]]
MineB(p) ==
    [mine EXCEPT ![p] = [s \in Ids |->
        IF s \in Drop(p) THEN NoRec
        ELSE IF s = Want(p) /\ Write(p) /\ ~Gap(p) THEN Snap(p)
        ELSE mine[p][s]]]

\* Design a: the process's one record names what it has open.
FilesA(p) == [files EXCEPT ![p] = Snap(p)]
LockA(p) == [lock EXCEPT ![p] = p]
MineA(p) == [mine EXCEPT ![p][p] = Snap(p)]

NewFiles(p) == IF Design = "a" THEN FilesA(p) ELSE FilesB(p)
NewLock(p) == IF Design = "a" THEN LockA(p) ELSE LockB(p)
NewMine(p) == IF Design = "a" THEN MineA(p) ELSE MineB(p)

NeedsSync(p) ==
    /\ SyncAllowed(p)
    /\ \/ NewFiles(p) # files \/ NewLock(p) # lock \/ NewMine(p) # mine
       \/ Mutant = "save-on-paint" /\ ~saved[cur[p]]
Quiet == \A p \in Procs : ~NeedsSync(p)

Sync(p) ==
    /\ NeedsSync(p)
    /\ files' = NewFiles(p)
    /\ lock' = NewLock(p)
    /\ mine' = NewMine(p)
    /\ saved' = IF Mutant = "save-on-paint" THEN [saved EXCEPT ![cur[p]] = TRUE] ELSE saved
    /\ act' = [name |-> "Sync", proc |-> p]
    /\ UNCHANGED <<up, epoch, cur, title, used, known, from>>

(* Scan: one pass of scanner r, which cannot read the records under `bad`: *)
(* a permission error, or a scan that stopped at its file limit before it   *)
(* reached them (src/core/intercom/contacts.zig max_scan_files).           *)

Stale(k) == files[k] # NoRec /\ lock[k] = Free /\ Mutant # "no-lock-check"
\* What a reader here sees: a lock another machine holds looks free.
LooksStale(k) ==
    /\ files[k] # NoRec /\ Mutant # "no-lock-check"
    /\ lock[k] = Free \/ Kind[lock[k]] = "foreign"
\* A reader removes only a record it can tell this machine's fx wrote in
\* its format, since it cannot tell whether another machine's lock is held.
Removable(k) ==
    /\ LooksStale(k)
    /\ Kind[files[k].owner] # "foreign" \/ Mutant = "foreign-removed"
Readable(bad) == {k \in Keys : files[k] # NoRec /\ k \notin bad}
Offered(bad) ==
    IF Design = "current"
    THEN {Snap(q) : q \in {q \in Procs : Live(q) /\ cur[q] # None /\ saved[cur[q]]}}
    ELSE {files[k] : k \in {k \in Readable(bad) : ~Stale(k)}}
Entries(r, bad) ==
    {e \in Offered(bad) :
        /\ e.id # cur[r] \/ Mutant = "list-self"
        /\ Kind[e.owner] # "foreign" \/ Mutant = "foreign-listed" \/ Design = "current"}
Listed(r, bad) == {e.id : e \in Entries(r, bad)}
HostOf(r, bad, s) == At(CHOOSE e \in Entries(r, bad) : e.id = s)
\* The key whose record told r about s: the process's in design a, s's own in b.
KeyOf(r, s) == IF Design = "a" THEN from[r][s].proc ELSE s
\* A scanner keeps nothing of its own chat, which is no peer of its own.
Status(r, bad, s) ==
    IF s = cur[r] /\ Mutant # "list-self" THEN "never"
    ELSE IF s \in Listed(r, bad) THEN "available"
    ELSE IF known[r][s] \in {"available", "lost"}
         THEN IF KeyOf(r, s) \in bad /\ Mutant # "loss-is-closure" THEN "lost" ELSE "closed"
         ELSE known[r][s]
Cleaned(bad) ==
    IF Design = "current" \/ Mutant = "no-cleanup" THEN files
    ELSE [k \in Keys |-> IF k \in Readable(bad) /\ Removable(k) THEN NoRec ELSE files[k]]

Scan(r, bad) ==
    /\ up[r] = "painted"
    /\ bad \subseteq {k \in Keys : files[k] # NoRec}
    /\ Faults \/ bad = {}
    /\ Design = "current" => bad = {}
    /\ known' = [known EXCEPT ![r] = [s \in Ids |-> Status(r, bad, s)]]
    /\ from' = [from EXCEPT ![r] = [s \in Ids |->
                    IF s \in Listed(r, bad) THEN HostOf(r, bad, s) ELSE from[r][s]]]
    /\ files' = Cleaned(bad)
    /\ act' = [name |-> "Scan", proc |-> r, bad |-> bad, entries |-> Entries(r, bad)]
    /\ UNCHANGED <<up, epoch, cur, title, saved, used, lock, mine>>

Next ==
    \/ \E p \in Procs :
        Launch(p) \/ Paint(p) \/ Rename(p) \/ Turn(p) \/ New(p) \/ Quit(p) \/ Crash(p) \/ Sync(p)
    \/ \E p \in Procs, s \in Ids : LaunchResume(p, s) \/ Resume(p, s)
    \/ \E r \in Scanners, bad \in SUBSET Keys : Scan(r, bad)

Spec == Init /\ [][Next]_vars

(* Rules *)

IsScan == act'.name = "Scan"
Scanner == act'.proc
Found == act'.entries

\* A scan lists only chats that a running process launch offers.
NoDeadListed == [][IsScan => \A e \in Found : Holds(At(e))]_vars

\* A scan lists only the chats of interactive fx processes with Intercom on,
\* on this computer and in this format, and never the scanner's own.
OnlyEligible ==
    [][IsScan => \A e \in Found : Kind[e.owner] = "on" /\ e.id # cur[Scanner]]_vars

\* Once every process has synced, a scan that read every record lists every
\* other painted chat of an "on" process, saved or not, named or not.
Complete ==
    [][IsScan /\ act'.bad = {} /\ Quiet =>
        \A q \in Procs :
            (Kind[q] = "on" /\ up[q] = "painted" /\ cur[q] # cur[Scanner])
                => cur[q] \in {e.id : e \in Found}]_vars

\* Once every process has synced, each chat a scan lists is open where it
\* says, with what its record says.
ListedIsOpen ==
    [][IsScan /\ Quiet => \A e \in Found : Holds(At(e)) /\ e = Snap(e.owner)]_vars

\* A chat turns closed only when the process launch it was found at ended,
\* or let the chat go: switched away from it, perhaps back again before its
\* next pass. A rename, a first save, a turn, or a record the scan could not
\* read never closes it.
ClosedMeansClosed ==
    [][IsScan => \A s \in Ids :
        (known'[Scanner][s] = "closed" /\ known[Scanner][s] # "closed")
            => LET w == from[Scanner][s] IN
                ~Holds(w) \/ cur[w.proc] # s \/ NeedsSync(w.proc)]_vars

\* A pass never removes the record of the chat its process has open.
OpenRecordStays ==
    [][act'.name = "Sync" => \A k \in Keys :
        (files[k] # NoRec /\ Holds(At(files[k])) /\ files[k].id = cur[files[k].owner])
            => files'[k] # NoRec]_vars

\* No two running process launches offer the same chat.
OneOwner ==
    \A s \in Ids :
        Cardinality({p \in Procs : \E k \in Keys :
            files[k] # NoRec /\ files[k].owner = p /\ files[k].id = s /\ Holds(At(files[k]))}) <= 1

\* A process writes nothing before its first frame.
PaintFirst == \A p \in Procs : up[p] = "started" => \A k \in Keys : mine[p][k] = NoRec

\* An fx with Intercom off, and a headless one, write nothing.
SilentWhenIneligible ==
    \A p \in Procs : Kind[p] \in {"off", "headless"} => \A k \in Keys : mine[p][k] = NoRec

\* After a scan, no record of this machine and format it could read is stale.
StaleCleaned ==
    [][IsScan /\ Design # "current" =>
        \A k \in Keys :
            (files'[k] # NoRec /\ k \notin act'.bad /\ Kind[files'[k].owner] # "foreign")
                => lock'[k] # Free]_vars

\* A scan removes only records of process launches that ended, also when the
\* lock of a process on another machine looks free to it.
ScanRemovesOnlyDead ==
    [][IsScan => \A k \in Keys :
        (files[k] # NoRec /\ files'[k] = NoRec) => ~Holds(At(files[k]))]_vars

\* Discovery saves no chat.
NoSaveByDiscovery == [][act'.name \in {"Paint", "Sync", "Scan"} => UNCHANGED saved]_vars
=============================================================================
