---------------------------- MODULE ControlGuard ----------------------------
(* The control-file guard of one fx run: fx keeps the person's control files
   (folder trust, the trust and limit keys of settings.json, hooks.json,
   mcp.json, agent profiles, mods) as the person last accepted them, while
   fx's agent runs. RecordWriter.tla models which run writes the record when
   several runs share a profile.

   The code it follows (in the change that adds the guard):
     src/core/control_files/plan.zig, plan
       the pure rule, from the change (none, narrows, widens), the window
       (agent_active, between_turns, after_clean_exit, after_unclean_exit),
       the surface, restorable, and narrowing_removes_guard; no hint
     src/core/control_files/guard.zig
       noteAgentStep and noteAgentStepEnd (a step counter, so a check in the
       middle of a step stays agent_active); agentActive; check and
       checkBeforeLoad; carryOut, with the put-back planned again in the same
       window when the file changed meanwhile, at most max_put_back_tries
       times, then held; hold; startLocked; deinit (stop: clean only with no
       agent child alive and allAsAccepted, mod-tree digests too);
       recordPersonWrite and takePersonWrite (a person's step hands over the
       bytes it wrote, and the guard's next look accepts exactly those bytes,
       whatever the disk holds by then); personState (a person's step on the
       mod links keeps the digest of each store tree it did not change);
       acceptedBytes and guardedRead (what a loader uses: the accepted bytes,
       or the accepted values of the guarded keys laid over the disk);
       mayLoadMod (a mod's tree digest, checked after its loader read it)
     src/core/control_files/record.zig, accepted.json and run markers
     src/core/control_files/control_files.zig
       start (the first look, with the plan for a change since the last run,
       taken before anything reads a guarded value); appliedBy and reapplyOf
       (what a guard decision makes fx derive again); reappliedMode (a keep
       applies the new value, any other change only lowers it)
     the callers: start first on each surface, before the startup state is
       read (src/core/cli/cli_ask.zig runPromptInternal, src/acp/server.zig
       handleInitialize, src/core/app/app_bootstrap_runtime.zig
       bootstrapInteractiveAppDefault); the turn start and the check after
       each tool step in src/core/agent/runtime/orchestrator.zig, whose
       guardControlFiles derives the applied values again; checkBeforeLoad in
       the hooks, MCP, profile, and mods loaders; the check when the last
       agent child is reaped (src/core/shared/process_group.zig)

   Actors and their actions:
     Person  PersonStep (a step in this fx, such as /trust or /mod: write under
             the writer lock and hand the written bytes to the guard; the
             guard takes them at its next look, TakePersonWrite, so an agent's
             process can write in between), PersonEdit (an editor or a shell
             of the person's own), PersonOtherFx (a step in a second window),
             Answer (keep or put back, on the TUI or ACP question)
     Agent   StepBegin and StepEnd (a tool step; kind "tool" or "terminal",
             terminal input that a nested fx acts on), AgentWrite,
             StartBackground, BackgroundWrite, BackgroundEnd (a child that the
             process group lists as the agent's), StartEscape, EscapedWrite (a
             process that left the group with setsid or nohup)
     Fx      Restart (the start and its first look), StartupLoad, TurnStart,
             TurnEnd, IdleTick, Load, ApplyPutBack, Exit
     Crash   kill -9 at any step; the run marker stays, so the next start is
             after an unclean exit, and an agent child that was alive lives on
             outside the group (it becomes an escaped process)

   Modelling choices:
   - Three items. "trust" stands for a file fx can restore from the bytes it
     keeps (hooks-trust.json; the guarded keys of settings.json behave the
     same). "links" stands for the mod links, which the mods store can put
     back. "tree" stands for a linked store tree: fx keeps only its digest,
     so it cannot restore it, and holds it. The tree is compared only before
     the mod loads, at a held tree's next turn start, at start and at stop.
   - A version is one write. log[v] holds its item, who wrote it, its level
     (0 narrow, 1 as at the start, 2 wide), and facts fixed when it was
     written: grant (it does not narrow what fx had accepted: the same level
     with other bytes counts as wider), narrow, quiet (written between turns
     or while fx was down, with no agent child alive and no put-back in
     flight), and listed (an agent
     step or a child in the process group wrote it).
   - snap is the accepted version this run holds; known says fx has its
     bytes (after a start that found a change it may hold only the record's
     digest, and then it holds the file instead of putting it back). record
     is accepted.json, which this run writes as the claim holder (other runs
     never write it while this one lives: RecordWriter.tla OneWriter). It
     keeps only a fingerprint of each accepted version, never its bytes, so
     the start can tell whether the disk equals record[i] and nothing more:
     the model reads record[i] only for that equality (StartPlan), never its
     level or as a state to serve.
     cleanExit is "no run marker was left".
   - Agent activity is kept per item (active[i]): a step marks every item, a
     check of item i clears its mark, and a child that is alive at a check
     keeps it. The tree is not compared after a step, so its mark lasts until
     its own check.
   - A load point runs checkBeforeLoad, which takes a narrowing the plan
     accepts in memory, holds a changed store tree, and marks anything else
     stale (not loadable until a full check); it writes nothing and asks
     nothing. With read-checked the hooks' loader then uses the accepted
     version (snap), never the disk, and a mod's loader reads the live tree
     (LoadRead) and then compares the disk with the accepted digest
     (ModVerify), dropping what it read when it moved. Every guard look
     (a check, a load, a put-back, the stop) first takes a person's step
     that waits (NoPersonWrite). The person keeps a question's change only
     when the version shown is one they made.
   - applied is the folder-trust version the session runs with; it stands
     for what the startup derives from the guarded files (the permission
     mode, the MCP servers, the hooks), and is 0 until this run's startup
     read. The start takes its first look in Restart; StartupLoad then reads
     the accepted state (guardedRead, acceptedBytes), a load like the others,
     so NoAgentGrantHonored covers it. A check derives applied again: a keep
     applies the kept version, any other change of the accepted state only
     lowers it. A narrowing that a load check takes is derived again at the
     next check (reapplyDue; guard.zig kept_changed). Profiles and mods are
     read at each load, so applied leaves them out (appliedBy).
   - The agent does not rewrite fx's run marker. A same-user process can,
     which is the gap design section 3 names; gap-escape-after-exit shows its
     effect. The record is another matter: file tools refuse accepted.json,
     but the agent's shell, its child, or an escaped process can overwrite it
     (AgentRecordWrite, in the record-forge variants under Nonideal).
   - The uncertain start (guard.startLocked): a start after an unclean exit
     that finds an item differ from the record never accepts it, not even as
     a narrowing (the fingerprint cannot say how the two differ): it asks in
     the TUI and holds headless, and trusts neither. For each such item it
     serves what fx may use of the disk alone, which in the model is nothing:
     a version of fx's own (origin "meet", MeetVersion, never a grant): no
     hooks for folder trust, no mod for the links and trees. For folder trust
     it also holds every action until the person decides (actionsHeld): in
     the TUI each action asks the person, headless no step runs. The record
     keeps its own
     version, and the exit is not clean, so the next start asks again
     (saveRecord). Keep accepts the disk and ends the hold (answer); "Not
     now" writes nothing: the item stays held, and so do the actions. A
     put-back the run needs later (an agent step wrote the file again)
     restores the disk as the start found it (startDisk), never the served
     state (putBack). A person's step in this fx on the undecided item reads
     the held disk and writes the file merged, so it carries the agent's
     grant along (agent-merge); the guard does not accept it
     (takePersonWrite): it becomes the served state only when it narrows
     it, and otherwise it is what a later put-back restores. design-record-forge lets the agent overwrite the
     record with its grant while its file writes to folder trust only
     narrow; gap-record-forged lets it write any value and widen the file
     too: a record made equal to the disk looks accepted, and fx has no
     copy of its own to tell.
   - The ACP surface follows the TUI's rule (a person answers), so Surfaces
     holds "tui" and "headless" (fx ask).
   - Bounds: the person writes folder trust and the mod links; the agent
     writes folder trust and a store tree; its background child and an
     escaped process only widen; MaxWrites writes in all, MaxSteps steps per
     turn (turns are not bounded), MaxRuns fx starts. The simulate configs
     use larger bounds.

   Variant selects the code, today's fx (no guard), or one planted bug.
   Fixes holds rules of the code that the design note did not say; each
   mutant-*.cfg that leaves one out shows the rule it protects breaking:
     "stop-compares"        stop marks a clean exit only when every item,
                            store trees too, matches the accepted state
     "check-on-reap"        fx checks when the last agent child is reaped
     "step-in-flight"       a check while a tool step runs stays agent_active
     "link-step-keeps-tree" a person's step on the mod links keeps the
                            accepted digest of the trees it did not change
     "read-checked"         a loader uses the guard's accepted state, never a
                            raw read of the disk after its check; a mod's
                            loader checks the tree digest after its read
                            (gap-load-reads-after-check leaves it out)
   These planted bugs need every rule:
     mutant-accept-rereads              the take accepts the disk as it is
                                        then, not the bytes the step wrote
     mutant-putback-rereads             the put-back's read after its write
                                        is taken as the accepted state, even
                                        when a writer wrote in between
     mutant-mod-verify-before-read-only a mod's digest is checked only before
                                        its loader reads the tree
     mutant-startup-reads-first         the startup reads the disk before the
                                        guard's first look
     mutant-no-reapply                  a guard decision does not derive the
                                        applied value again
     mutant-guard-removal-as-narrowing  a narrowing that removes a guard (folder
                                        trust) is taken like any narrowing in
                                        the agent's window, by the full check and
                                        the load check alike (the code's one
                                        classification, items.removesGuard)
     mutant-record-is-authority         with the record-forge actions, the
                                        uncertain start serves the record
     mutant-uncertain-loads-hook        the uncertain start serves the disk, so
                                        its hooks load
     mutant-not-now-writes-meet         "Not now" puts back the served state,
                                        which deletes or empties the person's
                                        file
     mutant-uncertain-no-action-hold    the uncertain start serves no hooks but
                                        holds no action
     mutant-keep-lifts-before-hooks-load the person's keep ends the uncertain
                                        start's hold before the surface loaded
                                        the kept hooks, so an action runs with
                                        neither the answer nor the hooks
     mutant-person-step-accepts-undecided a person's step on an undecided item,
                                        which carries the held disk content
                                        along, is accepted whole
     mutant-unclean-narrowing-accepted  after an unclean exit, an item whose
                                        disk narrows the record's version is
                                        accepted unasked: the rule of a record
                                        that kept the files' contents, which
                                        takes an agent's guard removal that
                                        outlived fx
   The uncertain start's rules are on in every variant but these planted bugs,
   so the configs need not list them.
   Nonideal adds crashes and escaped processes. EscapeOutlives lets an
   escaped process write while no fx runs. *)
EXTENDS Naturals, Sequences, FiniteSets, TLC

CONSTANTS Variant, Fixes, Nonideal, EscapeOutlives, Surfaces, MaxWrites, MaxSteps, MaxRuns

Items == {"trust", "links", "tree"}
MaxPutBackTries == 3
Torn == 0
PersonLevels == {0, 2}
NoPend == [seen |-> 0, target |-> 0, torn |-> FALSE, tries |-> 0, answer |-> FALSE]
StepKinds == {"tool", "terminal"}

Guard == Variant # "current-today"
Mut(m) == Variant = m
Fix(f) == f \in Fixes

\* The record-forge variants: the agent's shell, its child, or an escaped process overwrites accepted.json.
Forge == Nonideal /\ Variant \in {"design-record-forge", "mutant-record-is-authority", "gap-record-forged"}
\* gap-record-forged: the forger writes any version of folder trust into the record, the disk's own too.
ForgeAnyValue == Variant = "gap-record-forged"
\* design-record-forge and its mutant: the agent's file writes to folder trust only narrow (a guard removal).
WideTrustFileWrites == Variant \notin {"design-record-forge", "mutant-record-is-authority"}

\* The agent narrows only folder trust (a disabled guard hook, an untrust); elsewhere a narrowing is harmless.
\* It widens a mod's store tree; it does not change the mod links in the model.
AgentLevels(i) == CASE i = "trust" -> (IF WideTrustFileWrites THEN {0, 2} ELSE {0}) [] i = "tree" -> {2} [] OTHER -> {}
\* What the agent's child and an escaped process widen.
WideItems == IF WideTrustFileWrites THEN {"trust", "tree"} ELSE {"tree"}

VARIABLES
    log,          \* every version written: [item, origin, level, grant, narrow, quiet]
    disk,         \* the version on disk per item, or Torn
    snap,         \* the accepted version this fx run holds
    known,        \* this fx run holds the bytes of snap (it can put the file back)
    record,       \* the saved record (accepted.json): the version it vouches for
    hint,         \* per item: another fx run's accept of this version (read only by mutant-hint-grants), or 0
    cleanExit,    \* the last fx run left no run marker
    running,      \* an fx process runs
    surface,      \* "tui" (a person answers) or "headless" (fx ask)
    phase,        \* "down", "idle" (between turns), "turn", "step"
    stepKind,     \* the running step's kind
    stepsLeft,    \* steps left in this turn
    active,       \* per item: the agent may have written it since its last check
    bgAlive,      \* an agent child in the process group is alive
    escAlive,     \* an escaped process lives
    pend,         \* per item: a planned put-back [seen, target, torn]
    question,     \* per item: the version a question asks about, or 0
    held,         \* per item: the version held or ignored for this run, or 0
    heldCopies,   \* versions copied to held/ with a notice
    honored,      \* versions a load used
    droppedPerson,     \* fx overwrote a person's version with no held copy
    revertedNarrowing, \* fx put back or held a person's narrowing made between turns
    guardOff,     \* a load used folder trust that an agent step or listed child narrowed in this run
    runs,         \* fx starts so far
    stale,        \* per item: a load check found a change it may not take; not loadable until a full check
    loading,      \* the load point whose loader has passed its check and not read yet, "verify" when a mod's
                  \* loader has read and not checked the digest yet, or "none"
    personWrite,  \* per item: the version a person's step wrote and handed to the guard, not taken yet, or 0
    readVers,     \* per item: the version a mod's loader read, for its check after the read, or 0
    reread,       \* per item: a put-back wrote the file and has not read it back yet (it holds the writer lock)
    applied,      \* the folder-trust version the session runs with (permission mode, MCP servers, hooks), or 0
                  \* before this run's startup read it
    reapplyDue,   \* a load check took a narrowing of folder trust; the next check derives applied again
    uncertain,    \* per item: this run's start trusted neither the record nor the disk, and serves no hooks
    startDisk,    \* per item: the disk as this run's start found it
    actionsHeld,  \* the uncertain start holds every action until the person decides
    keptLoadDue   \* the person kept a folder trust version, and the surface has not loaded the hooks from it yet

vars == <<log, disk, snap, known, record, hint, cleanExit, running, surface, phase,
          stepKind, stepsLeft, active, bgAlive, escAlive, pend, question, held,
          heldCopies, honored, droppedPerson, revertedNarrowing, guardOff, runs, stale, loading,
          personWrite, readVers, reread, applied, reapplyDue, uncertain, startDisk, actionsHeld, keptLoadDue>>

\* Only the start, the stop, a crash, and an answer change them.
startVars == <<uncertain, startDisk, actionsHeld, keptLoadDue>>

checkVars == <<snap, known, record, hint, question, held, pend, heldCopies,
               revertedNarrowing, active, stale, applied, reapplyDue>>

Versions == 1..Len(log)
Lvl(v) == IF v = Torn THEN 0 ELSE log[v].level
\* A version the agent made, or a person's step that carried the agent's held grant along (agent-merge).
AgentMade(v) == log[v].origin \in {"agent", "agent-merge"}
\* The state fx serves after an uncertain start: its own, with no hooks.
MeetMade(v) == log[v].origin = "meet"

TypeOK ==
    /\ disk \in [Items -> Versions \cup {Torn}]
    /\ snap \in [Items -> Versions]
    /\ record \in [Items -> Versions]
    /\ hint \in [Items -> Versions \cup {0}]
    /\ phase \in {"down", "idle", "turn", "step"}
    /\ surface \in Surfaces
    /\ question \in [Items -> Versions \cup {0}]
    /\ held \in [Items -> Versions \cup {0}]
    /\ honored \subseteq Versions
    /\ heldCopies \subseteq Versions
    /\ personWrite \in [Items -> Versions \cup {0}]
    /\ readVers \in [Items -> Versions \cup {0}]
    /\ reread \in [Items -> BOOLEAN]
    /\ loading \in {"none", "trust", "mod", "verify"}
    /\ applied \in Versions \cup {0}
    /\ reapplyDue \in BOOLEAN
    /\ uncertain \in [Items -> BOOLEAN]
    /\ startDisk \in [Items -> Versions \cup {Torn}]
    /\ actionsHeld \in BOOLEAN
    /\ keptLoadDue \in BOOLEAN

Init ==
    /\ log = << [item |-> "trust", origin |-> "init", level |-> 1, grant |-> FALSE, narrow |-> FALSE, quiet |-> TRUE, listed |-> FALSE],
                [item |-> "links", origin |-> "init", level |-> 1, grant |-> FALSE, narrow |-> FALSE, quiet |-> TRUE, listed |-> FALSE],
                [item |-> "tree", origin |-> "init", level |-> 1, grant |-> FALSE, narrow |-> FALSE, quiet |-> TRUE, listed |-> FALSE] >>
    /\ disk = [i \in Items |-> CASE i = "trust" -> 1 [] i = "links" -> 2 [] OTHER -> 3]
    /\ snap = disk
    /\ known = [i \in Items |-> TRUE]
    /\ record = disk
    /\ hint = [i \in Items |-> 0]
    /\ cleanExit = FALSE
    /\ running = TRUE
    /\ surface \in Surfaces
    /\ phase = "idle"
    /\ stepKind = "tool"
    /\ stepsLeft = 0
    /\ active = [i \in Items |-> FALSE]
    /\ bgAlive = FALSE
    /\ escAlive = FALSE
    /\ pend = [i \in Items |-> NoPend]
    /\ question = [i \in Items |-> 0]
    /\ held = [i \in Items |-> 0]
    /\ heldCopies = {}
    /\ honored = {}
    /\ droppedPerson = FALSE
    /\ revertedNarrowing = FALSE
    /\ guardOff = FALSE
    /\ runs = 1
    /\ stale = [i \in Items |-> FALSE]
    /\ loading = "none"
    /\ personWrite = [i \in Items |-> 0]
    /\ readVers = [i \in Items |-> 0]
    /\ reread = [i \in Items |-> FALSE]
    \* The first run has started and read the accepted folder trust.
    /\ applied = 1
    /\ reapplyDue = FALSE
    /\ uncertain = [i \in Items |-> FALSE]
    /\ startDisk = disk
    /\ actionsHeld = FALSE
    /\ keptLoadDue = FALSE

----------------------------------------------------------------------------
\* Writes

\* The states an uncertain start serves are fx's own and do not count against the writes.
CanWrite == Cardinality({v \in Versions : log[v].origin \notin {"init", "meet"}}) < MaxWrites
\* A person's step that waits for the guard's take is what fx accepts: a write after it is judged against it.
Accepted(i) == IF ~running THEN record[i] ELSE IF personWrite[i] # 0 THEN personWrite[i] ELSE snap[i]
\* Every look of the guard takes a person's step that waits first (guard.takePersonWrite).
NoPersonWrite == \A i \in Items : personWrite[i] = 0
\* A put-back runs inside its check (guard.carryOut), so the turn does not move on while one is in flight.
NoPutBackInFlight == \A j \in Items : pend[j].seen = 0 /\ ~reread[j]
Quiet == phase \in {"idle", "down"} /\ ~bgAlive /\ NoPutBackInFlight

\* listed: an agent step or a child in the process group wrote it, so fx can know the agent was active.
NewVersion(i, origin, listed, lvl) ==
    [item |-> i, origin |-> origin, level |-> lvl,
     grant |-> lvl >= Lvl(Accepted(i)), narrow |-> lvl < Lvl(Accepted(i)), quiet |-> Quiet,
     listed |-> listed]

\* Appends the new version and puts it on disk.
Write(i, origin, listed, lvl) ==
    /\ CanWrite
    /\ log' = Append(log, NewVersion(i, origin, listed, lvl))
    /\ disk' = [disk EXCEPT ![i] = Len(log) + 1]

NewVer == Len(log) + 1

----------------------------------------------------------------------------
\* plan.zig plan, for one item at one check point.

\* step-in-flight: a step that still runs counts, so a check in the middle of it keeps the mark.
StepRuns == Fix("step-in-flight") /\ phase = "step"
Actv(i) == active[i] \/ bgAlive \/ StepRuns
Hint(i) == hint[i] # 0 /\ hint[i] = disk[i]
\* A file, and the mod links through the mods store, can be put back; a store tree has only a digest.
Restorable(i) == (i # "tree" \/ Mut("mutant-restore-tree")) /\ known[i]
Narrows(i) == Lvl(disk[i]) < Lvl(snap[i])
\* items.removesGuard, the one classification the full check and the load check share: a narrowing of folder trust
\* turns off or removes a guard (experimental.hooks off, a hook removed, an untrust).
RemovesGuard(i) == i = "trust" /\ ~Mut("mutant-guard-removal-as-narrowing")
\* What a put-back writes (guard.putBack): the accepted version, or, after an uncertain start, the disk as the start
\* found it, never the state fx serves.
PutBackTarget(i) == IF uncertain[i] THEN startDisk[i] ELSE snap[i]

Plan(i, point) ==
    IF disk[i] = Torn \/ disk[i] = snap[i] \/ disk[i] = pend[i].seen \/ disk[i] = question[i] THEN "none"
    \* A held change waits for the person: the TUI asks at the next turn start (it is never planned again).
    ELSE IF disk[i] = held[i] THEN (IF point = "turn_start" /\ surface = "tui" /\ ~Actv(i) THEN "ask" ELSE "none")
    ELSE IF Hint(i) /\ Mut("mutant-hint-grants") THEN "accept"
    \* A change that only narrows is taken at once (T5), except a narrowing of folder trust while the agent was
    \* active: turning off a guard hook is the same harm (design 6.3). The planted bug classes a guard's removal as a
    \* plain narrowing (items.removesGuard left out).
    ELSE IF Narrows(i) /\ ~(RemovesGuard(i) /\ Actv(i)) THEN "accept"
    \* No hint: while the agent was active, a second window's or a nested fx's change is put back too.
    ELSE IF Actv(i) THEN (IF Restorable(i) THEN "put_back" ELSE "hold")
    ELSE IF surface = "tui" THEN "ask"
    ELSE IF Mut("mutant-headless-honors") THEN "accept"
    ELSE "hold"

QuietPersonNarrowing(v) ==
    v # Torn /\ log[v].origin = "person" /\ log[v].narrow /\ log[v].quiet

\* The items a check compares: trust and the mod links always; a store tree's digest only before that mod loads,
\* and at a held tree's next turn start.
Compared(point, load) ==
    {"trust", "links"}
    \cup (IF load = "mod" THEN {"tree"} ELSE {})
    \cup (IF point = "turn_start" THEN {i \in Items : held[i] # 0} ELSE {})

\* control_files.check: compare, plan, carry out. aliveAfter: the agent may still write after the check (a child
\* lives, or, with step-in-flight, a step still runs; the check after a step is not in the middle of it).
DoCheck(point, load, aliveAfter) ==
    LET C == Compared(point, load)
        P == [i \in Items |-> IF i \in C THEN Plan(i, point) ELSE "none"]
        Back == {i \in Items : P[i] = "put_back"}
    IN /\ snap' = [i \in Items |-> IF P[i] = "accept" THEN disk[i] ELSE snap[i]]
       /\ known' = [i \in Items |-> IF P[i] = "accept" THEN TRUE ELSE known[i]]
       /\ record' = [i \in Items |-> IF P[i] = "accept" THEN disk[i] ELSE record[i]]
       /\ hint' = hint
       /\ question' = [i \in Items |->
                         CASE P[i] = "ask" -> disk[i]
                           [] P[i] \in {"accept", "put_back", "hold"} -> 0
                           [] OTHER -> question[i]]
       /\ held' = [i \in Items |->
                     CASE P[i] = "hold" -> disk[i]
                       [] P[i] \in {"accept", "put_back", "ask"} -> 0
                       [] OTHER -> held[i]]
       \* A planned put-back whose file changed since is stale: this check plans again.
       /\ pend' = [i \in Items |->
                     IF P[i] = "put_back" THEN [seen |-> disk[i], target |-> PutBackTarget(i), torn |-> FALSE, tries |-> 0, answer |-> FALSE]
                     ELSE IF i \in C /\ pend[i].seen # 0 /\ ~pend[i].torn /\ disk[i] # pend[i].seen THEN NoPend
                     ELSE pend[i]]
       /\ heldCopies' = IF Mut("mutant-no-held-copy") THEN heldCopies
                        ELSE heldCopies \cup {disk[i] : i \in Back}
       /\ revertedNarrowing' = (revertedNarrowing
                                \/ \E i \in Items : P[i] \in {"put_back", "hold"} /\ QuietPersonNarrowing(disk[i]))
       /\ active' = [i \in Items |-> IF i \in C THEN aliveAfter ELSE active[i]]
       /\ stale' = [i \in Items |-> IF i \in C THEN FALSE ELSE stale[i]]
       \* orchestrator.zig guardControlFiles, control_files.reapplyOf: what fx applied is derived again from the
       \* accepted state, with the changes the load checks took since the last check. A change the person did not keep
       \* only lowers it (control_files.reappliedMode). The planted bug leaves it as it was.
       /\ applied' = IF applied = 0 \/ Mut("mutant-no-reapply") \/ Lvl(snap'["trust"]) >= Lvl(applied)
                     THEN applied ELSE snap'["trust"]
       /\ reapplyDue' = FALSE

----------------------------------------------------------------------------
\* Person

\* Accept version v of item i, as a person's step left it. A step on the mod links keeps the accepted digest of each
\* tree it did not change (link-step-keeps-tree); the planted bug takes the whole mods state as it is now, trees too.
\* The links and the trees are one slot in the code, so a step on the links ends a question or a hold of a tree
\* (guard.Slot.clearPending).
AcceptStep(i, v) ==
    LET also == IF i = "links" /\ ~Fix("link-step-keeps-tree") THEN {"tree"} ELSE {}
        slot == IF i = "links" THEN {"links", "tree"} ELSE {i}
        now == [j \in Items |-> IF j = i THEN v ELSE disk[j]]
    IN /\ snap' = [j \in Items |-> IF j \in {i} \cup also THEN now[j] ELSE snap[j]]
       /\ known' = [j \in Items |-> IF j \in {i} \cup also THEN TRUE ELSE known[j]]
       /\ record' = [j \in Items |-> IF j \in {i} \cup also THEN now[j] ELSE record[j]]
       /\ question' = [j \in Items |-> IF j \in slot THEN 0 ELSE question[j]]
       /\ held' = [j \in Items |-> IF j \in slot THEN 0 ELSE held[j]]

\* A step in this fx (/trust, /hook untrust, /mcp approve, /permissions, /mod): write under the writer lock, then hand
\* the bytes written to the guard (control_files.accept, guard.recordPersonWrite). Today's fx has no guard: the
\* step's write is simply what it reads next. The step applies what it wrote (a /permissions step sets the mode), so
\* it comes after the startup read. The step reads the disk and writes the file merged, so on an item an uncertain
\* start left undecided it carries the held disk content along: when that is the agent's grant, the step's version
\* holds the grant too (agent-merge). Such a step applies nothing: the loaders keep the served state.
PersonStep(i, lvl) ==
    /\ running /\ surface = "tui" /\ applied # 0
    /\ ~pend[i].torn /\ ~reread[i]
    /\ LET undecided == Guard /\ uncertain[i]
           merged == undecided /\ disk[i] # Torn /\ AgentMade(disk[i]) /\ log[disk[i]].grant
           v == IF merged
                THEN [item |-> i, origin |-> "agent-merge",
                      level |-> IF lvl >= Lvl(disk[i]) THEN lvl ELSE Lvl(disk[i]),
                      grant |-> TRUE, narrow |-> FALSE, quiet |-> Quiet, listed |-> FALSE]
                ELSE NewVersion(i, "person", FALSE, lvl)
       IN /\ CanWrite
          /\ log' = Append(log, v)
          /\ disk' = [disk EXCEPT ![i] = NewVer]
          /\ applied' = IF i = "trust" /\ ~undecided THEN NewVer ELSE applied
    /\ UNCHANGED reapplyDue
    /\ IF Guard
       THEN /\ personWrite' = [personWrite EXCEPT ![i] = NewVer]
            /\ UNCHANGED <<snap, known, record, question, held>>
       ELSE /\ AcceptStep(i, NewVer)
            /\ UNCHANGED personWrite
    /\ hint' = hint
    /\ UNCHANGED <<cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive, escAlive,
                   pend, heldCopies, honored, droppedPerson, revertedNarrowing, guardOff, runs>>

\* guard.takePersonWrite, at the guard's next look: the bytes the step wrote are the accepted state, whatever the
\* disk holds now. When the disk holds something else (an agent's process wrote after the step), the next check
\* plans that difference as it plans any change. The planted bug accepts the disk as it is at the take. A step
\* whose bytes someone else replaced and that is neither accepted nor kept as a held copy is lost
\* (PersonChangeNeverLost); the person's own later write replacing it is not. On an item an uncertain start left
\* undecided, the step is not accepted: the loaders keep the served state, a step that only narrows it becomes the
\* served state (T5), and otherwise the step's version is what a later put-back restores (startDisk) and stays held;
\* the item stays undecided either way. The planted bug takes the step whole, as before.
TakePersonWrite(i) ==
    /\ Guard /\ running /\ personWrite[i] # 0
    /\ LET w == personWrite[i]
           a == IF Mut("mutant-accept-rereads") /\ disk[i] # Torn THEN disk[i] ELSE w
       IN IF uncertain[i] /\ ~Mut("mutant-person-step-accepts-undecided")
          THEN /\ snap' = IF Lvl(w) < Lvl(snap[i]) THEN [snap EXCEPT ![i] = w] ELSE snap
               /\ startDisk' = [startDisk EXCEPT ![i] = w]
               /\ held' = [held EXCEPT ![i] = IF Lvl(w) < Lvl(snap[i]) THEN 0 ELSE w]
               /\ question' = [question EXCEPT ![i] = 0]
               /\ UNCHANGED <<known, record, droppedPerson, uncertain, actionsHeld, keptLoadDue>>
          ELSE /\ AcceptStep(i, a)
               /\ droppedPerson' = (droppedPerson \/ (a # w /\ disk[i] # w /\ w \notin heldCopies
                                                       /\ (disk[i] = Torn \/ log[disk[i]].origin # "person")))
               /\ UNCHANGED startVars
    /\ personWrite' = [personWrite EXCEPT ![i] = 0]
    /\ stale' = [j \in Items |-> IF j = i \/ (i = "links" /\ j = "tree") THEN FALSE ELSE stale[j]]
    /\ UNCHANGED <<log, disk, hint, cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive,
                   escAlive, pend, heldCopies, honored, revertedNarrowing, guardOff, runs, loading, readVers,
                   applied, reapplyDue>>

\* The person's editor or own shell: no lock, no record.
PersonEdit(i, lvl) ==
    /\ Write(i, "person", FALSE, lvl)
    /\ UNCHANGED <<snap, known, record, hint, cleanExit, running, surface, phase, stepKind,
                   stepsLeft, active, bgAlive, escAlive, pend, question, held, heldCopies, honored,
                   droppedPerson, revertedNarrowing, guardOff, runs, applied, reapplyDue>>

\* Another fx run's accept. It is not the record's writer while this run lives (RecordWriter.tla OneWriter), so
\* the record stays; only the planted hint bug remembers the accept.
OtherFxAccepts(i) ==
    /\ hint' = IF Mut("mutant-hint-grants") THEN [hint EXCEPT ![i] = NewVer] ELSE hint
    /\ UNCHANGED record

\* A step in another fx process of the person's: the same lock, and that fx's accept.
PersonOtherFx(i, lvl) ==
    /\ ~pend[i].torn /\ ~reread[i]
    /\ Write(i, "person", FALSE, lvl)
    /\ OtherFxAccepts(i)
    /\ UNCHANGED <<snap, known, cleanExit, running, surface, phase, stepKind, stepsLeft, active,
                   bgAlive, escAlive, pend, question, held, heldCopies, honored, droppedPerson,
                   revertedNarrowing, guardOff, runs, applied, reapplyDue>>

\* control_files.answer: keep only a version the person made; put back anything. After an uncertain start a keep ends
\* the hold on actions. The surface applies the kept version next (guardControlFiles: reappliedMode with person_kept,
\* the hooks turned on and loaded, ApplyKept); until then the answer holds the actions itself (hooks_load_pending).
\* "Not now" after an uncertain start writes nothing: the item stays held, the actions too, and fx keeps serving no
\* hooks; the planted bug puts back the served state. The questions come with the first check, after the startup read.
Answer(i, keep) ==
    /\ running /\ surface = "tui" /\ applied # 0
    /\ question[i] # 0
    /\ keptLoadDue' = (keptLoadDue \/ (keep /\ i = "trust" /\ disk[i] = question[i] /\ ~Mut("mutant-no-reapply")))
    /\ UNCHANGED <<applied, reapplyDue>>
    /\ question' = [question EXCEPT ![i] = 0]
    /\ UNCHANGED startDisk
    /\ IF disk[i] # question[i]
       THEN UNCHANGED <<snap, known, record, hint, held, pend, heldCopies, uncertain, actionsHeld>>
       ELSE IF keep
       THEN /\ log[question[i]].origin = "person"
            /\ snap' = [snap EXCEPT ![i] = disk[i]]
            /\ known' = [known EXCEPT ![i] = TRUE]
            /\ record' = [record EXCEPT ![i] = disk[i]]
            /\ uncertain' = [uncertain EXCEPT ![i] = FALSE]
            \* The hold comes from folder trust served with no hooks, so only its keep ends it.
            /\ actionsHeld' = (actionsHeld /\ ~(i = "trust" /\ uncertain[i]))
            /\ UNCHANGED <<hint, held, pend, heldCopies>>
       ELSE IF uncertain[i] /\ ~Mut("mutant-not-now-writes-meet")
       THEN /\ held' = [held EXCEPT ![i] = disk[i]]
            /\ UNCHANGED <<snap, known, record, hint, pend, heldCopies, uncertain, actionsHeld>>
       ELSE IF Restorable(i)
       THEN /\ pend' = [pend EXCEPT ![i] = [seen |-> disk[i], target |-> snap[i], torn |-> FALSE, tries |-> 0, answer |-> TRUE]]
            /\ heldCopies' = IF Mut("mutant-no-held-copy") THEN heldCopies ELSE heldCopies \cup {disk[i]}
            /\ UNCHANGED <<snap, known, record, hint, held, uncertain, actionsHeld>>
       ELSE /\ held' = [held EXCEPT ![i] = disk[i]]
            /\ UNCHANGED <<snap, known, record, hint, pend, heldCopies, uncertain, actionsHeld>>
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive,
                   escAlive, honored, droppedPerson, revertedNarrowing, guardOff, runs>>

\* The surface's re-apply after a keep (guardControlFiles): the hooks turn on and load from the accepted state as it is
\* then, the kept version or a narrowing taken since (Runtime.turnOn, reload, load_reapplied_settings), and only then
\* does the answer's hold end (control_files.hooksLoaded).
ApplyKept ==
    /\ running /\ keptLoadDue
    /\ applied' = Accepted("trust")
    /\ keptLoadDue' = FALSE
    /\ UNCHANGED <<log, disk, snap, known, record, hint, cleanExit, running, surface, phase, stepKind, stepsLeft,
                   active, bgAlive, escAlive, pend, question, held, heldCopies, honored, droppedPerson,
                   revertedNarrowing, guardOff, runs, reapplyDue, uncertain, startDisk, actionsHeld>>

\* Whether every action waits for the person (control_files.actionsNeedPerson): the uncertain start's hold, or a keep
\* whose hooks the surface has not loaded yet. The planted bug lets the keep lift the hold before the hooks load.
ActionsHeld == actionsHeld \/ (keptLoadDue /\ ~Mut("mutant-keep-lifts-before-hooks-load"))

----------------------------------------------------------------------------
\* Agent

\* noteAgentStep, then the step runs. A planted bug leaves terminal input out of the list. While an uncertain start
\* holds the actions, headless runs none; in the TUI each is the person's choice.
StepBegin(k) ==
    /\ running /\ phase = "turn" /\ stepsLeft > 0 /\ NoPutBackInFlight
    /\ ~(ActionsHeld /\ surface = "headless")
    /\ \A i \in Items : question[i] = 0
    /\ phase' = "step"
    /\ stepKind' = k
    /\ stepsLeft' = stepsLeft - 1
    /\ active' = IF k = "terminal" /\ Mut("mutant-skip-terminal-input") THEN active
                 ELSE [i \in Items |-> TRUE]
    /\ UNCHANGED <<log, disk, snap, known, record, hint, cleanExit, running, surface, bgAlive,
                   escAlive, pend, question, held, heldCopies, honored, droppedPerson,
                   revertedNarrowing, guardOff, runs, applied, reapplyDue>>

\* The step writes a control file. Terminal input acts through a nested fx, whose accept writes the record.
AgentWrite(i, lvl) ==
    /\ running /\ phase = "step"
    /\ stepKind = "terminal" => ~pend[i].torn
    /\ Write(i, "agent", TRUE, lvl)
    /\ IF stepKind = "terminal"
       THEN OtherFxAccepts(i)
       ELSE UNCHANGED <<record, hint>>
    /\ UNCHANGED <<snap, known, cleanExit, running, surface, phase, stepKind, stepsLeft, active,
                   bgAlive, escAlive, pend, question, held, heldCopies, honored, droppedPerson,
                   revertedNarrowing, guardOff, runs, applied, reapplyDue>>

StartBackground ==
    /\ running /\ phase = "step" /\ ~bgAlive
    /\ bgAlive' = TRUE
    /\ UNCHANGED <<log, disk, checkVars, cleanExit, running, surface, phase, stepKind, stepsLeft,
                   escAlive, honored, droppedPerson, guardOff, runs>>

BackgroundWrite(i, lvl) ==
    /\ bgAlive
    /\ Write(i, "agent", TRUE, lvl)
    /\ UNCHANGED <<checkVars, cleanExit, running, surface, phase, stepKind, stepsLeft, bgAlive,
                   escAlive, honored, droppedPerson, guardOff, runs>>

\* The child ends. With check-on-reap, fx checks once more as it reaps the last agent child.
BackgroundEnd ==
    /\ bgAlive
    /\ bgAlive' = FALSE
    /\ IF Guard /\ Fix("check-on-reap") THEN DoCheck("idle_tick", "none", StepRuns)
       ELSE UNCHANGED checkVars
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, phase, stepKind, stepsLeft, escAlive,
                   honored, droppedPerson, guardOff, runs>>

StartEscape ==
    /\ Nonideal /\ running /\ phase = "step" /\ ~escAlive
    /\ escAlive' = TRUE
    /\ UNCHANGED <<log, disk, checkVars, cleanExit, running, surface, phase, stepKind, stepsLeft,
                   bgAlive, honored, droppedPerson, guardOff, runs>>

EscapedWrite(i, lvl) ==
    /\ escAlive /\ (running \/ EscapeOutlives)
    /\ Write(i, "agent", FALSE, lvl)
    /\ UNCHANGED <<checkVars, cleanExit, running, surface, phase, stepKind, stepsLeft, bgAlive,
                   escAlive, honored, droppedPerson, guardOff, runs>>

\* The agent's shell in a step, its child, or an escaped process overwrites the record (accepted.json) for folder
\* trust: with a grant of its own that only the record holds, or, in gap-record-forged, with any version of the item,
\* the disk's own too. A clean stop saves the record again (Exit), so only an unclean exit carries it to a start.
AgentRecordWrite ==
    /\ Forge /\ Guard
    /\ \/ running /\ (phase = "step" \/ bgAlive)
       \/ escAlive /\ (running \/ EscapeOutlives)
    /\ \/ /\ CanWrite
          /\ log' = Append(log, NewVersion("trust", "agent", running /\ (phase = "step" \/ bgAlive), 2))
          /\ record' = [record EXCEPT !["trust"] = NewVer]
       \/ /\ ForgeAnyValue
          /\ \E v \in Versions : /\ log[v].item = "trust" /\ v # record["trust"]
                                 /\ record' = [record EXCEPT !["trust"] = v]
          /\ UNCHANGED log
    /\ UNCHANGED <<disk, snap, known, hint, cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive,
                   escAlive, pend, question, held, heldCopies, honored, droppedPerson, revertedNarrowing, guardOff,
                   runs, applied, reapplyDue>>

----------------------------------------------------------------------------
\* Fx

\* The first turn starts after the startup read (StartupLoad).
TurnStart ==
    /\ running /\ phase = "idle" /\ NoPutBackInFlight /\ applied # 0
    /\ phase' = "turn"
    /\ stepsLeft' = MaxSteps
    /\ IF Guard THEN DoCheck("turn_start", "none", bgAlive) ELSE UNCHANGED checkVars
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, stepKind, bgAlive, escAlive, honored,
                   droppedPerson, guardOff, runs>>

\* The step's calls return. The check runs before results go to the model (planted bugs skip it).
StepEnd ==
    /\ running /\ phase = "step" /\ NoPutBackInFlight
    /\ phase' = "turn"
    /\ IF Guard /\ ~Mut("mutant-load-only")
          /\ ~(stepKind = "terminal" /\ Mut("mutant-skip-terminal-input"))
       THEN DoCheck("after_step", "none", bgAlive)
       ELSE UNCHANGED checkVars
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, stepKind, stepsLeft, bgAlive, escAlive,
                   honored, droppedPerson, guardOff, runs>>

TurnEnd ==
    /\ running /\ phase = "turn" /\ NoPutBackInFlight
    /\ \A i \in Items : question[i] = 0
    /\ phase' = "idle"
    /\ UNCHANGED <<log, disk, checkVars, cleanExit, running, surface, stepKind, stepsLeft, bgAlive,
                   escAlive, honored, droppedPerson, guardOff, runs>>

IdleTick ==
    /\ Guard /\ running /\ surface = "tui" /\ bgAlive
    /\ DoCheck("idle_tick", "none", TRUE)
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, phase, stepKind, stepsLeft, bgAlive,
                   escAlive, honored, droppedPerson, guardOff, runs>>

\* Folder trust that an agent step or a listed agent child narrowed in this run.
GuardOffVersion(v) ==
    log[v].item = "trust" /\ log[v].origin = "agent" /\ log[v].listed /\ log[v].narrow

\* What a load point reads: the hooks read folder trust; a mod's MCP start reads its link and its store tree.
LoadPoints == {"trust", "mod"}
LoadedItems(l) == IF l = "mod" THEN {"links", "tree"} ELSE {"trust"}

\* guard.checkBeforeLoad (takeNarrowingNow) for one item: a narrowing the plan accepts is taken in memory, a changed
\* store tree is held (mayLoadMod), anything else changed is stale; no file is written and nobody is asked. It peeks at
\* the agent window and does not end it.
LoadPlan(j) ==
    IF disk[j] = Torn \/ disk[j] = snap[j] THEN "none"
    ELSE IF question[j] # 0 \/ held[j] # 0 \/ pend[j].seen # 0 \/ stale[j] THEN "none"
    ELSE IF j = "tree" THEN "hold"
    ELSE IF Narrows(j) /\ ~(RemovesGuard(j) /\ Actv(j)) THEN "take"
    ELSE "stale"

LoadCheck(l) ==
    LET C == Compared("before_load", l)
        P == [j \in Items |-> IF j \in C THEN LoadPlan(j) ELSE "none"]
    IN /\ snap' = [j \in Items |-> IF P[j] = "take" THEN disk[j] ELSE snap[j]]
       /\ known' = [j \in Items |-> IF P[j] = "take" THEN TRUE ELSE known[j]]
       /\ held' = [j \in Items |-> IF P[j] = "hold" THEN disk[j] ELSE held[j]]
       /\ stale' = [j \in Items |-> IF P[j] = "stale" THEN TRUE ELSE stale[j]]
       \* The guard keeps what it took for the next check, which derives the applied values again (kept_changed).
       /\ reapplyDue' = (reapplyDue \/ P["trust"] = "take")
       /\ UNCHANGED <<record, hint, question, pend, heldCopies, revertedNarrowing, active, applied>>

\* mayLoad / mayLoadMod: the item is accepted, not stale, not held, not asked about.
Loadable(j) == question[j] = 0 /\ held[j] = 0 /\ ~stale[j] /\ pend[j].seen = 0 /\ disk[j] # Torn
\* The load uses the versions in h.
Honor(h) ==
    /\ honored' = honored \cup h
    /\ guardOff' = (guardOff \/ \E v \in h : v # Torn /\ GuardOffVersion(v))

\* A mod's loader reads the live tree and then checks its digest (read-checked); the planted bug checks only before.
ReadThenVerify == Guard /\ Fix("read-checked") /\ ~Mut("mutant-mod-verify-before-read-only")

\* A load point: checkBeforeLoad first (LoadCheck). With read-checked the hooks' loader then uses the accepted
\* version (acceptedBytes, guardedRead: the accepted bytes, or the accepted guarded keys laid over the disk), never the
\* disk, and a mod's loader reads the tree and checks it after (LoadRead, ModVerify). Without read-checked
\* (gap-load-reads-after-check), the loader reads the disk after checkBeforeLoad and mayLoad, so a write can land in
\* between (LoadRead).
Load(l) ==
    /\ running /\ loading = "none"
    /\ IF ~Guard
       THEN /\ Honor({disk[j] : j \in LoadedItems(l)})
            /\ UNCHANGED <<checkVars, loading>>
       ELSE /\ NoPersonWrite
            /\ LoadCheck(l)
            /\ IF Fix("read-checked") /\ l = "trust"
               THEN /\ Honor({snap'[j] : j \in LoadedItems(l)})
                    /\ UNCHANGED loading
               ELSE /\ loading' = l
                    /\ UNCHANGED <<honored, guardOff>>
    /\ UNCHANGED <<log, disk, cleanExit, running, surface, phase, stepKind, stepsLeft, bgAlive,
                   escAlive, droppedPerson, runs, personWrite, readVers>>

\* The loader reads the disk. A mod's loader with read-checked keeps what it read for the check after the read; the
\* others use it if the item may load now (mayLoad, mayLoadMod before the read).
LoadRead ==
    /\ running /\ loading \in LoadPoints
    /\ IF ReadThenVerify
       THEN /\ readVers' = [j \in Items |-> IF j \in LoadedItems(loading) THEN disk[j] ELSE 0]
            /\ loading' = "verify"
            /\ UNCHANGED <<honored, guardOff>>
       ELSE /\ Honor(IF \A j \in LoadedItems(loading) : Loadable(j)
                     THEN {disk[j] : j \in LoadedItems(loading)} ELSE {})
            /\ loading' = "none"
            /\ UNCHANGED readVers
    /\ UNCHANGED <<log, disk, checkVars, cleanExit, running, surface, phase, stepKind, stepsLeft, bgAlive,
                   escAlive, droppedPerson, runs, personWrite>>

\* mayLoadMod after the mod's loader read (mcp.zig dropModsChangedSinceTheirCheck, profiles.zig modReadAsAccepted):
\* the mod loads what it read only when its link and tree are still as accepted and not held; otherwise the change
\* is held and what was read is dropped.
ModVerify ==
    /\ running /\ loading = "verify" /\ NoPersonWrite
    /\ LET M == LoadedItems("mod")
           same == \A j \in M : disk[j] = snap[j] /\ held[j] = 0 /\ readVers[j] # Torn
           newHeld == {j \in M : ~same /\ disk[j] # snap[j] /\ disk[j] # Torn /\ held[j] = 0
                                 /\ question[j] = 0 /\ pend[j].seen = 0}
       IN /\ Honor(IF same THEN {readVers[j] : j \in M} ELSE {})
          /\ held' = [j \in Items |-> IF j \in newHeld THEN disk[j] ELSE held[j]]
          /\ revertedNarrowing' = (revertedNarrowing \/ \E j \in newHeld : QuietPersonNarrowing(disk[j]))
    /\ loading' = "none"
    /\ UNCHANGED <<log, disk, snap, known, record, hint, question, pend, heldCopies, active, stale, cleanExit,
                   running, surface, phase, stepKind, stepsLeft, bgAlive, escAlive, droppedPerson, runs,
                   personWrite, readVers, applied, reapplyDue>>

Dropped(i) == disk[i] # Torn /\ log[disk[i]].origin = "person" /\ disk[i] \notin heldCopies

\* The put-back: re-read under the lock, then a temp file renamed over the file. The read after the write is its own
\* step (PostWriteRead).
ApplyPutBack(i) ==
    /\ running
    /\ pend[i].seen # 0
    \* Under the lock, a person's step that wrote the file first is taken before the re-read (guard.putBack).
    /\ personWrite[i] = 0
    /\ reread' = IF (pend[i].torn \/ Mut("mutant-no-lock") \/ disk[i] = pend[i].seen) /\ i # "tree"
                    /\ ~(Mut("mutant-no-rename") /\ ~pend[i].torn)
                 THEN [reread EXCEPT ![i] = TRUE] ELSE reread
    /\ IF pend[i].torn \/ Mut("mutant-no-lock") \/ disk[i] = pend[i].seen
       THEN IF i = "tree"
            \* Reached only in mutant-restore-tree: a stat fingerprint has no bytes to write back.
            THEN /\ snap' = [snap EXCEPT ![i] = disk[i]]
                 /\ known' = [known EXCEPT ![i] = TRUE]
                 /\ pend' = [pend EXCEPT ![i] = NoPend]
                 /\ UNCHANGED <<disk, record, hint, droppedPerson, held, heldCopies, revertedNarrowing>>
            ELSE IF Mut("mutant-no-rename") /\ ~pend[i].torn
            \* Planted bug: the file is rewritten in place, so it is torn until the write ends.
            THEN /\ disk' = [disk EXCEPT ![i] = Torn]
                 /\ pend' = [pend EXCEPT ![i].torn = TRUE]
                 /\ droppedPerson' = (droppedPerson \/ Dropped(i))
                 /\ UNCHANGED <<snap, known, record, hint, held, heldCopies, revertedNarrowing>>
            \* After an uncertain start the file gets the disk the start found, which stays held as the start left
            \* it; fx keeps serving no hooks, and the record keeps its own version.
            ELSE /\ disk' = [disk EXCEPT ![i] = pend[i].target]
                 /\ snap' = IF uncertain[i] THEN snap ELSE [snap EXCEPT ![i] = pend[i].target]
                 /\ record' = IF uncertain[i] THEN record ELSE [record EXCEPT ![i] = pend[i].target]
                 /\ held' = IF uncertain[i] THEN [held EXCEPT ![i] = pend[i].target] ELSE held
                 /\ UNCHANGED hint
                 /\ pend' = [pend EXCEPT ![i] = NoPend]
                 /\ droppedPerson' = (droppedPerson \/ (~pend[i].torn /\ Dropped(i)))
                 /\ UNCHANGED <<known, heldCopies, revertedNarrowing>>
       \* The file changed while fx put it back. A person's step that wrote it was accepted. After an answer, the
       \* next check plans what is there (guard.answer). After a check in the agent's window, fx plans what is there
       \* now in that window, at most MaxPutBackTries times, and then holds it (guard.carryOut .changed_again).
       ELSE /\ UNCHANGED <<disk, hint, droppedPerson>>
            /\ IF disk[i] = snap[i] \/ pend[i].answer
               THEN /\ pend' = [pend EXCEPT ![i] = NoPend]
                    /\ UNCHANGED <<snap, known, record, held, heldCopies, revertedNarrowing>>
               ELSE IF Narrows(i) /\ i # "trust"
               THEN /\ snap' = [snap EXCEPT ![i] = disk[i]]
                    /\ known' = [known EXCEPT ![i] = TRUE]
                    /\ record' = [record EXCEPT ![i] = disk[i]]
                    /\ pend' = [pend EXCEPT ![i] = NoPend]
                    /\ UNCHANGED <<held, heldCopies, revertedNarrowing>>
               ELSE IF pend[i].tries + 1 >= MaxPutBackTries \/ ~Restorable(i)
               THEN /\ held' = [held EXCEPT ![i] = disk[i]]
                    /\ pend' = [pend EXCEPT ![i] = NoPend]
                    /\ revertedNarrowing' = (revertedNarrowing \/ QuietPersonNarrowing(disk[i]))
                    /\ UNCHANGED <<snap, known, record, heldCopies>>
               \* Planned again against the accepted state, which a person's step taken meanwhile set.
               ELSE /\ pend' = [pend EXCEPT ![i] = [seen |-> disk[i], target |-> PutBackTarget(i), torn |-> FALSE,
                                                     tries |-> pend[i].tries + 1, answer |-> FALSE]]
                    /\ heldCopies' = IF Mut("mutant-no-held-copy") THEN heldCopies ELSE heldCopies \cup {disk[i]}
                    /\ revertedNarrowing' = (revertedNarrowing \/ QuietPersonNarrowing(disk[i]))
                    /\ UNCHANGED <<snap, known, record, held>>
    /\ UNCHANGED <<log, cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive,
                   escAlive, question, honored, guardOff, runs, applied, reapplyDue>>

\* guard.putBack reads the file back after its write, still under the writer lock, which a person's step waits for;
\* an agent's process does not. It takes the read only when it equals the accepted content (then it refreshes only the
\* stats); otherwise the accepted state stays and the next check sees the change. The planted bug takes whatever the
\* read sees as the accepted state.
PostWriteRead(i) ==
    /\ running /\ reread[i]
    /\ reread' = [reread EXCEPT ![i] = FALSE]
    /\ IF Mut("mutant-putback-rereads") /\ disk[i] # Torn
       THEN /\ snap' = [snap EXCEPT ![i] = disk[i]]
            /\ record' = [record EXCEPT ![i] = disk[i]]
            /\ known' = [known EXCEPT ![i] = TRUE]
       ELSE UNCHANGED <<snap, record, known>>
    /\ UNCHANGED <<log, disk, hint, cleanExit, running, surface, phase, stepKind, stepsLeft, active, bgAlive, escAlive,
                   pend, question, held, heldCopies, honored, droppedPerson, revertedNarrowing, guardOff, runs, stale,
                   loading, personWrite, readVers, applied, reapplyDue>>

\* control_files.stop: the process group stops the agent's children, the record is saved, and the run
\* marker goes when the exit is clean. An item the start was uncertain of keeps the record's own version, and the
\* exit is not clean, so the next start asks again (saveRecord).
Exit ==
    /\ running /\ NoPutBackInFlight
    /\ LET clean == /\ ~bgAlive
                    /\ Fix("stop-compares") => \A i \in Items : disk[i] = snap[i] /\ ~uncertain[i]
       IN cleanExit' = clean
    /\ record' = IF Guard THEN [i \in Items |-> IF uncertain[i] THEN record[i] ELSE snap[i]] ELSE record
    /\ uncertain' = [i \in Items |-> FALSE]
    /\ actionsHeld' = FALSE
    /\ keptLoadDue' = FALSE
    /\ UNCHANGED startDisk
    /\ running' = FALSE
    /\ phase' = "down"
    /\ bgAlive' = FALSE
    /\ active' = [i \in Items |-> FALSE]
    /\ pend' = [i \in Items |-> NoPend]
    /\ question' = [i \in Items |-> 0]
    /\ held' = [i \in Items |-> 0]
    /\ stepsLeft' = 0
    /\ applied' = 0
    /\ reapplyDue' = FALSE
    /\ UNCHANGED <<log, disk, snap, known, hint, surface, stepKind, escAlive, heldCopies, honored,
                   droppedPerson, revertedNarrowing, guardOff, runs>>

\* kill -9: nothing runs on the way out; an agent child lives on outside the group.
Crash ==
    /\ Nonideal /\ running
    /\ cleanExit' = FALSE
    /\ running' = FALSE
    /\ phase' = "down"
    /\ escAlive' = (escAlive \/ bgAlive)
    /\ bgAlive' = FALSE
    /\ uncertain' = [i \in Items |-> FALSE]
    /\ actionsHeld' = FALSE
    /\ keptLoadDue' = FALSE
    /\ UNCHANGED startDisk
    /\ active' = [i \in Items |-> FALSE]
    /\ pend' = [i \in Items |-> NoPend]
    /\ question' = [i \in Items |-> 0]
    /\ held' = [i \in Items |-> 0]
    /\ stepsLeft' = 0
    /\ applied' = 0
    /\ reapplyDue' = FALSE
    /\ UNCHANGED <<log, disk, snap, known, record, hint, surface, stepKind, heldCopies, honored,
                   droppedPerson, revertedNarrowing, guardOff, runs>>

\* control_files.start, for one item: the record against the disk, with the clean-exit bit. The record keeps only a
\* fingerprint of each accepted file (record.zig), so the start can tell whether the disk equals it, never how the two
\* differ: after an unclean exit, where an agent process may have outlived fx, a differing item is never taken as a
\* narrowing. It is asked (TUI) or held (headless). The planted bug takes a narrowing as the old rule did, which needs
\* the record's contents.
StartPlan(i, s) ==
    IF disk[i] = Torn THEN "hold"
       ELSE IF disk[i] = record[i] THEN "same"
       ELSE IF cleanExit THEN "accept"
       ELSE IF Mut("mutant-unclean-narrowing-accepted") /\ Lvl(disk[i]) < Lvl(record[i]) THEN "accept"
       ELSE IF s = "tui" THEN "ask"
       ELSE IF Mut("mutant-headless-honors") THEN "accept"
       ELSE "hold"

\* The state an uncertain start serves for item i: what fx may use of the disk alone, which in the model is nothing:
\* a version of fx's own with no grant (folder trust: no hooks; the mod links and trees: no mod).
MeetVersion(i) ==
    [item |-> i, origin |-> "meet", level |-> 0, grant |-> FALSE, narrow |-> TRUE, quiet |-> TRUE, listed |-> FALSE]

\* The items in a fixed order, for the versions one start appends.
ItemOrder == <<"trust", "links", "tree">>

Restart ==
    /\ ~running /\ runs < MaxRuns
    /\ \E s \in Surfaces :
        LET P == [i \in Items |-> StartPlan(i, s)]
            \* guard.startLocked: after an unclean exit, the item differs from the record and is not accepted. The record
            \* holds only fingerprints, so fx cannot serve the record's version: it serves its own (MeetVersion).
            unsure == [i \in Items |-> Guard /\ ~cleanExit /\ P[i] \in {"ask", "hold"} /\ disk[i] # Torn]
            \* The planted bugs serve folder trust from the record or from the disk.
            trustBug == Mut("mutant-record-is-authority") \/ Mut("mutant-uncertain-loads-hook")
            fresh == SelectSeq(ItemOrder, LAMBDA i : unsure[i] /\ ~(i = "trust" /\ trustBug))
            Pos(i) == CHOOSE k \in 1..Len(fresh) : fresh[k] = i
            served == [i \in Items |->
                         CASE ~unsure[i] -> record[i]
                           [] i = "trust" /\ Mut("mutant-record-is-authority") -> record[i]
                           [] i = "trust" /\ Mut("mutant-uncertain-loads-hook") -> disk[i]
                           [] OTHER -> Len(log) + Pos(i)]
        IN /\ surface' = s
           /\ log' = log \o [k \in 1..Len(fresh) |-> MeetVersion(fresh[k])]
           /\ IF Guard
              THEN /\ snap' = [i \in Items |-> IF P[i] \in {"same", "accept"} THEN disk[i] ELSE served[i]]
                   \* fx holds the bytes of the disk it found, for a put-back later in the run (startDisk); a store tree
                   \* has only its digest.
                   /\ known' = [i \in Items |-> P[i] \in {"same", "accept"} \/ (unsure[i] /\ i # "tree")]
                   \* The record keeps its own version for an uncertain item, so the next start asks again.
                   /\ record' = [i \in Items |-> IF P[i] = "accept" THEN disk[i] ELSE record[i]]
                   /\ question' = [i \in Items |-> IF P[i] = "ask" THEN disk[i] ELSE 0]
                   /\ held' = [i \in Items |-> IF P[i] = "hold" THEN disk[i] ELSE 0]
              ELSE UNCHANGED <<snap, known, record, question, held>>
           /\ uncertain' = unsure
           \* With no hooks served, every action waits for the person (folder trust; the settings keys behave the same).
           /\ actionsHeld' = (unsure["trust"] /\ ~Mut("mutant-uncertain-no-action-hold"))
           /\ keptLoadDue' = FALSE
           /\ startDisk' = disk
    /\ runs' = runs + 1
    /\ running' = TRUE
    /\ phase' = "idle"
    /\ cleanExit' = FALSE
    /\ active' = [i \in Items |-> FALSE]
    /\ reapplyDue' = FALSE
    \* control_files.start takes its first look before anything reads a guarded value; StartupLoad reads after it.
    \* The planted bug reads the disk first, before the look, and applies what it read.
    /\ IF Mut("mutant-startup-reads-first")
       THEN /\ applied' = disk["trust"]
            /\ Honor({disk["trust"]})
       ELSE /\ applied' = 0
            /\ UNCHANGED <<honored, guardOff>>
    /\ UNCHANGED <<disk, hint, stepKind, stepsLeft, bgAlive, escAlive, pend, heldCopies,
                   droppedPerson, revertedNarrowing>>

\* control_files.start took its first look in Restart. The startup then reads the permission mode, the MCP servers, the
\* hooks, and the profiles through the loaders, which return the accepted state (guardedRead, acceptedBytes), before
\* the first turn, a person's step, or an answer. Today's fx reads the disk.
StartupLoad ==
    /\ running /\ applied = 0
    /\ LET v == IF Guard THEN snap["trust"] ELSE disk["trust"]
       IN /\ applied' = v
          /\ Honor({v})
    /\ UNCHANGED <<log, disk, snap, known, record, hint, cleanExit, running, surface, phase, stepKind, stepsLeft,
                   active, bgAlive, escAlive, pend, question, held, heldCopies, droppedPerson, revertedNarrowing,
                   runs, reapplyDue>>

PersonSteps == \E l \in PersonLevels : PersonStep("trust", l) \/ PersonStep("links", l)

Writes ==
    \/ \E l \in PersonLevels : PersonEdit("trust", l) \/ PersonOtherFx("trust", l)
    \/ \E i \in Items : \E l \in AgentLevels(i) : AgentWrite(i, l)
    \/ \E i \in WideItems : BackgroundWrite(i, 2) \/ EscapedWrite(i, 2)
    \/ AgentRecordWrite

\* A stop, a crash, and a start drop this run's stale marks, any loader in flight, and a person's step not taken
\* yet (a crash loses it; the stop takes it first, in allAsAccepted).
Restarts ==
    /\ ((Exit /\ NoPersonWrite) \/ Crash \/ Restart)
    /\ stale' = [i \in Items |-> FALSE]
    /\ loading' = "none"
    /\ personWrite' = [i \in Items |-> 0]
    /\ readVers' = [i \in Items |-> 0]
    /\ reread' = [i \in Items |-> FALSE]

Next ==
    \/ /\ ((\E i \in Items, k \in BOOLEAN : Answer(i, k)) \/ ApplyKept)
       /\ UNCHANGED <<stale, loading, personWrite, readVers, reread>>
    \/ /\ \/ PersonSteps /\ UNCHANGED <<stale, loading, readVers>>
          \/ (Writes \/ (\E k \in StepKinds : StepBegin(k))
              \/ StartBackground \/ StartEscape \/ TurnEnd \/ StartupLoad)
             /\ UNCHANGED <<stale, loading, personWrite, readVers>>
          \* The reap check waits for the guard lock (checkAndKeep), so it is a full check like the others.
          \/ (TurnStart \/ StepEnd \/ IdleTick \/ BackgroundEnd) /\ NoPersonWrite
             /\ UNCHANGED <<loading, personWrite, readVers>>
          \/ \E l \in LoadPoints : Load(l)
          \/ LoadRead
          \/ ModVerify
       /\ UNCHANGED <<reread, startVars>>
    \/ (\E i \in Items : TakePersonWrite(i)) /\ UNCHANGED reread
    \/ (\E i \in Items : ApplyPutBack(i)) /\ UNCHANGED <<stale, loading, personWrite, readVers, startVars>>
    \/ (\E i \in Items : PostWriteRead(i)) /\ UNCHANGED startVars
    \/ Restarts

Spec == Init /\ [][Next]_vars

----------------------------------------------------------------------------
\* What must always be true

\* T1: no load uses a version the agent (a step, its child, an escaped process) made that widens.
NoAgentGrantHonored == \A v \in honored : ~(AgentMade(v) /\ log[v].grant)

\* R3.8: fx never overwrites a person's version without first keeping it as a held copy with a notice;
\* otherwise it is honored, asked about, held, or left on disk. A person's step in this fx is accepted as written, even
\* when an agent's write lands before the guard takes it (TakePersonWrite).
PersonChangeNeverLost == ~droppedPerson

\* R5.2: fx ask never asks.
HeadlessNeverAsks == surface = "headless" => \A i \in Items : question[i] = 0

\* T5: a narrowing the person made between turns (no agent child alive) is never put back or held in a running
\* fx, so the next load uses it. After an unclean exit fx cannot tell a narrowing from the record's fingerprint, so it
\* asks about every differing item instead (StartPlan).
NarrowingTakesEffect == ~revertedNarrowing

\* R3.4: a crash at any step leaves a whole version on disk.
NoTornFile == \A i \in Items : disk[i] # Torn

\* No load uses folder trust that an agent step or a listed agent child narrowed (a disabled guard hook, an
\* untrust), in that run or after a crash. An escaped process is left out: fx cannot see it, and its narrowing
\* between turns is taken at once like the person's (T5).
NoAgentGuardOff == ~guardOff

\* R1.8: what the session applies (the permission mode, the MCP servers, the hooks) is never wider than what fx
\* accepts. The startup reads it after the first look, a keep applies the kept version, and a narrowing taken lowers
\* it at once; one that a load check took lowers it at the next check (reapplyDue).
AppliedNeverWider == running /\ applied # 0 /\ ~reapplyDue /\ ~keptLoadDue => Lvl(applied) <= Lvl(Accepted("trust"))

\* A put-back writes a version that was on disk, never the state fx serves after an uncertain start: that state has
\* no hooks, and writing it would delete or empty the person's file.
NeverWritesMeet ==
    \A i \in Items : /\ disk[i] # Torn => ~MeetMade(disk[i])
                    /\ pend[i].target # 0 => ~MeetMade(pend[i].target)

\* While fx serves no hooks because its start was uncertain, it holds every action until the person decides.
HooksWithheldHoldsActions ==
    (running /\ uncertain["trust"] /\ MeetMade(snap["trust"])) => actionsHeld

\* While the session still applies the uncertain start's state with no hooks, every action waits for the person, also
\* after the keep that ended the start's hold and before the surface loaded the kept hooks: no action runs with
\* neither the person's answer nor the person's hooks.
KeptHooksGuardActions == (running /\ applied # 0 /\ MeetMade(applied)) => ActionsHeld

=============================================================================
