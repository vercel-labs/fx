----------------------------- MODULE SessionOpen -----------------------------
(***************************************************************************)
(* Opening a saved session from the session picker (`fx -r`, `/resume`):  *)
(* `SessionPickerOpen` in src/core/session/session_persistence.zig and the     *)
(* `startSessionPickerOpen` / `pollSessionPickerOpen` steps in             *)
(* src/core/app/app_session_runtime.zig.                                   *)
(*                                                                         *)
(* Two actors. The UI thread takes keys, slices the replay, and installs.  *)
(* A worker opens the session (converting v1 first), decodes its durable  *)
(* state, reads the newest cycle's turns, and later finalizes the          *)
(* detached projection the UI replayed into. The UI never waits on the     *)
(* worker: Esc marks the task abandoned, and the result a finished,        *)
(* abandoned task leaves is freed by whichever thread holds it.            *)
(*                                                                         *)
(* Mode "current" is fx before: Enter runs every step on the UI thread.    *)
(* Mode "design-a" runs the replay on the worker as well, where it reads   *)
(* app state (tool registry, labels) the UI thread changes. Mode          *)
(* "design-b" is the design: replay in slices on the UI thread, every      *)
(* slow step that touches no app state on the worker.                      *)
(*                                                                         *)
(* The worker never writes the screen: what a conversion says goes to its  *)
(* task and shows in the opened session at the install. A theme change    *)
(* waits while a transcript is replayed or finalized, since the finalize   *)
(* reads the theme. Teardown joins the worker before it frees the screen.  *)
(* A failed open marks its own row only while that row is selected. The   *)
(* install's own checks, such as the model a session that saved none     *)
(* resumes with, run on the UI thread before the old session closes, so  *)
(* their refusal is such a failure.                                       *)
(* Ctrl+X may show another instance, and so may a subagent's wait card    *)
(* lent over the picker: either closes the picker and drops its open      *)
(* first, and this hidden instance is never polled, so an open abandoned  *)
(* there holds the theme only while its finalize runs.                    *)
(* Closing this instance (the agents list, or /close) drops its open the  *)
(* same way and hands a task that still runs to the process's handed-off  *)
(* tasks, which the input loop frees once it ended. A finalize there still *)
(* holds the theme, and the exit frees the themes the session kept only   *)
(* while no finalize runs, since past its handover the exit leaves a      *)
(* running task to the ending process.                                    *)
(*                                                                         *)
(* In design-b the worker's read first peeks the folder the session last  *)
(* worked in, without its lock. When that folder is another one that      *)
(* still exists (`Elsewhere`) and no other fx has the session open, the   *)
(* read opens nothing and the picker asks the person, holding no task and *)
(* no lock: "n" opens the session here, which moves it, "y" restarts fx   *)
(* in that folder once no other instance is open and no turn runs (until  *)
(* then the question stays and says why), and Esc or an arrow key drops   *)
(* the question.                                                          *)
(*                                                                         *)
(* A launch that names such a session (`fx --resume <id>`) starts here    *)
(* with the picker open on every folder's sessions (`launch` "waiting").  *)
(* The listing that shows the session's row selects it and starts its     *)
(* open, which is Enter on that row. When no listing can show the row,    *)
(* such as when the listing fails, the launch opens the session here, with *)
(* the line that names both folders, and asks nothing: the one move no    *)
(* answer chose, and never a silent one.                                   *)
(*                                                                         *)
(* A launch that names a session another fx holds (`fx -c`, `--resume     *)
(* last`, or an id) opens the picker on it the same way, in any folder     *)
(* (`LaunchAt`): its open fails busy and its row says so, as Enter's does. *)
(* "f" on that busy row forks the session: the read copies it without its *)
(* lock and opens the copy, a new session (`ForkOf`) that no other fx      *)
(* holds and that works where the session does, so it asks about that      *)
(* folder as any open does. This process never takes the lock of a        *)
(* session another fx holds (NoLockOnHeld).                                *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS
    Rows,           \* sessions listed in the picker
    MaxRequests,    \* bound on Enter presses that start an open
    Mode,           \* "current", "design-a", "design-b"
    Failures,       \* opens may fail: busy in another fx, unreadable, out of memory
    Elsewhere,      \* rows whose session last worked in another folder that still exists
    LaunchAt,       \* rows a launch may name: of another folder, or held by another fx
    \* Planted bugs; each must break the rule its config names.
    BugInstallAfterCancel,  \* a finished open installs though Esc cancelled it
    BugSecondEnter,         \* Enter while an open runs starts another one
    BugEscFreesWorkerResult,\* Esc frees the result the worker still holds
    BugDropKeepsLock,       \* a dropped result is freed without closing it
    BugPendingStartsEarly,  \* a queued open takes the worker from an abandoned one
    BugNoticeToShell,       \* a conversion's notice goes to the store's hook: the screen
    BugThemeDuringFinalize, \* a theme change lands while the worker finalizes
    BugShellFreedBeforeJoin,\* teardown frees the screen before the worker ends
    BugFailOnSelection,     \* a failure marks whatever row is selected
    BugHoldUntilPolled,     \* an abandoned open holds the theme until a poll frees it
    BugSwitchKeepsPicker,   \* Ctrl+X shows another instance and leaves the picker's open running
    BugCardKeepsPicker,     \* a wait card's Open shows the subagent and leaves the picker's open running
    BugFooterKeepsOpen,     \* a picker that takes the footer closes this one and leaves its open running
    BugRefuseAfterTeardown, \* the install's checks refuse after the old session closed
    BugCheckAfterOpen,      \* the read opens the session here, which moves it, then asks
    BugRestartOverWork,     \* "y" restarts fx while another instance is open or a turn runs
    BugAskKeepsLock,        \* the read takes the lock and keeps it while the question shows
    BugAskWhileHeld,        \* the read skips the busy check and asks about a session another fx holds
    BugLaunchSkipsQuestion, \* a launch opens its session here though a listing shows its row
    BugForkTakesSourceLock, \* the fork's read takes the lock of the session it copies
    BugForkSkipsQuestion,   \* the fork of a session of another folder opens here without asking
    BugHandOffDropsHold,    \* a closed instance's handed-off finalize no longer holds the theme
    BugReleaseUnderWorker   \* the exit frees the kept themes while a finalize still runs

ASSUME Elsewhere \subseteq Rows /\ LaunchAt \subseteq Rows

\* A tuple, so it compares with a row, a model value, and with a fork, a tuple.
None == <<"none">>

VARIABLES
    ui,          \* "free" or "busy": busy while the UI thread does slow work
    phase,       \* the open the picker shows: "idle", "reading", "replaying", "finalizing",
                 \* or "asking", the folder question
    req,         \* the request the picker shows as opening or asks about, 0 for none
    reqRow,      \* [1..MaxRequests -> Sessions \cup {None}]: the session each request opens
    nextReq,
    task,        \* the worker: [stage, req, done, abandoned, told, asks]
    pending,     \* a request queued behind an abandoned task, 0 for none
    owner,       \* [1..MaxRequests -> {"none", "worker", "ui", "freed", "failed", "installed", "asked"}]
    locks,       \* [Rows -> Nat]: writer locks this process holds on each session
    cancelled,   \* requests Esc, a picker close, or quit cancelled
    installed,   \* the request installed, 0 while the old session stays open
    oldOpen,     \* the session open before the picker (or the startup state)
    pickerOpen,
    quitting,
    exited,
    sel,         \* the selected row
    failMark,    \* <<row marked failed, row whose open failed>>, or <<None, None>>
    workerRace,  \* the worker touched state the UI thread writes or frees
    oldTold,     \* a conversion's notice reached the open session's transcript
    shellFreed,  \* teardown freed the screen
    hidden,      \* another instance shows; this one is not polled
    card,        \* a subagent's wait card is lent over the picker and takes the keys
    othersBusy,  \* another instance of this fx is open, or a turn runs
    othersHold,  \* rows in Elsewhere that another fx process has open
    moved,       \* rows whose saved folder an open here changed to this one
    here,        \* requests the person started with "n": open here, no folder check
    restart,     \* "y" chose to restart fx in the asked session's folder
    refused,     \* the row whose question says "y" was refused: close the other
                 \* agents, or run `fx --resume <id>` in that folder; None if not
    launch,      \* a launch that names LaunchRow: "none", "waiting" for a listing,
                 \* or the listing's outcome, "shown" or "unshown"
    fellBack,    \* requests a launch opened here because no listing showed its row
    closed,      \* this instance closed: its running task went to the handed-off tasks
    themesFreed  \* the exit freed the themes the session kept (`releaseAppliedThemes`)

vars == <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
          installed, oldOpen, pickerOpen, quitting, exited, sel, failMark,
          workerRace, oldTold, shellFreed, hidden, card,
          othersBusy, othersHold, moved, here, restart, refused, launch, fellBack,
          closed, themesFreed>>

\* Variables only the new actions change, for the old actions' UNCHANGED.
extra == <<sel, failMark, workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
\* Variables of the folder question and the launch, for the actions that leave them alone.
folder == <<othersBusy, othersHold, moved, here, restart, refused, launch, fellBack>>
\* The same but the refusal mark, which dropping a question clears.
kept == <<othersBusy, othersHold, moved, here, restart, launch, fellBack>>
\* The session a launch names.
LaunchRow == CHOOSE row \in LaunchAt : TRUE
\* The fork "f" makes of a row's session: a new session, in the same folder.
ForkOf(row) == <<"fork", row>>
Forks == {ForkOf(row) : row \in Rows}
Sessions == Rows \cup Forks
\* The sessions that work in another folder that still exists.
ElsewhereSessions == Elsewhere \cup {ForkOf(row) : row \in Elsewhere}
\* The row an open's failure is about: a fork's is the row it copies.
RowOf(s) == IF s \in Forks THEN s[2] ELSE s

Reqs == 1..MaxRequests
NoTask == [stage |-> "none", req |-> 0, done |-> FALSE, abandoned |-> FALSE, told |-> FALSE, asks |-> FALSE]
NoMark == <<None, None>>

TypeOK ==
    /\ ui \in {"free", "busy"}
    /\ phase \in {"idle", "reading", "replaying", "finalizing", "asking"}
    /\ req \in 0..MaxRequests
    /\ nextReq \in 1..(MaxRequests + 1)
    /\ task.stage \in {"none", "read", "replay", "finalize"}
    /\ task.asks \in BOOLEAN
    /\ pending \in 0..MaxRequests
    /\ owner \in [Reqs -> {"none", "worker", "ui", "freed", "failed", "installed", "asked"}]
    /\ locks \in [Sessions -> 0..3]
    /\ sel \in Rows
    /\ failMark \in ((Rows \cup {None}) \X (Rows \cup {None}))
    /\ workerRace \in BOOLEAN
    /\ oldTold \in BOOLEAN
    /\ shellFreed \in BOOLEAN
    /\ hidden \in BOOLEAN
    /\ card \in BOOLEAN
    /\ othersBusy \in BOOLEAN
    /\ othersHold \subseteq Elsewhere
    /\ moved \subseteq ElsewhereSessions
    /\ here \subseteq Reqs
    /\ restart \in BOOLEAN
    /\ refused \in Sessions \cup {None}
    /\ launch \in {"none", "waiting", "shown", "unshown"}
    /\ fellBack \subseteq Reqs
    /\ closed \in BOOLEAN
    /\ themesFreed \in BOOLEAN

Init ==
    /\ ui = "free"
    /\ phase = "idle"
    /\ req = 0
    /\ reqRow = [r \in Reqs |-> None]
    /\ nextReq = 1
    /\ task = NoTask
    /\ pending = 0
    /\ owner = [r \in Reqs |-> "none"]
    /\ locks = [r \in Sessions |-> 0]
    /\ cancelled = {}
    /\ installed = 0
    /\ oldOpen = TRUE
    /\ pickerOpen = TRUE
    /\ quitting = FALSE
    /\ exited = FALSE
    /\ sel \in Rows
    /\ failMark = NoMark
    /\ workerRace = FALSE
    /\ oldTold = FALSE
    /\ shellFreed = FALSE
    /\ hidden = FALSE
    /\ card = FALSE
    /\ othersBusy = FALSE
    /\ othersHold = {}
    /\ moved = {}
    /\ here = {}
    /\ restart = FALSE
    /\ refused = None
    \* Only design-b asks, so only there does a launch open the picker.
    /\ launch \in IF Mode = "design-b" /\ LaunchAt # {} THEN {"none", "waiting"} ELSE {"none"}
    /\ fellBack = {}
    /\ closed = FALSE
    /\ themesFreed = FALSE

KeysTaken == ui = "free" /\ ~exited /\ ~quitting /\ ~hidden /\ ~card

StartTask(r) == task' = [stage |-> "read", req |-> r, done |-> FALSE, abandoned |-> FALSE, told |-> FALSE, asks |-> FALSE]

(* Start request r's read, or queue it behind a task that still runs.    *)
Begin(r) ==
    IF task.stage = "none" \/ BugPendingStartsEarly
      THEN /\ StartTask(r) /\ pending' = pending
      ELSE /\ pending' = r /\ UNCHANGED task

(* Opening a session in this folder takes its lock and writes `set        *)
(* workspace`, which moves a session that worked elsewhere here.          *)
MoveHere(row) == moved' = moved \cup ({row} \cap ElsewhereSessions)

(* Enter on the selected row. A second Enter while an open runs does     *)
(* nothing.                                                               *)
Enter ==
    /\ KeysTaken
    /\ failMark' = NoMark
    /\ pickerOpen
    /\ installed = 0
    /\ nextReq <= MaxRequests
    /\ (phase = "idle" \/ BugSecondEnter)
    /\ LET r == nextReq
           row == sel IN
       /\ nextReq' = nextReq + 1
       /\ reqRow' = [reqRow EXCEPT ![r] = row]
       /\ req' = r
       /\ IF Mode = "current"
            \* fx before: the UI thread itself opens, decodes, replays,
            \* finalizes, and installs before it reads the next key.
            THEN /\ ui' = "busy"
                 /\ phase' = "reading"
                 /\ UNCHANGED <<task, pending>>
            ELSE /\ ui' = "free"
                 /\ phase' = "reading"
                 /\ Begin(r)
    /\ UNCHANGED <<owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED <<sel, workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
    /\ UNCHANGED folder

(* Today's synchronous open, step by step on the UI thread. *)
CurrentOpen ==
    /\ Mode = "current"
    /\ ui = "busy"
    /\ phase = "reading"
    /\ \/ /\ locks[reqRow[req]] = 0
          /\ reqRow[req] \notin othersHold
          /\ locks' = [locks EXCEPT ![reqRow[req]] = 1]
          /\ MoveHere(reqRow[req])
          /\ owner' = [owner EXCEPT ![req] = "ui"]
          /\ phase' = "replaying"
          /\ ui' = "busy"
       \/ /\ Failures
          /\ owner' = [owner EXCEPT ![req] = "failed"]   \* busy elsewhere, or unreadable
          /\ phase' = "idle"
          /\ ui' = "free"
          /\ UNCHANGED <<locks, moved>>
    /\ UNCHANGED <<req, reqRow, nextReq, task, pending, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED <<othersBusy, othersHold, here, restart, refused, launch, fellBack>>
    /\ UNCHANGED extra

CurrentInstall ==
    /\ Mode = "current"
    /\ ui = "busy"
    /\ phase = "replaying"
    /\ installed' = req
    /\ owner' = [owner EXCEPT ![req] = "installed"]
    /\ oldOpen' = FALSE
    /\ pickerOpen' = FALSE
    /\ phase' = "idle"
    /\ ui' = "free"
    /\ UNCHANGED <<req, reqRow, nextReq, task, pending, locks, cancelled, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

(* Whether request r's read asks about the session's folder first:       *)
(* design-b peeks the folder the session saved, without its lock, unless *)
(* the person already answered "n" for this request, or a launch opens it *)
(* here because no listing showed its row.                                *)
AsksFolder(r) ==
    /\ Mode = "design-b"
    /\ reqRow[r] \in ElsewhereSessions \ moved
    /\ r \notin here \cup fellBack
    \* Under BugForkSkipsQuestion a fork opens here without asking.
    /\ ~(BugForkSkipsQuestion /\ reqRow[r] \in Forks)

(* The worker's read: open (and convert), durable state, newest cycle.   *)
(* It checks the cancel flag before it opens; once open, it finishes.     *)
(* A session another fx has open fails busy first, before any question.  *)
(* Then, in design-b, it peeks the session's folder: a session that      *)
(* worked elsewhere ends the read with the ask outcome, which takes no   *)
(* lock, opens nothing, and writes nothing.                               *)
WorkerRead ==
    /\ task.stage = "read"
    /\ ~task.done
    /\ LET r == task.req
           row == reqRow[r] IN
       IF task.abandoned
         THEN /\ task' = [task EXCEPT !.done = TRUE]
              /\ UNCHANGED <<locks, owner, moved>>
         ELSE \/ /\ row \in othersHold
                 \* Under BugAskWhileHeld a read that asks skips this check.
                 /\ ~(BugAskWhileHeld /\ AsksFolder(r))
                 /\ task' = [task EXCEPT !.done = TRUE]   \* busy in another fx
                 /\ owner' = [owner EXCEPT ![r] = "failed"]
                 /\ UNCHANGED <<locks, moved>>
              \/ /\ (row \notin othersHold \/ BugAskWhileHeld)
                 /\ AsksFolder(r)
                 /\ task' = [task EXCEPT !.done = TRUE, !.asks = TRUE]
                 /\ UNCHANGED owner
                 /\ CASE BugCheckAfterOpen ->
                           \* Opens here first, which moves the session, and
                           \* closes it again to ask.
                           /\ locks[row] = 0
                           /\ MoveHere(row)
                           /\ UNCHANGED locks
                      [] BugAskKeepsLock ->
                           \* Takes the lock to peek, and keeps it.
                           /\ locks[row] = 0
                           /\ locks' = [locks EXCEPT ![row] = @ + 1]
                           /\ UNCHANGED moved
                      [] OTHER -> UNCHANGED <<locks, moved>>
              \/ /\ row \notin othersHold
                 /\ ~AsksFolder(r)
                 /\ locks[row] = 0
                 \* A fork's read copies its session without that session's
                 \* lock; under BugForkTakesSourceLock it takes that lock too.
                 /\ locks' = IF BugForkTakesSourceLock /\ row \in Forks
                                THEN [locks EXCEPT ![row] = @ + 1, ![row[2]] = @ + 1]
                                ELSE [locks EXCEPT ![row] = @ + 1]
                 /\ MoveHere(row)
                 /\ owner' = [owner EXCEPT ![r] = "worker"]
                 /\ task' = [task EXCEPT !.done = TRUE]
              \/ /\ Failures
                 /\ task' = [task EXCEPT !.done = TRUE]   \* busy elsewhere or unreadable
                 /\ owner' = [owner EXCEPT ![r] = "failed"]
                 /\ UNCHANGED <<locks, moved>>
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED <<othersBusy, othersHold, here, restart, refused, launch, fellBack>>
    /\ UNCHANGED extra

(* A conversion says something as it runs, such as a file it left out, at *)
(* most once per open: to the task, which the install shows in the opened *)
(* session. Under BugNoticeToShell it goes to the store's hook, which     *)
(* writes the screen: the open transcript, as the UI thread draws it, or  *)
(* a freed one. Esc does not stop a conversion midway. A read that asks   *)
(* about the folder opens nothing, so it converts nothing.                *)
WorkerNotice ==
    /\ task.stage = "read"
    /\ ~task.done
    /\ ~task.told
    /\ (~AsksFolder(task.req) \/ BugCheckAfterOpen)
    /\ task' = [task EXCEPT !.told = TRUE]
    /\ IF BugNoticeToShell
         THEN /\ workerRace' = TRUE
              /\ oldTold' = (oldTold \/ installed = 0)
         ELSE UNCHANGED <<workerRace, oldTold>>
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, owner, locks, cancelled, installed,
                   oldOpen, pickerOpen, quitting, exited, sel, failMark, shellFreed, hidden, card,
                   closed, themesFreed>>
    /\ UNCHANGED folder

(* design-a's replay on the worker. *)
WorkerReplay ==
    /\ Mode = "design-a"
    /\ task.stage = "replay"
    /\ ~task.done
    /\ task' = [task EXCEPT !.done = TRUE]
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

WorkerFinalize ==
    /\ task.stage = "finalize"
    /\ ~task.done
    /\ task' = [task EXCEPT !.done = TRUE]
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

Free(r) ==
    /\ owner' = [owner EXCEPT ![r] = "freed"]
    /\ locks' = IF owner[r] \in {"worker", "ui"} /\ ~BugDropKeepsLock
                  THEN [locks EXCEPT ![reqRow[r]] = @ - 1]
                  ELSE locks

(* After a task ends: start the request queued behind it, if any. *)
NextTask ==
    IF pending # 0 /\ ~quitting
      THEN /\ StartTask(pending) /\ pending' = 0
      ELSE /\ task' = NoTask /\ pending' = pending

(* The UI takes a finished task. *)
PollTask ==
    /\ Mode # "current"
    /\ ~hidden
    /\ task.stage # "none"
    /\ task.done
    /\ ~exited
    /\ LET r == task.req IN
       IF (task.abandoned \/ r \in cancelled) /\ ~(BugInstallAfterCancel /\ owner[r] = "worker")
         THEN /\ (IF owner[r] = "worker" THEN Free(r) ELSE UNCHANGED <<owner, locks>>)
              /\ NextTask
              /\ UNCHANGED <<phase, req, installed, oldOpen, pickerOpen, failMark>>
         ELSE IF task.asks
           \* The session worked in another folder: the picker asks about it.
           \* The task held nothing, and goes.
           THEN /\ NextTask
                /\ phase' = "asking" /\ req' = r
                /\ owner' = [owner EXCEPT ![r] = "asked"]
                /\ UNCHANGED <<locks, installed, oldOpen, pickerOpen, failMark>>
         ELSE IF owner[r] # "worker"
           \* The open failed: the row says why, and the picker stays.
           THEN /\ NextTask
                /\ phase' = "idle" /\ req' = 0
                /\ failMark' = IF RowOf(reqRow[r]) = sel \/ BugFailOnSelection
                                  THEN <<sel, RowOf(reqRow[r])>>
                                  ELSE NoMark   \* a notice names the session
                /\ UNCHANGED <<owner, locks, installed, oldOpen, pickerOpen>>
           ELSE CASE task.stage = "read" ->
                       IF Mode = "design-a"
                         THEN /\ task' = [task EXCEPT !.stage = "replay", !.done = FALSE]
                              /\ phase' = "replaying"
                              /\ req' = r
                              /\ UNCHANGED <<owner, locks, pending, installed, oldOpen, pickerOpen, failMark>>
                         ELSE /\ owner' = [owner EXCEPT ![r] = "ui"]
                              /\ task' = NoTask
                              /\ phase' = "replaying"
                              /\ req' = r
                              /\ UNCHANGED <<locks, pending, installed, oldOpen, pickerOpen, failMark>>
                  [] task.stage = "replay" ->
                       /\ task' = [task EXCEPT !.stage = "finalize", !.done = FALSE]
                       /\ phase' = "finalizing"
                       /\ req' = r
                       /\ UNCHANGED <<owner, locks, pending, installed, oldOpen, pickerOpen, failMark>>
                  [] task.stage = "finalize" ->
                       \/ \* The one atomic install: the old session closes here.
                          /\ owner' = [owner EXCEPT ![r] = "installed"]
                          /\ installed' = r
                          /\ oldOpen' = FALSE
                          /\ pickerOpen' = FALSE
                          /\ task' = NoTask
                          /\ phase' = "idle"
                          /\ req' = 0
                          /\ UNCHANGED <<locks, pending, failMark>>
                       \/ \* The install's own checks refuse the session, such
                          \* as one that saved no model whose provider has none
                          \* now (`resumeModel`). They run first, so the old
                          \* session stays, the open is freed, and its row says
                          \* why. Under BugRefuseAfterTeardown they run after
                          \* the old session closed, as fx did before.
                          /\ Failures
                          /\ Free(r)
                          /\ task' = NoTask
                          /\ phase' = "idle"
                          /\ req' = 0
                          /\ failMark' = IF RowOf(reqRow[r]) = sel \/ BugFailOnSelection
                                            THEN <<sel, RowOf(reqRow[r])>>
                                            ELSE NoMark
                          /\ IF BugRefuseAfterTeardown
                               THEN /\ oldOpen' = FALSE /\ pickerOpen' = FALSE
                               ELSE UNCHANGED <<oldOpen, pickerOpen>>
                          /\ UNCHANGED <<pending, installed>>
    /\ UNCHANGED <<ui, reqRow, nextReq, cancelled, quitting, exited>>
    /\ UNCHANGED <<sel, workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
    /\ UNCHANGED folder

(* design-b: the UI replays a slice, and after the last one hands the    *)
(* projection to the worker to finalize.                                  *)
ReplaySlice ==
    /\ Mode = "design-b"
    /\ phase = "replaying"
    /\ req # 0
    /\ ~quitting
    /\ ~hidden
    /\ task.stage = "none"
    /\ owner[req] = "ui"
    /\ \/ UNCHANGED <<phase, task, owner>>      \* another slice to go
       \/ /\ phase' = "finalizing"
          /\ task' = [stage |-> "finalize", req |-> req, done |-> FALSE, abandoned |-> FALSE, told |-> FALSE, asks |-> FALSE]
          /\ owner' = [owner EXCEPT ![req] = "worker"]
    /\ UNCHANGED <<ui, req, reqRow, nextReq, pending, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

(* What dropping the open the picker shows does: Esc, or the picker      *)
(* closing under it. A folder question holds nothing, so dropping it     *)
(* drops only the question and its refusal mark.                          *)
DropOpen ==
    /\ cancelled' = cancelled \cup {req}
    /\ phase' = "idle"
    /\ req' = 0
    /\ refused' = None
    /\ IF phase = "asking"
         THEN UNCHANGED <<task, pending, owner, locks>>
         ELSE IF pending = req
           THEN /\ pending' = 0 /\ UNCHANGED <<task, owner, locks>>
           ELSE IF task.stage # "none" /\ task.req = req
             THEN /\ task' = [task EXCEPT !.abandoned = TRUE]
                  /\ pending' = pending
                  /\ IF BugEscFreesWorkerResult /\ owner[req] = "worker"
                       THEN Free(req)
                       ELSE UNCHANGED <<owner, locks>>
             ELSE \* The UI holds the replay: free it now.
                  /\ Free(req) /\ UNCHANGED <<task, pending>>

(* Arrow keys move the selection, which clears a failure the row showed. *)
(* While the folder question shows, they drop it as Esc does.            *)
Move ==
    /\ KeysTaken
    /\ pickerOpen
    /\ \E row \in Rows \ {sel} : sel' = row
    /\ failMark' = NoMark
    /\ IF phase = "asking"
         THEN DropOpen
         ELSE UNCHANGED <<phase, req, task, pending, owner, locks, cancelled, refused>>
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, pickerOpen, quitting, exited,
                   workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
    /\ UNCHANGED kept

(* Esc while a row opens: cancel it, keep the picker. *)
CancelOpen ==
    /\ KeysTaken
    /\ phase \in {"reading", "replaying", "finalizing"}
    /\ DropOpen
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED kept

(* Esc with nothing opening closes the picker. *)
ClosePicker ==
    /\ KeysTaken
    /\ pickerOpen
    /\ phase = "idle"
    /\ pickerOpen' = FALSE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled, installed, oldOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

(* "f" on the busy row: the row whose open failed because another fx has *)
(* the session open. A new read forks that session and opens the fork,   *)
(* which no other fx holds and which works where the session does. The   *)
(* model lets any failed row fork; fx offers it only on a busy one.      *)
Fork ==
    /\ Mode = "design-b"
    /\ KeysTaken
    /\ pickerOpen
    /\ installed = 0
    /\ phase = "idle"
    /\ failMark = <<sel, sel>>
    /\ nextReq <= MaxRequests
    /\ LET r == nextReq IN
       /\ nextReq' = nextReq + 1
       /\ reqRow' = [reqRow EXCEPT ![r] = ForkOf(sel)]
       /\ req' = r
       /\ phase' = "reading"
       /\ Begin(r)
    /\ failMark' = NoMark
    /\ UNCHANGED <<ui, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED <<sel, workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
    /\ UNCHANGED folder

(* The folder question: the session last worked in another folder that  *)
(* still exists. It takes the keys: Enter answers it (AnswerGo) and never *)
(* starts another open, and Esc drops it, as an arrow key (Move), a scope *)
(* change, or a list that loads again does: the picker stays, and nothing *)
(* is locked or moved. An edit or a paste changes nothing while it shows. *)
AnswerBack ==
    /\ KeysTaken
    /\ pickerOpen
    /\ phase = "asking"
    /\ DropOpen
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED kept

(* "n": open the session here. A new read of the same row carries the    *)
(* answer, so it skips the folder check, takes the lock, and moves the   *)
(* session to this folder; replay, finalize, and install go on as for    *)
(* any open.                                                              *)
AnswerHere ==
    /\ KeysTaken
    /\ pickerOpen
    /\ phase = "asking"
    /\ nextReq <= MaxRequests
    /\ LET r == nextReq IN
       /\ nextReq' = nextReq + 1
       /\ reqRow' = [reqRow EXCEPT ![r] = reqRow[req]]
       /\ here' = here \cup {r}
       /\ req' = r
       /\ phase' = "reading"
       /\ Begin(r)
    /\ refused' = None
    /\ UNCHANGED <<ui, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED <<othersBusy, othersHold, moved, restart, launch, fellBack>>
    /\ UNCHANGED extra

(* "y" or Enter: restart fx in the session's folder. Only while no other *)
(* instance is open and no turn runs: otherwise fx refuses and the        *)
(* question stays, marked with why (close the other agents, or run        *)
(* `fx --resume <id>` in that folder); "n", Esc, or "y" again answer it. *)
(* A restart exits as quit does: nothing installs, the open session      *)
(* stays until the exit closes it, and nothing moves.                     *)
AnswerGo ==
    /\ KeysTaken
    /\ pickerOpen
    /\ phase = "asking"
    /\ IF othersBusy /\ ~BugRestartOverWork
         THEN /\ refused' = reqRow[req]
              /\ UNCHANGED <<phase, req, quitting, restart, cancelled>>
         ELSE /\ quitting' = TRUE
              /\ restart' = TRUE
              /\ cancelled' = cancelled \cup {req}
              /\ phase' = "idle"
              /\ req' = 0
              /\ refused' = None
    /\ UNCHANGED <<ui, reqRow, nextReq, task, pending, owner, locks, installed, oldOpen, pickerOpen, exited>>
    /\ UNCHANGED <<othersBusy, othersHold, moved, here, launch, fellBack>>
    /\ UNCHANGED extra

(* Another instance of this fx opens or closes, or a turn starts or ends, *)
(* while the picker shows.                                                *)
BusyChange ==
    /\ ~exited /\ ~quitting
    /\ pickerOpen
    /\ othersBusy' = ~othersBusy
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, othersHold, moved, here, restart, refused,
                   launch, fellBack>>
    /\ UNCHANGED extra

(* Another fx process opens or closes a session that worked elsewhere,   *)
(* though not one this process holds the lock on. Opening a session that *)
(* another fx holds fails busy, so this happens only where opens fail.   *)
OtherFxChange ==
    /\ Failures
    /\ ~exited /\ ~quitting
    /\ pickerOpen
    /\ \E row \in Elsewhere :
          IF row \in othersHold
            THEN othersHold' = othersHold \ {row}
            ELSE /\ locks[row] = 0
                 /\ othersHold' = othersHold \cup {row}
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, othersBusy, moved, here, restart, refused,
                   launch, fellBack>>
    /\ UNCHANGED extra

(* Ctrl+C twice, or a signal: stop the open, then exit once the worker is *)
(* done, freeing what it left.                                            *)
Quit ==
    /\ ui = "free"
    /\ ~quitting
    /\ ~exited
    /\ quitting' = TRUE
    /\ cancelled' = IF req # 0 THEN cancelled \cup {req} ELSE cancelled
    /\ pending' = 0
    /\ task' = IF task.stage # "none" THEN [task EXCEPT !.abandoned = TRUE] ELSE task
    /\ IF phase = "replaying" /\ req # 0 /\ owner[req] = "ui"
         THEN Free(req) ELSE UNCHANGED <<owner, locks>>
    /\ phase' = "idle"
    /\ req' = 0
    /\ refused' = None
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, pickerOpen, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED kept

(* Teardown frees the screen once the worker ended. The persistence's end *)
(* hands a running open off (`handed_off`), and `App.deinit` awaits the   *)
(* handed-off tasks (`awaitHandedOffTasks`) before it frees the shell.    *)
FreeShell ==
    /\ quitting
    /\ ~shellFreed
    /\ (task.stage = "none" \/ task.done \/ BugShellFreedBeforeJoin)
    /\ shellFreed' = TRUE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, workerRace, oldTold, hidden, card,
                   closed, themesFreed>>
    /\ UNCHANGED folder

Exit ==
    /\ quitting
    /\ ~exited
    /\ shellFreed
    /\ (task.stage = "none" \/ task.done)
    /\ LET r == task.req IN
       IF task.stage # "none" /\ owner[r] = "worker" THEN Free(r) ELSE UNCHANGED <<owner, locks>>
    /\ task' = NoTask
    /\ exited' = TRUE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, cancelled, installed, oldOpen, pickerOpen, quitting>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

(* The terminal reports a new theme, or `/theme` or another surface       *)
(* chooses one. It waits while the UI replays, or the worker finalizes, a *)
(* transcript in the current theme (`SessionPickerOpen.holdsTheme`);      *)
(* `/theme` keeps its choice until then. Under BugThemeDuringFinalize it  *)
(* lands at once, as the finalize reads the theme.                        *)
ThemeHeld ==
    \/ phase \in {"replaying", "finalizing"}
    \/ /\ task.stage \in {"replay", "finalize"}
       \* An abandoned open never installs: once its worker ended, nothing
       \* reads the theme for it.
       /\ (BugHoldUntilPolled \/ ~(task.abandoned /\ task.done))
       \* A closed instance's task is with the handed-off tasks, which the
       \* hold reads too (`handedOffHoldsTheme`).
       /\ ~(closed /\ BugHandOffDropsHold)
ThemeChange ==
    /\ ui = "free"
    /\ ~exited
    /\ (~ThemeHeld \/ BugThemeDuringFinalize)
    /\ workerRace' = (workerRace \/ (task.stage = "finalize" /\ ~task.done))
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, oldTold, shellFreed, hidden, card,
                   closed, themesFreed>>
    /\ UNCHANGED folder

(* The exit's end frees the themes the session kept                      *)
(* (`releaseAppliedThemes`), which rewrites the theme a finalize reads.   *)
(* Past the handover the exit leaves a running task to the ending process, *)
(* so while the hold stands it leaves the themes too. Under               *)
(* BugReleaseUnderWorker it frees them anyway.                            *)
ReleaseThemes ==
    /\ quitting
    /\ ~exited
    /\ ~themesFreed
    /\ (~ThemeHeld \/ BugReleaseUnderWorker)
    /\ themesFreed' = TRUE
    /\ workerRace' = (workerRace \/ (task.stage = "finalize" /\ ~task.done))
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, oldTold, shellFreed, hidden, card,
                   closed>>
    /\ UNCHANGED folder

(* The person closes this instance, from the agents list or with /close, *)
(* shown or hidden. Its persistence's end drops the open as Esc does and  *)
(* hands a task that still runs to the handed-off tasks                   *)
(* (`SessionPickerOpen.deinit`). The instance never shows again.          *)
CloseInstance ==
    /\ ui = "free" /\ ~exited /\ ~quitting
    /\ ~closed
    /\ closed' = TRUE
    /\ hidden' = TRUE
    /\ card' = FALSE
    /\ pickerOpen' = FALSE
    /\ IF phase # "idle"
         THEN DropOpen
         ELSE UNCHANGED <<cancelled, phase, req, pending, task, owner, locks, refused>>
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed,
                   themesFreed>>
    /\ UNCHANGED kept

(* The input loop of the instance that shows frees a handed-off task once *)
(* it ended (`reapHandedOffTasks`), and the result it still held.         *)
ReapHandedOff ==
    /\ closed
    /\ ~exited
    /\ task.stage # "none"
    /\ task.done
    /\ (IF owner[task.req] = "worker" THEN Free(task.req) ELSE UNCHANGED <<owner, locks>>)
    /\ task' = NoTask
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, pending, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED folder

(* The person shows another instance, and later this one again. Leaving  *)
(* the screen closes the picker and drops its open first, as two Esc     *)
(* presses do (`closeFooterMenusForSwitch` in `AgentsRuntime.show`),     *)
(* unless `keeps` plants the bug.                                        *)
LeaveScreen(keeps) ==
    /\ hidden' = TRUE
    /\ IF pickerOpen /\ ~keeps
         THEN /\ pickerOpen' = FALSE
              /\ IF phase # "idle"
                   THEN DropOpen
                   ELSE UNCHANGED <<cancelled, phase, req, pending, task, owner, locks, refused>>
         ELSE UNCHANGED <<pickerOpen, cancelled, phase, req, pending, task, owner, locks, refused>>
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed,
                   closed, themesFreed>>
    /\ UNCHANGED kept

(* Ctrl+X opens the agents list over whatever shows, the picker too, and *)
(* the person shows another instance.                                    *)
SwitchAway ==
    /\ KeysTaken
    /\ LeaveScreen(BugSwitchKeepsPicker)
    /\ UNCHANGED card

(* A subagent of this instance waits for the person, so its wait card is *)
(* lent to the screen, over the picker, and takes the keys.              *)
LendCard ==
    /\ ui = "free" /\ ~exited /\ ~quitting /\ ~hidden
    /\ ~card
    /\ card' = TRUE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed, hidden,
                   closed, themesFreed>>
    /\ UNCHANGED folder

(* Retry, Cancel, or Stop on the card: the card goes, the picker stays.  *)
AnswerCard ==
    /\ ui = "free" /\ ~exited /\ ~quitting
    /\ card
    /\ card' = FALSE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed, hidden,
                   closed, themesFreed>>
    /\ UNCHANGED folder

(* "Open <name>'s screen" on the card shows the subagent. *)
OpenFromCard ==
    /\ ui = "free" /\ ~exited /\ ~quitting
    /\ card
    /\ card' = FALSE
    /\ LeaveScreen(BugCardKeepsPicker)

(* Another picker takes the footer while this instance shows: a sign-in  *)
(* fx opens for a request, or a picker a background step opens, such as  *)
(* onboarding or a provider switch's key field. Every auth picker opens   *)
(* through `auth_runtime.Runtime.activatePicker`, which closes this one   *)
(* and drops its open first (`closeComposerMenusOf`). No key does this, *)
(* so it can happen while a card is lent.                                 *)
FooterTaken ==
    /\ ui = "free" /\ ~exited /\ ~quitting /\ ~hidden
    /\ pickerOpen
    /\ pickerOpen' = FALSE
    /\ IF phase # "idle" /\ ~BugFooterKeepsOpen
         THEN DropOpen
         ELSE UNCHANGED <<cancelled, phase, req, pending, task, owner, locks, refused>>
    /\ UNCHANGED <<ui, reqRow, nextReq, installed, oldOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed, hidden, card,
                   closed, themesFreed>>
    /\ UNCHANGED kept

SwitchBack ==
    /\ ~exited
    /\ hidden
    \* A closed instance never shows again.
    /\ ~closed
    /\ hidden' = FALSE
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, sel, failMark, workerRace, oldTold, shellFreed, card,
                   closed, themesFreed>>
    /\ UNCHANGED folder

(* The launch's listing lands: it shows LaunchRow, or it cannot, such as  *)
(* when it fails. Polls run while the instance shows, a lent card too.    *)
LaunchPollable ==
    /\ Mode = "design-b"
    /\ ui = "free" /\ ~exited /\ ~quitting /\ ~hidden
    /\ pickerOpen

ListingLands ==
    /\ LaunchPollable
    /\ launch = "waiting"
    /\ launch' \in {"shown", "unshown"}
    /\ UNCHANGED <<ui, phase, req, reqRow, nextReq, task, pending, owner, locks, cancelled,
                   installed, oldOpen, pickerOpen, quitting, exited, fellBack>>
    /\ UNCHANGED extra
    /\ UNCHANGED <<othersBusy, othersHold, moved, here, restart, refused>>

(* Starts request r's read of LaunchRow, as Enter does. *)
LaunchBegins(r) ==
    /\ installed = 0
    /\ phase = "idle"
    /\ nextReq <= MaxRequests
    /\ r = nextReq
    /\ nextReq' = nextReq + 1
    /\ reqRow' = [reqRow EXCEPT ![r] = LaunchRow]
    /\ req' = r
    /\ phase' = "reading"
    /\ Begin(r)
    /\ launch' = "none"

(* The poll whose listing shows the row selects it and starts its open:   *)
(* Enter on that row, so the folder question shows there. An open the     *)
(* person started first runs to its end before.                           *)
LaunchOpensRow ==
    /\ LaunchPollable
    /\ launch = "shown"
    /\ LaunchBegins(nextReq)
    /\ sel' = LaunchRow
    /\ failMark' = NoMark
    /\ UNCHANGED <<ui, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited, fellBack>>
    /\ UNCHANGED <<workerRace, oldTold, shellFreed, hidden, card, closed, themesFreed>>
    /\ UNCHANGED <<othersBusy, othersHold, moved, here, restart, refused>>

(* No listing can show the row: the launch opens the session here, with  *)
(* the line that names both folders, as "n" does, and asks nothing.       *)
LaunchOpensHere ==
    /\ LaunchPollable
    /\ (launch = "unshown" \/ (BugLaunchSkipsQuestion /\ launch = "shown"))
    /\ LaunchBegins(nextReq)
    /\ fellBack' = fellBack \cup {nextReq}
    /\ UNCHANGED <<ui, owner, locks, cancelled, installed, oldOpen, pickerOpen, quitting, exited>>
    /\ UNCHANGED extra
    /\ UNCHANGED <<othersBusy, othersHold, moved, here, restart, refused>>

Next ==
    \/ Enter \/ Move \/ Fork
    \/ ListingLands \/ LaunchOpensRow \/ LaunchOpensHere
    \/ SwitchAway \/ SwitchBack
    \/ LendCard \/ AnswerCard \/ OpenFromCard
    \/ FooterTaken
    \/ CurrentOpen \/ CurrentInstall
    \/ WorkerRead \/ WorkerNotice \/ WorkerReplay \/ WorkerFinalize
    \/ PollTask \/ ReplaySlice
    \/ CancelOpen \/ ClosePicker
    \/ AnswerBack \/ AnswerHere \/ AnswerGo \/ BusyChange \/ OtherFxChange
    \/ ThemeChange
    \/ CloseInstance \/ ReapHandedOff
    \/ Quit \/ FreeShell \/ ReleaseThemes \/ Exit

Spec == Init /\ [][Next]_vars

ReplayLast ==
    /\ ReplaySlice
    /\ phase' = "finalizing"

(* Workers and the UI's polling run; keys may stop at any time. *)
FairSpec ==
    /\ Spec
    /\ WF_vars(CurrentOpen) /\ WF_vars(CurrentInstall)
    /\ WF_vars(WorkerRead) /\ WF_vars(WorkerReplay) /\ WF_vars(WorkerFinalize)
    /\ WF_vars(PollTask) /\ WF_vars(ReplayLast) /\ WF_vars(FreeShell) /\ WF_vars(Exit)
    /\ WF_vars(ReapHandedOff)

-----------------------------------------------------------------------------
(* Rules. *)

(* RULES H3: the UI thread never does the slow steps, so keys and paints go on. *)
UiNeverSlow == ui = "free"

(* design-a's flaw: the replay reads app state the UI thread changes. Nor *)
(* does the worker write the screen, or read a theme a change rewrites.   *)
NoWorkerReadsAppState == task.stage # "replay" /\ ~workerRace

(* An open Esc, a picker close, or quit cancelled never installs. *)
NoHalfOpen == installed # 0 => installed \notin cancelled

(* A second Enter opens nothing extra: at most one open the person waits on. *)
Live == {r \in Reqs : reqRow[r] # None /\ r \notin cancelled /\ owner[r] \in {"none", "worker", "ui"}}
OneOpen == Cardinality(Live) <= 1

(* Nothing is freed while the worker can still touch it (no use after   *)
(* free), and a result the worker holds belongs to its task.            *)
NoUseAfterFree ==
    \A r \in Reqs :
        /\ owner[r] \in {"freed", "asked"} => ~(task.stage # "none" /\ task.req = r)
        /\ owner[r] = "worker" => (task.stage # "none" /\ task.req = r)

(* One writer per session (RULES D2): this process never holds a lock twice. *)
OneLockPerSession == \A row \in Sessions : locks[row] <= 1

(* RULES D2: this process never holds the lock of a session another fx has   *)
(* open: a fork copies such a session without it.                         *)
NoLockOnHeld == \A row \in othersHold : locks[row] = 0

(* RULES D7: once nothing is in flight, the only lock left is the installed  *)
(* session's. A folder question has nothing in flight.                    *)
Quiet == task.stage = "none" /\ pending = 0 /\ phase \in {"idle", "asking"}
LocksOwned ==
    Quiet => \A row \in Sessions :
        locks[row] = IF installed # 0 /\ reqRow[installed] = row THEN 1 ELSE 0

(* The open session stays open, its transcript as it was, until the one  *)
(* atomic install.                                                        *)
OldKeptUntilInstall == (installed = 0) = oldOpen /\ ~oldTold

(* Teardown frees the screen only once the worker cannot touch it.       *)
ShellOutlivesWorker == shellFreed => (task.stage = "none" \/ task.done)

(* An open runs only while its picker shows: whatever closes the picker  *)
(* drops the open too, so it never installs over what took the footer.   *)
OpenNeedsPicker == phase # "idle" => pickerOpen

(* A failure marks the row whose open failed, never another one (RULES D10). *)
FailureOnItsRow == failMark[1] = failMark[2]

(* No thread or lock outlives exit. *)
ExitClean == exited => (task.stage = "none" /\ LocksOwned)

(* The rows the person answered "n" for, open here, and the row a launch *)
(* opened here because no listing showed it (LaunchAsksWhenShown).        *)
AnsweredHere == {reqRow[r] : r \in here \cup fellBack}

(* A session that worked in another folder is never locked by this       *)
(* process, nor moved here, before the person answers "n" for it, or      *)
(* before a launch that names it finds no listing that shows its row.     *)
NoMoveBeforeAnswer ==
    \A row \in ElsewhereSessions :
        (locks[row] > 0 \/ row \in moved) => row \in AnsweredHere

(* fx restarts in a session's folder only while no other instance is     *)
(* open and no turn runs.                                                 *)
NoRestartOverWork == restart => ~othersBusy

(* A restart installs nothing, so the open session stays until the exit  *)
(* closes it (OldKeptUntilInstall) and no lock outlives it (ExitClean).   *)
RestartKeepsOld == restart => installed = 0

(* The read asks about a session's folder only while no other fx has the *)
(* session open: a busy session fails first, so no question shows for   *)
(* it.                                                                    *)
AskOnlyWhenFree ==
    [][(~task.asks /\ task'.asks) => reqRow[task.req] \notin othersHold]_vars

(* The folder question holds nothing: no task, no queued open, and no    *)
(* lock on the row it asks about.                                         *)
AskHoldsNothing ==
    phase = "asking" =>
        /\ req # 0
        /\ owner[req] = "asked"
        /\ task.stage = "none"
        /\ pending = 0
        /\ locks[reqRow[req]] = 0

(* A refused "y" marks only the question that shows, for its own row.    *)
RefusedOnItsQuestion == refused # None => (phase = "asking" /\ refused = reqRow[req])

(* A launch opens its session here without a question only when no      *)
(* listing showed its row: a row that shows gets the question, as Enter  *)
(* on it does.                                                             *)
LaunchAsksWhenShown == [][fellBack' # fellBack => launch = "unshown"]_vars

Rules ==
    /\ TypeOK
    /\ NoHalfOpen
    /\ OneOpen
    /\ NoUseAfterFree
    /\ OneLockPerSession
    /\ NoLockOnHeld
    /\ LocksOwned
    /\ OldKeptUntilInstall
    /\ ExitClean
    /\ ShellOutlivesWorker
    /\ FailureOnItsRow
    /\ OpenNeedsPicker
    /\ NoMoveBeforeAnswer
    /\ NoRestartOverWork
    /\ RestartKeepsOld
    /\ AskHoldsNothing
    /\ RefusedOnItsQuestion
(* An open nobody cancels ends: installed, failed with its reason shown, *)
(* or asked about its folder. And a cancelled one gives its lock back.   *)
(* The question itself ends only on an answer or a closer, and nothing   *)
(* makes the person answer.                                               *)
OpensSettle ==
    \A r \in Reqs :
        (reqRow[r] # None) ~> (installed = r \/ owner[r] \in {"failed", "freed", "asked"} \/ (r \in cancelled /\ owner[r] = "none")
                               \* An open abandoned on a hidden instance is freed only once it
                               \* shows again.
                               \/ hidden)
LocksComeBack == <>[](Quiet \/ exited) => <>[]LocksOwned
(* A hidden instance's abandoned open does not hold the theme for ever.  *)
ThemeNotWedged == <>[]hidden => <>[]~ThemeHeld
=============================================================================
