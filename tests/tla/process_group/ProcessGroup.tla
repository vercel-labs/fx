---------------------------- MODULE ProcessGroup ----------------------------
(***************************************************************************)
(* A child that fx runs in a process group of its own                     *)
(* (`src/core/shared/process_group.zig`), such as a custom connection's   *)
(* sign-in helper (`src/core/auth/command_helper.zig`). The group lets fx *)
(* kill what the child started when the run ends, but it also keeps the   *)
(* terminal's signals from the child. So when an ending signal (SIGINT,    *)
(* SIGTERM, or SIGHUP) ends fx, fx must kill the group itself.            *)
(*                                                                         *)
(* A run enters before it spawns its child and lists the child's group    *)
(* right after the spawn. When the child exits, the time limit comes, or  *)
(* the run is cancelled, the run kills the group and leaves. While a run  *)
(* is in flight, a signal that no other part of fx handles goes to the    *)
(* forwarder: it records the signal and kills every listed group. fx then *)
(* ends by that signal as soon as no run is in flight: the forwarder ends *)
(* it when none is, and otherwise the last run to leave does. A run that  *)
(* lists its child after the signal kills its own group, and no run       *)
(* starts after it. A signal that another part of fx handles (the         *)
(* terminal UI's close, `fx ask`'s cancel) and fx's normal exit end fx    *)
(* through `stopAll`: no run starts any more, every listed group is       *)
(* killed, and fx waits until no run is in flight. An ignored signal      *)
(* stays ignored.                                                          *)
(*                                                                         *)
(* Another part of fx may install its own handler for a signal at any     *)
(* time and later put back what it found. It puts a signal's default back *)
(* only after its stop: the terminal UI gives its handlers back when the  *)
(* window hangs up while no turn runs, after the close's own stop         *)
(* (`closeOnHangup` in `src/core/app/app_lifecycle.zig`, `stopEvery`),    *)
(* which closes the door, so no run starts from then on, kills the listed *)
(* groups, and waits until no run is in flight (HangupStop).              *)
(* A process that leaves the group (setsid) and SIGKILL to fx are out of  *)
(* scope.                                                                  *)
(*                                                                         *)
(* UseForwarder:      a default signal goes to the forwarder while a run  *)
(*                    is in flight; otherwise it ends fx at once (fx      *)
(*                    before the change)                                   *)
(* UseStopAll:        a handler of fx's own and the normal exit end fx    *)
(*                    through stopAll; otherwise at once                   *)
(* UseQuietForwarder: the forwarder ends fx only when no run is in        *)
(*                    flight; otherwise at once, which misses a child     *)
(*                    spawned but not yet listed                           *)
(* UseListCheck:      a run looks for a stop right after it lists its     *)
(*                    child                                                *)
(* UseLeaveCheck:     the last run to leave ends fx by the signal the     *)
(*                    forwarder recorded                                   *)
(* UseKillFirst:      a run kills its group before it leaves              *)
(* UseWait:           stopAll waits until no run is in flight             *)
(* KeepIgnored:       the forwarder never takes an ignored signal         *)
(* RestoreOwn:        the last run to leave puts a default back only      *)
(*                    while the forwarder still holds the signal          *)
(* UseHangupDoor:     the hang-up's stop closes the door; otherwise a run *)
(*                    can start after it, before the default comes back   *)
(*                    (the idle hang-up of #4464)                          *)
(***************************************************************************)
EXTENDS Naturals, FiniteSets

CONSTANTS Runs, Sigs,
          UseForwarder, UseStopAll, UseQuietForwarder, UseListCheck,
          UseLeaveCheck, UseKillFirst, UseWait, KeepIgnored, RestoreOwn,
          UseHangupDoor

VARIABLES fx,        \* "running" or "ended"
          endedBy,   \* the signal fx ended by, "exit", or "none"
          start,     \* who handled each signal when fx started
          disp,      \* who handles each signal now: "dfl", "ign", "fx", "fwd"
          mine,      \* the signals the forwarder took from their default
          rs,        \* each run's step
          group,     \* "none", "alive" (some member lives), or "dead"
          listed,    \* the run's group is in the list the forwarder kills
          inflight,  \* runs that entered and have not left
          pending,   \* the signal the forwarder recorded, or "none"
          hcheck,    \* the forwarder for that signal has its last step left
          owner,     \* the stop path of fx's own handlers and exit
          osig,      \* the signal or "exit" that started it
          stopping,  \* stopAll has begun: no run may start
          sent,      \* the signals that arrived, each at most once
          fs,        \* another part of fx: "none", "installed", "restored"
          fh,        \* the handler it installed
          fsaved,    \* what it found and puts back
          hung       \* the window's hang-up while no turn runs: "none", or
                     \* "stopped" once its stop ran

vars == <<fx, endedBy, start, disp, mine, rs, group, listed, inflight,
          pending, hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

Handlers == {"dfl", "ign", "fx"}
RunStates == {"idle", "in", "spawned", "listed", "running", "exited",
              "cleaned", "left", "late", "done"}

TypeOK ==
    /\ fx \in {"running", "ended"}
    /\ endedBy \in Sigs \cup {"none", "exit"}
    /\ start \in [Sigs -> Handlers]
    /\ disp \in [Sigs -> Handlers \cup {"fwd"}]
    /\ mine \in [Sigs -> BOOLEAN]
    /\ rs \in [Runs -> RunStates]
    /\ group \in [Runs -> {"none", "alive", "dead"}]
    /\ listed \in [Runs -> BOOLEAN]
    /\ inflight \in 0..Cardinality(Runs)
    /\ pending \in Sigs \cup {"none"}
    /\ hcheck \in [Sigs -> BOOLEAN]
    /\ owner \in {"idle", "stopping", "waiting"}
    /\ osig \in Sigs \cup {"none", "exit"}
    /\ stopping \in BOOLEAN
    /\ sent \in SUBSET Sigs
    /\ fs \in [Sigs -> {"none", "installed", "restored"}]
    /\ fh \in [Sigs -> {"none", "fx", "ign"}]
    /\ fsaved \in [Sigs -> {"none", "dfl", "ign", "fx", "fwd"}]
    /\ hung \in {"none", "stopped"}

Init ==
    /\ fx = "running"
    /\ endedBy = "none"
    /\ start \in [Sigs -> Handlers]
    /\ disp = start
    /\ mine = [s \in Sigs |-> FALSE]
    /\ rs = [r \in Runs |-> "idle"]
    /\ group = [r \in Runs |-> "none"]
    /\ listed = [r \in Runs |-> FALSE]
    /\ inflight = 0
    /\ pending = "none"
    /\ hcheck = [s \in Sigs |-> FALSE]
    /\ owner = "idle"
    /\ osig = "none"
    /\ stopping = FALSE
    /\ sent = {}
    /\ fs = [s \in Sigs |-> "none"]
    /\ fh = [s \in Sigs |-> "none"]
    /\ fsaved = [s \in Sigs |-> "none"]
    /\ hung = "none"

Running == fx = "running"
Stopped == pending /= "none" \/ stopping

\* `killLive`: every listed group that lives is killed.
KillListed == [r \in Runs |-> IF listed[r] /\ group[r] = "alive" THEN "dead" ELSE group[r]]

\* ---- a run ----

\* The forwarder takes a signal that is at its default (and, without
\* KeepIgnored, an ignored one too) when the first run enters.
Takes(s) == disp[s] = "dfl" \/ (~KeepIgnored /\ disp[s] = "ign")

\* A run enters, unless a stop has begun: then it starts no child.
Enter(r) ==
    /\ Running
    /\ rs[r] = "idle"
    /\ IF Stopped
       THEN /\ rs' = [rs EXCEPT ![r] = "done"]
            /\ UNCHANGED <<disp, mine, inflight, hung>>
       ELSE /\ rs' = [rs EXCEPT ![r] = "in"]
            /\ inflight' = inflight + 1
            /\ IF UseForwarder /\ inflight = 0
               THEN /\ disp' = [s \in Sigs |-> IF Takes(s) THEN "fwd" ELSE disp[s]]
                    /\ mine' = [s \in Sigs |-> Takes(s)]
               ELSE UNCHANGED <<disp, mine, hung>>
    /\ UNCHANGED <<fx, endedBy, start, group, listed, pending, hcheck, owner,
                   osig, stopping, sent, fs, fh, fsaved, hung>>

Spawn(r) ==
    /\ Running
    /\ rs[r] = "in"
    /\ rs' = [rs EXCEPT ![r] = "spawned"]
    /\ group' = [group EXCEPT ![r] = "alive"]
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, listed, inflight, pending,
                   hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* The spawn fails: there is no child, and the run goes on to leave.
SpawnFails(r) ==
    /\ Running
    /\ rs[r] = "in"
    /\ rs' = [rs EXCEPT ![r] = "exited"]
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, group, listed, inflight,
                   pending, hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

List(r) ==
    /\ Running
    /\ rs[r] = "spawned"
    /\ rs' = [rs EXCEPT ![r] = "listed"]
    /\ listed' = [listed EXCEPT ![r] = TRUE]
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, group, inflight, pending,
                   hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* Right after it lists its child, a run kills the group itself when a stop
\* has begun: a kill that came between the spawn and the list missed it.
ListCheck(r) ==
    /\ Running
    /\ rs[r] = "listed"
    /\ rs' = [rs EXCEPT ![r] = "running"]
    /\ group' = IF UseListCheck /\ Stopped /\ group[r] = "alive"
                THEN [group EXCEPT ![r] = "dead"]
                ELSE group
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, listed, inflight, pending,
                   hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* The child exits, the time limit comes, or the run is cancelled: the run
\* stops waiting. What the child started can still live in its group.
Finish(r) ==
    /\ Running
    /\ rs[r] = "running"
    /\ rs' = [rs EXCEPT ![r] = "exited"]
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, group, listed, inflight,
                   pending, hcheck, owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* The run kills what is left in its group (`kill(-pid)`) and takes the
\* group off the list. With UseKillFirst it does so before it leaves.
Kill(r) ==
    /\ Running
    /\ \/ /\ UseKillFirst
          /\ rs[r] = "exited"
          /\ rs' = [rs EXCEPT ![r] = "cleaned"]
       \/ /\ ~UseKillFirst
          /\ rs[r] = "late"
          /\ rs' = [rs EXCEPT ![r] = "done"]
    /\ group' = IF group[r] = "alive" THEN [group EXCEPT ![r] = "dead"] ELSE group
    /\ listed' = [listed EXCEPT ![r] = FALSE]
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, inflight, pending, hcheck,
                   owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* The run leaves. The last one out puts each signal the forwarder took
\* back to its default (with RestoreOwn, only while the forwarder still
\* holds it).
Leave(r) ==
    /\ Running
    /\ rs[r] = IF UseKillFirst THEN "cleaned" ELSE "exited"
    /\ rs' = [rs EXCEPT ![r] = "left"]
    /\ inflight' = inflight - 1
    /\ IF inflight = 1
       THEN /\ disp' = [s \in Sigs |->
                          IF mine[s] /\ (disp[s] = "fwd" \/ ~RestoreOwn)
                          THEN "dfl" ELSE disp[s]]
            /\ mine' = [s \in Sigs |-> FALSE]
       ELSE UNCHANGED <<disp, mine, hung>>
    /\ UNCHANGED <<fx, endedBy, start, group, listed, pending, hcheck, owner,
                   osig, stopping, sent, fs, fh, fsaved, hung>>

\* Then, with no run left in flight, it ends fx by the signal the forwarder
\* recorded.
LeaveCheck(r) ==
    /\ Running
    /\ rs[r] = "left"
    /\ rs' = [rs EXCEPT ![r] = IF UseKillFirst THEN "done" ELSE "late"]
    /\ IF UseLeaveCheck /\ inflight = 0 /\ pending /= "none"
       THEN /\ fx' = "ended"
            /\ endedBy' = pending
       ELSE UNCHANGED <<fx, endedBy, hung>>
    /\ UNCHANGED <<start, disp, mine, group, listed, inflight, pending, hcheck,
                   owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* ---- the signals ----

\* An ending signal arrives, each at most once. Its default ends fx at once,
\* an ignored one does nothing, the forwarder records it and kills every
\* listed group, and a handler of fx's own starts the stop path.
Send(s) ==
    /\ Running
    /\ s \notin sent
    /\ sent' = sent \cup {s}
    /\ CASE disp[s] = "dfl" ->
              /\ fx' = "ended"
              /\ endedBy' = s
              /\ UNCHANGED <<group, pending, hcheck, owner, osig, hung>>
         [] disp[s] = "ign" ->
              UNCHANGED <<fx, endedBy, group, pending, hcheck, owner, osig, hung>>
         [] disp[s] = "fwd" ->
              /\ pending' = IF pending = "none" THEN s ELSE pending
              /\ group' = KillListed
              /\ hcheck' = [hcheck EXCEPT ![s] = TRUE]
              /\ UNCHANGED <<fx, endedBy, owner, osig, hung>>
         [] disp[s] = "fx" ->
              /\ IF owner = "idle"
                 THEN /\ owner' = "stopping"
                      /\ osig' = s
                 ELSE UNCHANGED <<owner, osig, hung>>
              /\ UNCHANGED <<fx, endedBy, group, pending, hcheck, hung>>
    /\ UNCHANGED <<start, disp, mine, rs, listed, inflight, stopping, fs, fh, fsaved, hung>>

\* The forwarder's last step. With UseQuietForwarder it ends fx only when no
\* run is in flight; otherwise the last run to leave does.
ForwarderCheck(s) ==
    /\ Running
    /\ hcheck[s]
    /\ hcheck' = [hcheck EXCEPT ![s] = FALSE]
    /\ IF inflight = 0 \/ ~UseQuietForwarder
       THEN /\ fx' = "ended"
            /\ endedBy' = pending
       ELSE UNCHANGED <<fx, endedBy, hung>>
    /\ UNCHANGED <<start, disp, mine, rs, group, listed, inflight, pending,
                   owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* fx's normal exit starts the same stop path as a handler of its own.
Exit ==
    /\ Running
    /\ owner = "idle"
    /\ owner' = "stopping"
    /\ osig' = "exit"
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, rs, group, listed, inflight,
                   pending, hcheck, stopping, sent, fs, fh, fsaved, hung>>

\* `stopAll`: no run starts any more, and every listed group is killed.
\* Without UseStopAll, fx ends at once.
OwnerStop ==
    /\ Running
    /\ owner = "stopping"
    /\ IF UseStopAll
       THEN /\ stopping' = TRUE
            /\ group' = KillListed
            /\ owner' = "waiting"
            /\ UNCHANGED <<fx, endedBy, hung>>
       ELSE /\ fx' = "ended"
            /\ endedBy' = osig
            /\ UNCHANGED <<stopping, group, owner, hung>>
    /\ UNCHANGED <<start, disp, mine, rs, listed, inflight, pending, hcheck,
                   osig, sent, fs, fh, fsaved, hung>>

\* Then it waits until no run is in flight, kills the listed groups once
\* more, and ends fx. Without UseWait it does not wait.
OwnerEnd ==
    /\ Running
    /\ owner = "waiting"
    /\ inflight = 0 \/ ~UseWait
    /\ group' = KillListed
    /\ fx' = "ended"
    /\ endedBy' = osig
    /\ UNCHANGED <<start, disp, mine, rs, listed, inflight, pending, hcheck,
                   owner, osig, stopping, sent, fs, fh, fsaved, hung>>

\* ---- another part of fx ----

\* It installs its own handler for a signal, once, and keeps what it found.
ForeignInstall(s, h) ==
    /\ Running
    /\ fs[s] = "none"
    /\ fs' = [fs EXCEPT ![s] = "installed"]
    /\ fh' = [fh EXCEPT ![s] = h]
    /\ fsaved' = [fsaved EXCEPT ![s] = disp[s]]
    /\ disp' = [disp EXCEPT ![s] = h]
    /\ UNCHANGED <<fx, endedBy, start, mine, rs, group, listed, inflight,
                   pending, hcheck, owner, osig, stopping, sent, hung>>

\* The window hangs up while no turn runs, and the close's own stop runs,
\* once: it closes the door (with UseHangupDoor), kills every listed group,
\* and waits until no run is in flight (`process_group.stopEvery`).
HangupStop ==
    /\ Running
    /\ hung = "none"
    /\ inflight = 0
    /\ hung' = "stopped"
    /\ stopping' = (stopping \/ UseHangupDoor)
    /\ group' = KillListed
    /\ UNCHANGED <<fx, endedBy, start, disp, mine, rs, listed, inflight,
                   pending, hcheck, owner, osig, sent, fs, fh, fsaved>>

\* It puts back what it found: a default only after the hang-up's stop.
ForeignRestore(s) ==
    /\ Running
    /\ fs[s] = "installed"
    /\ fsaved[s] /= "dfl" \/ hung = "stopped"
    /\ fs' = [fs EXCEPT ![s] = "restored"]
    /\ disp' = [disp EXCEPT ![s] = fsaved[s]]
    /\ UNCHANGED <<fx, endedBy, start, mine, rs, group, listed, inflight,
                   pending, hcheck, owner, osig, stopping, sent, fh, fsaved, hung>>

RunStep(r) ==
    \/ Spawn(r) \/ SpawnFails(r) \/ List(r) \/ ListCheck(r) \/ Finish(r)
    \/ Kill(r) \/ Leave(r) \/ LeaveCheck(r)

Next ==
    \/ \E r \in Runs : Enter(r) \/ RunStep(r)
    \/ \E s \in Sigs : Send(s) \/ ForwarderCheck(s) \/ ForeignRestore(s)
    \/ \E s \in Sigs, h \in {"fx", "ign"} : ForeignInstall(s, h)
    \/ Exit \/ OwnerStop \/ OwnerEnd \/ HangupStop

Spec ==
    /\ Init
    /\ [][Next]_vars
    /\ \A r \in Runs : WF_vars(RunStep(r))
    /\ \A s \in Sigs : WF_vars(ForwarderCheck(s))
    /\ WF_vars(OwnerStop)
    /\ WF_vars(OwnerEnd)

\* ---- properties ----

\* Nothing a run started outlives fx.
NoGroupAfterEnd == fx = "ended" => \A r \in Runs : group[r] /= "alive"

\* Once a stop has begun, a run past its list check has no live group.
PromptStop == Stopped => \A r \in Runs : rs[r] = "running" => group[r] /= "alive"

\* A signal fx was started to ignore stays ignored, unless another part of
\* fx changes it.
IgnoredStaysIgnored ==
    \A s \in Sigs : (start[s] = "ign" /\ fs[s] = "none") => disp[s] = "ign"

\* A handler another part of fx installed stays until it puts back its own.
ForeignKept == \A s \in Sigs : fs[s] = "installed" => disp[s] = fh[s]

\* fx ends only by a signal that arrived or by its normal exit.
EndedByCause == fx = "ended" => endedBy \in sent \cup {"exit"}

\* A recorded signal and a stop that began both end fx.
Ends == (pending /= "none" \/ owner /= "idle") ~> fx = "ended"

=============================================================================
