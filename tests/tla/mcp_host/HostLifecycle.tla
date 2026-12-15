---- MODULE HostLifecycle ----
\* fx's MCP host lifecycle, as the shell runs it.
\*
\* Code (vercel-labs/fx):
\*   - src/core/app/app_mcp_runtime.zig: loadHost, refreshHost (a check:
\*     reloadHost when the config stamp changed since the last load, or a
\*     `/mcp` command changed the config), reloadHost (the host takes the
\*     config in place, then startHostServers), leaseHost/releaseHost,
\*     destroyHost (process exit: signalServersForExit, nothing waits),
\*     refreshHostStatus/hostStatusLine.
\*   - src/main.zig: the checks. refreshMcpHostForPrompt (a prompt sent with
\*     no turn running or queued), runMcpVerbs and openMcpHostMenu (a `/mcp`
\*     command or the menu), applyMcpHostReload (the tick after `/mcp`
\*     changed the config).
\*   - app_mcp_runtime.zig noteFirstUse: the person's first prompt
\*     (input_submit_runtime.zig) or `/mcp` command or menu (main.zig
\*     runMcpVerbs, openMcpHostMenu) calls startUnlistedServers, which prepares every
\*     server whose tool names fx did not keep from a last list
\*     (`saved_tool_names.zig`, runtime.zig `.need_unlisted`). The first frame
\*     starts none, so a launch runs no MCP process.
\*   - src/core/mcp_host/runtime.zig: one owner thread per Runtime (start,
\*     run, deinit); `.need` skips held servers (handle, `.need`); publish
\*     turns held reasons and engine phases into statuses; reload
\*     (applyReload, dropServer) and drain's hold while a dropped server's
\*     process stops (src/mcp/engine.zig reload, keeps, stopping).
\*   - src/core/mcp_host/menu.zig statusLine: the status line text.
\*   - src/mcp/io/process.zig signalAllForExit: SIGTERM to every process of
\*     every engine in the program.
\*
\* The config files change through `/mcp` in this session or from outside
\* it: `fx mcp` in a shell, another fx, an edit. `decision` is the files and
\* `loaded` what the host last loaded; the host catches up at the next check.
\*
\* One host is one Runtime and its owner thread. A reload takes the changed
\* config in that host: a server whose config is the same keeps its state
\* and its process, a removed one's process stops, and one approved or added
\* back starts once no process of it is left. A lease is a `/mcp` verb, a
\* status refresh, or a call using the host; a reload no longer waits for
\* one. When the config empties, or was empty, the shell swaps hosts
\* instead, and the new one also waits for every retired host's processes;
\* that only narrows what the model allows, so it is left out here (Hosts == {1}).
\* HostSwap.tla models the swap, with the leases an old host keeps.
\*
\* Server states per host (runtime.zig State, folded):
\*   absent       not in the config (removed)
\*   waiting      held: a project server waiting for approval
\*   rejected     held: a project server the user rejected
\*   idle         not needed yet
\*   starting     connecting, in its first attempt since the host loaded its
\*                config (`connecting`); it needs nothing from the person,
\*                so the status line says nothing of it
\*   ready, needs_login
\*   failed       the engine gave up, or the server keeps failing: it backs
\*                off and no attempt made it ready (`retrying` or a later
\*                `connecting`, `Status.keeps_failing`); the status line names
\*                it either way
\* Processes: `procs` are live server processes the host runs, `stopping`
\* those it let go of (stdin closed) that haven't exited yet, and `termed`
\* those sent SIGTERM at quit. A server has at most one of each.
EXTENDS Naturals, FiniteSets

CONSTANTS
    Servers,    \* server names
    Project,    \* those from ./.fx/mcp.json, which start waiting for approval
    Reachable,  \* those whose command starts and answers
    NeedsAuth,  \* reachable HTTP servers that answer 401 until a sign-in
    Listed,     \* those whose tool names fx kept from a last list
    MaxReloads, \* bound on config changes, each loaded by at most one reload
    MaxLeases   \* bound on leases one host holds at once

ASSUME Project \subseteq Servers /\ Reachable \subseteq Servers /\ NeedsAuth \subseteq Reachable /\ Listed \subseteq Servers
ASSUME MaxReloads \in Nat /\ MaxLeases \in Nat

\* One host: a reload keeps it.
Hosts == {1}
States == {"absent", "waiting", "rejected", "idle", "starting", "ready", "needs_login", "failed"}
Decisions == {"ok", "pending", "approved", "rejected", "removed"}
Changes == {"approved", "rejected", "removed", "ok"}
Lines == [k : {"none", "attn", "many", "conn"}, who : Servers \cup {""}, why : {"", "waiting", "login", "failed"}, r : 0..10, e : 0..10]
NoLine == [k |-> "none", who |-> "", why |-> "", r |-> 0, e |-> 0]

VARIABLES
    decision,   \* [Servers -> Decisions]: the config files and project trust now
    loaded,     \* [Servers -> Decisions]: as the host last loaded them
    cur,        \* the host the shell uses
    alive,      \* [Hosts -> BOOLEAN]: its owner thread runs
    retired,    \* [Hosts -> BOOLEAN]: replaced by a reload
    leases,     \* [Hosts -> 0..MaxLeases]
    st,         \* [Hosts -> [Servers -> States]]
    procs,      \* SUBSET (Hosts \X Servers)
    stopping,   \* SUBSET (Hosts \X Servers)
    termed,     \* SUBSET (Hosts \X Servers)
    used,       \* the person sent a prompt or used `/mcp`
    needed,     \* ghost: SUBSET Servers that something needed (`Need`)
    quit,       \* fx exited
    shown,      \* the status line's MCP text, as last refreshed
    refreshed,  \* the step just taken was a status refresh
    heldAt,     \* ghost: [Hosts -> SUBSET Servers] held as of the last reload
    reloads     \* config changes so far, for the bound

vars == <<decision, cur, alive, retired, leases, st, procs, stopping, termed, used, needed, quit, shown, refreshed, heldAt, reloads, loaded>>

D0 == [s \in Servers |-> IF s \in Project THEN "pending" ELSE "ok"]

\* config.zig heldFor, and what publish shows for it.
Initial(d, s) == CASE d[s] = "removed" -> "absent"
                   [] d[s] = "pending" -> "waiting"
                   [] d[s] = "rejected" -> "rejected"
                   [] OTHER -> "idle"
Held(d) == {s \in Servers : Initial(d, s) \in {"absent", "waiting", "rejected"}}
\* runtime.zig `.need`: a held server is skipped.
Started(x) == IF x = "idle" THEN "starting" ELSE x

\* menu.zig statusLine, without news, a sign-in, or config notes: it names
\* the servers that need attention, and says nothing about MCP otherwise, a
\* server that only connects included. "conn" stays in `Lines` so that a run
\* whose status line counts connecting servers ("MCP: connecting N") is read
\* and refused.
Needy(h) == {s \in Servers : st[h][s] \in {"waiting", "needs_login", "failed"}}
Connecting(h) == {s \in Servers : st[h][s] = "starting"}
Why(x) == CASE x = "waiting" -> "waiting" [] x = "needs_login" -> "login" [] OTHER -> "failed"
Line(h) ==
    IF Cardinality(Needy(h)) = 1
    THEN LET s == CHOOSE x \in Needy(h) : TRUE
         IN [k |-> "attn", who |-> s, why |-> Why(st[h][s]), r |-> 0, e |-> 0]
    ELSE IF Cardinality(Needy(h)) > 1
    THEN [k |-> "many", who |-> "", why |-> "", r |-> Cardinality(Needy(h)), e |-> 0]
    ELSE NoLine

Of(h) == {p \in procs : p[1] = h}
Live == procs \cup stopping

TypeOK ==
    /\ decision \in [Servers -> Decisions]
    /\ loaded \in [Servers -> Decisions]
    /\ cur \in Hosts
    /\ alive \in [Hosts -> BOOLEAN]
    /\ retired \in [Hosts -> BOOLEAN]
    /\ leases \in [Hosts -> 0..MaxLeases]
    /\ st \in [Hosts -> [Servers -> States]]
    /\ procs \subseteq Hosts \X Servers
    /\ stopping \subseteq Hosts \X Servers
    /\ termed \subseteq Hosts \X Servers
    /\ used \in BOOLEAN /\ needed \subseteq Servers /\ quit \in BOOLEAN /\ refreshed \in BOOLEAN
    /\ shown \in Lines
    /\ heldAt \in [Hosts -> SUBSET Servers]
    /\ reloads \in 0..MaxReloads

Init ==
    /\ decision = D0
    /\ loaded = D0
    /\ cur = 1
    /\ alive = [h \in Hosts |-> h = 1]
    /\ retired = [h \in Hosts |-> FALSE]
    /\ leases = [h \in Hosts |-> 0]
    /\ st = [h \in Hosts |-> [s \in Servers |-> IF h = 1 THEN Initial(D0, s) ELSE "absent"]]
    /\ procs = {} /\ stopping = {} /\ termed = {}
    /\ used = FALSE /\ needed = {} /\ quit = FALSE
    /\ shown = NoLine /\ refreshed = FALSE
    /\ heldAt = [h \in Hosts |-> IF h = 1 THEN Held(D0) ELSE {}]
    /\ reloads = 0

\* The servers a start of the unlisted ones prepares: every one whose tool
\* names fx did not keep. The rest wait until something needs them.
StartUnlisted(sts) == [s \in Servers |-> IF s \in Listed THEN sts[s] ELSE Started(sts[s])]

\* noteFirstUse -> startUnlistedServers, at the person's first prompt or `/mcp`
\* command only.
FirstUse ==
    /\ ~used /\ ~quit
    /\ used' = TRUE
    /\ st' = [st EXCEPT ![cur] = StartUnlisted(st[cur])]
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, procs, stopping, termed, needed, quit, shown, heldAt, reloads, loaded>>

\* Something needs a server's tools: a tool search, `/mcp show`, a call.
Need(s) ==
    /\ ~quit /\ st[cur][s] = "idle"
    /\ st' = [st EXCEPT ![cur][s] = "starting"]
    /\ needed' = needed \cup {s}
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, procs, stopping, termed, used, quit, shown, heldAt, reloads, loaded>>

\* The owner thread starts the server's process: only once no process of
\* that server is live, even one a reload let go of that still stops, so a
\* server never runs twice. Other servers' processes don't hold it up.
Spawn(h, s) ==
    /\ ~quit /\ alive[h] /\ st[h][s] = "starting" /\ <<h, s>> \notin procs
    /\ \A p \in Live : p[2] # s
    /\ procs' = procs \cup {<<h, s>>}
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, st, stopping, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* The server answered detection and its tool list.
Answer(h, s) ==
    /\ ~quit /\ alive[h] /\ st[h][s] = "starting" /\ <<h, s>> \in procs /\ s \in Reachable
    /\ st' = [st EXCEPT ![h][s] = IF s \in NeedsAuth THEN "needs_login" ELSE "ready"]
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, procs, stopping, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* The engine gave up on a server that never answers (its attempt limit).
GiveUp(h, s) ==
    /\ ~quit /\ alive[h] /\ st[h][s] = "starting" /\ s \notin Reachable
    /\ st' = [st EXCEPT ![h][s] = "failed"]
    /\ procs' = procs \ {<<h, s>>}
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, stopping, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* leaseHost: a `/mcp` verb, a status refresh, or a call takes the current host.
Lease ==
    /\ ~quit /\ leases[cur] < MaxLeases
    /\ leases' = [leases EXCEPT ![cur] = @ + 1]
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, st, procs, stopping, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* releaseHost: the last lease of a retired host retires it (Host.retire:
\* Runtime.deinit on a thread of its own; the engine closes its servers'
\* stdin). With reloads in place, no host is retired before quit.
Release(h) ==
    /\ ~quit /\ leases[h] > 0
    /\ leases' = [leases EXCEPT ![h] = @ - 1]
    /\ IF retired[h] /\ leases[h] = 1
       THEN /\ alive' = [alive EXCEPT ![h] = FALSE]
            /\ procs' = procs \ Of(h)
            /\ stopping' = stopping \cup Of(h)
       ELSE UNCHANGED <<alive, procs, stopping>>
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, retired, st, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* add, remove, approve, reject: by `/mcp` in this session (config_file
\* update, then hosts.changed), or from outside it. Only the files change;
\* the host runs what it loaded until the next check.
Change(s, d) ==
    \/ d = "approved" /\ decision[s] = "pending"
    \/ d = "rejected" /\ decision[s] = "pending"
    \/ d = "removed" /\ decision[s] # "removed"
    \/ d = "ok" /\ decision[s] = "removed"

Edit(s, d) ==
    /\ ~quit /\ reloads < MaxReloads /\ Change(s, d)
    /\ reloads' = reloads + 1
    /\ decision' = [decision EXCEPT ![s] = d]
    /\ refreshed' = FALSE
    /\ UNCHANGED <<cur, alive, retired, leases, st, procs, stopping, termed, used, needed, quit, shown, heldAt, loaded>>

\* The servers whose config changed since the host last loaded it.
Stale == {s \in Servers : loaded[s] # decision[s]}

\* refreshHost at a check, the config stamp changed: reloadHost ->
\* Host.reload, then, once the person used fx, startUnlistedServers; before
\* that, the first use starts them. Only the stale servers change: a
\* running process whose removal it takes stops; an approved or added-back
\* server starts. Every other server keeps its state and process, and so
\* does a change undone before the check, since the engine keeps a server
\* whose config is the same.
Reload ==
    /\ ~quit /\ Stale # {}
    /\ LET gone == {p \in procs : p[1] = cur /\ p[2] \in Stale}
       IN /\ loaded' = decision
          /\ st' = [st EXCEPT ![cur] = [s \in Servers |->
                    IF s \notin Stale THEN st[cur][s]
                    ELSE IF used /\ s \notin Listed THEN Started(Initial(decision, s))
                    ELSE Initial(decision, s)]]
          /\ heldAt' = [heldAt EXCEPT ![cur] = Held(decision)]
          /\ procs' = procs \ gone
          /\ stopping' = stopping \cup gone
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, termed, used, needed, quit, shown, reloads>>

\* A server whose stdin closed exits (also when fx quit meanwhile).
Exit(h, s) ==
    /\ <<h, s>> \in stopping
    /\ stopping' = stopping \ {<<h, s>>}
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, st, procs, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* destroyHost at process exit: every server of every host gets SIGTERM and
\* nothing waits; fx is gone.
Quit ==
    /\ ~quit
    /\ quit' = TRUE
    /\ termed' = termed \cup procs \cup stopping
    /\ alive' = [h \in Hosts |-> FALSE]
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, retired, leases, st, procs, stopping, used, needed, shown, heldAt, reloads, loaded>>

\* A signalled server exits.
TermExit(h, s) ==
    /\ <<h, s>> \in termed /\ <<h, s>> \in Live
    /\ procs' = procs \ {<<h, s>>}
    /\ stopping' = stopping \ {<<h, s>>}
    /\ refreshed' = FALSE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, st, termed, used, needed, quit, shown, heldAt, reloads, loaded>>

\* refreshHostStatus: the line from the current host's statuses.
RefreshStatus ==
    /\ ~quit
    /\ shown' = Line(cur)
    /\ refreshed' = TRUE
    /\ UNCHANGED <<decision, cur, alive, retired, leases, st, procs, stopping, termed, used, needed, quit, heldAt, reloads, loaded>>

Next ==
    \/ FirstUse
    \/ \E s \in Servers : Need(s)
    \/ \E h \in Hosts, s \in Servers : Spawn(h, s) \/ Answer(h, s) \/ GiveUp(h, s) \/ Exit(h, s) \/ TermExit(h, s)
    \/ Lease
    \/ \E h \in Hosts : Release(h)
    \/ \E s \in Servers, d \in Changes : Edit(s, d)
    \/ Reload
    \/ Quit
    \/ RefreshStatus
    \* fx has exited and every server with it: nothing more happens.
    \/ (quit /\ Live = {} /\ UNCHANGED vars)

Fairness ==
    \* The person sends a prompt or uses `/mcp`.
    /\ WF_vars(FirstUse)
    /\ \A h \in Hosts, s \in Servers :
          WF_vars(Spawn(h, s)) /\ WF_vars(Answer(h, s)) /\ WF_vars(GiveUp(h, s)) /\ WF_vars(Exit(h, s)) /\ WF_vars(TermExit(h, s))
    /\ \A h \in Hosts : WF_vars(Release(h))
    \* The user comes back to the session, with a prompt or a `/mcp`
    \* command, so a change gets loaded.
    /\ WF_vars(Reload)

Spec == Init /\ [][Next]_vars /\ Fairness

\* ---- Safety the code keeps ----

\* A held server (waiting, rejected, or removed as of the last reload) has
\* no running process; a removed one's may still be stopping.
HeldNeverSpawned == \A p \in procs : p[2] \notin heldAt[p[1]]

\* A launch starts no MCP process: until the person's first prompt or `/mcp`
\* command, a server runs only when something needed it.
QuietLaunch == ~used => \A p \in procs : p[2] \in needed

\* After the first use, and after every reload, no server the current host
\* may run whose tool names fx did not keep is left idle: the model gets its
\* names for the next prompt. A server whose names fx kept waits for a need.
UnlistedStartedAfterUse == (used /\ ~quit) => \A s \in Servers \ Listed : st[cur][s] # "idle"

\* A refreshed status line is the current host's statuses in words.
RefreshedLineAgrees == refreshed => shown = Line(cur)

\* While no server needs the user, the refreshed status line says nothing about
\* MCP, also while servers connect: a server that connects needs nothing from
\* the person, at launch or on a send, and no activity row says it either.
RefreshQuietWhileConnecting ==
    (refreshed /\ Needy(cur) = {}) => shown = NoLine

\* Quitting signals every live server of every host, and waits for none.
QuitSignalsEveryServer == quit => Live \subseteq termed

\* A server removed from the config the host loaded is never running in it.
RemovedNotRunning == \A s \in Servers : loaded[s] = "removed" => <<cur, s>> \notin procs

\* At most one owner thread drives servers at a time: a reload keeps the host.
AtMostOneOwner == Cardinality({h \in Hosts : alive[h]}) <= 1

\* At most one live process per configured server: never one running beside
\* the one a reload let go of.
OneProcessPerServer ==
    /\ procs \cap stopping = {}
    /\ \A s \in Servers : Cardinality({h \in Hosts : <<h, s>> \in Live}) <= 1

\* ---- Safety over steps ----

\* Only the server a reload changed stops: a running process leaves only
\* when the host loads a change to its own server's config, when the engine
\* gives up on it, or when fx quits. A change to the files alone stops
\* nothing.
KeptServersKeepRunning ==
    [][\A p \in procs : p \notin procs' =>
         loaded'[p[2]] # loaded[p[2]] \/ quit \/ st[p[1]][p[2]] = "starting"]_vars

\* ---- Liveness, under the fairness above ----

\* Every server the config approves settles: ready when it answers, needing a
\* login when it answers 401, failed when it never answers, or idle while
\* nothing needs it and fx kept its tool names.
ApprovedServersSettle == \A s \in Servers :
    <>[](quit \/ decision[s] \in {"pending", "rejected", "removed"}
         \/ (s \in Listed /\ st[cur][s] = "idle")
         \/ (s \in Reachable \ NeedsAuth /\ st[cur][s] = "ready")
         \/ (s \in NeedsAuth /\ st[cur][s] = "needs_login")
         \/ (s \notin Reachable /\ st[cur][s] = "failed"))

\* Every process a host let go of, or signalled, exits.
EveryStopEnds == []<>(stopping = {} /\ (quit => procs = {}))
====
