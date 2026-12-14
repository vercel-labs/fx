------------------------- MODULE AcpPermissionModes -------------------------
(***************************************************************************)
(* fx's ACP permission-mode contract, matching the CLI's /permissions,    *)
(* with the control-file guard that keeps settings.json as the person     *)
(* accepted it while fx runs.                                              *)
(*                                                                         *)
(*  - ACP lists exactly the CLI's three modes, in this order: auto (the    *)
(*    default), ask, full-access, named Auto, Ask, Full access. Both the   *)
(*    `mode` config option and the older `modes` field list them and show  *)
(*    the same current mode.                                               *)
(*  - The guard holds the accepted saved mode (`acc`). A session (new,     *)
(*    resumed, or new in a fresh process) starts in it; an unset profile   *)
(*    means auto.                                                          *)
(*  - Another fx process saving a mode only writes the disk (`profile`).   *)
(*    The guard compares the disk with `acc` at the start of each prompt   *)
(*    and session/new, and when a process starts. A narrowing is accepted  *)
(*    and caps every action at once (`ceil`), while the open session's     *)
(*    mode and its view stay. A widening is put to the client at the next  *)
(*    prompt, and fx puts the file back when the client declines; at       *)
(*    session/new it stays held. A saved mode added where none was saved   *)
(*    narrows only when it is ask, so unset to auto widens.                *)
(*  - A process stops by SIGTERM. Its exit is clean when the disk is as    *)
(*    it accepted, and the next start then accepts the disk. After an      *)
(*    unclean exit the record keeps only a fingerprint of the saved mode,  *)
(*    so a start that finds it changed cannot tell a narrowing from a      *)
(*    widening, nor who changed it (`unsure`): it accepts nothing, the     *)
(*    record keeps its own fingerprint, the changed mode is served as ask, *)
(*    the narrowest (meet.withoutRecord), and every action is held for the *)
(*    person (it asks; the probe's client declines). The                   *)
(*    question comes at the next prompt; a decline is "Not now": fx writes *)
(*    nothing, asks again in this process only when the file changes       *)
(*    again (`declined`), and the exit stays unclean, so the next start    *)
(*    asks again. A person's set in that window saves the file but is not  *)
(*    accepted, and the hold stays (takePersonWrite).                      *)
(*  - An accepted change, through session/set_config_option or the older  *)
(*    session/set_mode, switches the session, saves the mode as the        *)
(*    profile's default, as /permissions does in the CLI, and is accepted: *)
(*    it lifts a cap that a narrowing set up to the chosen mode.           *)
(*  - Any other value is rejected and changes nothing.                     *)
(*  - A prompt is enforced by the session's mode, lowered to the cap: ask  *)
(*    asks the client, auto sends the action to fx's automatic reviewer,   *)
(*    and full access runs it without asking.                              *)
(*  - A change while a prompt runs, through either method, applies as one *)
(*    between prompts does, after the turn's own check, and the turn's     *)
(*    next tool step is enforced by the new mode, lowered to the cap: each *)
(*    tool step reads the session's mode as it is then.                    *)
(*  - Mode option values carry only ACP's fields (value, name,             *)
(*    description, _meta).                                                 *)
(*                                                                         *)
(* `last` is what the client observes for the latest step; `stored` is    *)
(* the profile's saved mode read back from settings.json after the step.  *)
(*                                                                         *)
(* MidTurn is one prompt whose model reply waits while the client sends   *)
(* the change; the reply's tool call is the turn's next tool step.         *)
(*                                                                         *)
(* Assumptions: one fx acp process at a time drives one active session;   *)
(* other fx processes may save a mode between steps (External); resume    *)
(* follows a prompt (fx saves a chat at its first turn); no agent process  *)
(* outlives a turn, so only the disk decides whether an exit is clean.     *)
(***************************************************************************)
EXTENDS Naturals, Sequences

CONSTANTS Profiles,  \* saved modes a run may start from: Modes \cup {"unset"}
          Values     \* values a client may send: Modes plus unknown ones

ModeSeq == <<"auto", "ask", "full-access">>
Modes == {ModeSeq[k] : k \in 1..Len(ModeSeq)}
ModesCsv == "auto,ask,full-access"
MidOps == {"midset", "midlegacy"}
NamesCsv == "Auto,Ask,Full access"
DefaultMode == "auto"

Eff(p) == IF p = "unset" THEN DefaultMode ELSE p

\* ask < auto < full-access.
Rank(m) == CASE m = "ask" -> 0
             [] m = "auto" -> 1
             [] m = "full-access" -> 2

Lower(a, b) == IF Rank(a) <= Rank(b) THEN a ELSE b
Wider(a, b) == IF Rank(a) >= Rank(b) THEN a ELSE b

\* The mode actions use: the session's mode, lowered to the cap.
Capped(m, c) == IF c = "none" THEN m ELSE Lower(m, c)

\* The guard's reading of a change of the saved mode from a to p (p # a). A
\* mode added where none was saved narrows only when it is ask; a removed
\* mode widens; otherwise a change narrows when its rank is not higher.
Narrows(a, p) == CASE a = "unset" -> p = "ask"
                   [] p = "unset" -> FALSE
                   [] OTHER -> Rank(p) <= Rank(a)
Widens(a, p) == p # a /\ ~Narrows(a, p)

\* How the prompt probe (a shell call that writes a file) is handled. The
\* client declines permission requests and the reviewer clears the action.
Enforce(m) ==
    CASE m = "ask" -> "asked/no-run"
      [] m = "auto" -> "reviewed/ran"
      [] m = "full-access" -> "direct/ran"

\* The same, when the turn first asked the client about a widening. The
\* probe counts requests, so an ask turn shows no second ask, and a direct
\* run after the question shows as asked.
Asked(e) ==
    CASE e = "asked/no-run" -> "asked/no-run"
      [] e = "reviewed/ran" -> "asked+reviewed/ran"
      [] e = "direct/ran" -> "asked/ran"

VARIABLES profile, acc, ceil, cur, saved, last,
          unsure,    \* this process's start found the saved mode changed and holds every action
          declined   \* the saved mode the person last answered Not now about in this process, or "none"
vars == <<profile, acc, ceil, cur, saved, last, unsure, declined>>

\* The mode the session's actions use now: while an uncertain start holds
\* every action, each one asks.
Enforced == IF unsure THEN "ask" ELSE Capped(cur, ceil)

\* The mode a view shows: what the actions use, but a person's set in the
\* uncertain window shows the chosen mode while the hold stays.
Shown == IF unsure /\ last.op \in {"set", "legacy"} THEN cur ELSE Enforced

NoView == [current |-> "", legacy |-> "", listed |-> "", legacyListed |-> "",
           names |-> "", schemaOk |-> TRUE]

\* session/new and session/resume responses carry configOptions and modes.
SessionView(m) == [current |-> m, legacy |-> m, listed |-> ModesCsv,
                   legacyListed |-> ModesCsv, names |-> NamesCsv, schemaOk |-> TRUE]

\* set_config_option responses carry configOptions only.
ConfigView(m) == [SessionView(m) EXCEPT !.legacy = "n/a", !.legacyListed = "n/a"]

\* `fx status --json` lists the modes and the saved one, read from disk.
StatusView(m) == ConfigView(m)

Obs(op, arg, ok, hasView, view, enforce, stored) ==
    [op |-> op, arg |-> arg, ok |-> ok, hasView |-> hasView, view |-> view,
     enforce |-> enforce, stored |-> stored]

Init ==
    /\ profile \in Profiles
    /\ acc = profile
    /\ ceil = "none"
    /\ cur = Eff(profile)
    /\ saved = FALSE
    /\ last = Obs("new", "none", TRUE, TRUE, SessionView(Eff(profile)), "none", profile)
    /\ unsure = FALSE
    /\ declined = "none"

\* The person's choice lifts a cap that a narrowing set up to the chosen mode.
Lifted(v) == IF ceil = "none" THEN "none" ELSE Wider(ceil, v)

\* A narrowing lowers the cap to the new mode at once.
Lowered(m) == IF ceil = "none" THEN m ELSE Lower(ceil, m)

SetConfig(v) ==
    IF v \in Modes
    THEN /\ cur' = v
         /\ acc' = IF unsure THEN acc ELSE v
         /\ ceil' = Lifted(v)
         /\ profile' = v
         /\ last' = Obs("set", v, TRUE, TRUE, ConfigView(v), "none", v)
         /\ UNCHANGED saved
    ELSE /\ last' = Obs("set", v, FALSE, FALSE, NoView, "none", profile)
         /\ UNCHANGED <<profile, acc, ceil, cur, saved>>

\* session/set_mode answers null, so the client sees no view.
SetLegacy(v) ==
    IF v \in Modes
    THEN /\ cur' = v
         /\ acc' = IF unsure THEN acc ELSE v
         /\ ceil' = Lifted(v)
         /\ profile' = v
         /\ last' = Obs("legacy", v, TRUE, FALSE, NoView, "none", v)
         /\ UNCHANGED saved
    ELSE /\ last' = Obs("legacy", v, FALSE, FALSE, NoView, "none", profile)
         /\ UNCHANGED <<profile, acc, ceil, cur, saved>>

\* The guard accepts a narrowing of the saved mode.
AcceptNarrowing ==
    /\ acc' = profile
    /\ ceil' = Lowered(Eff(profile))
    /\ UNCHANGED profile

\* The check at the start of a turn. A widening is put to the client, which
\* declines, so fx puts the file back as accepted. After an uncertain start
\* nothing is accepted, and a decline is Not now: nothing is written.
\* What it leaves: the saved mode on disk (p), the accepted mode (a), and
\* the cap (c).
TurnCheck ==
    CASE profile = acc -> [p |-> profile, a |-> acc, c |-> ceil]
      [] unsure -> [p |-> profile, a |-> acc, c |-> ceil]
      [] Narrows(acc, profile) -> [p |-> profile, a |-> profile, c |-> Lowered(Eff(profile))]
      [] OTHER -> [p |-> acc, a |-> acc, c |-> ceil]

CheckAtTurn ==
    /\ profile' = TurnCheck.p
    /\ acc' = TurnCheck.a
    /\ ceil' = TurnCheck.c

\* The check at session/new. A widening stays held until the next turn.
CheckAtSession ==
    CASE profile = acc -> UNCHANGED <<profile, acc, ceil>>
      [] Narrows(acc, profile) /\ ~unsure -> AcceptNarrowing
      [] OTHER -> UNCHANGED <<profile, acc, ceil>>

\* A new process's first look. The old process's exit was clean when the
\* disk was as it accepted, and its record holds the fingerprint of `acc`.
\* After an unclean exit the start only sees that the mode changed: it
\* accepts nothing and holds every action. The cap is the old process's and
\* goes with it.
CheckAtStart ==
    /\ ceil' = "none"
    /\ acc' = acc
    /\ unsure' = (profile # acc)
    /\ declined' = "none"
    /\ UNCHANGED profile

\* The mode a session starts in: ask, the narrowest, while the start holds
\* actions, since only a fingerprint of the accepted mode is left.
Served(m) == IF unsure' THEN "ask" ELSE m

\* A turn asks about a widening; after an uncertain start, about any change
\* but one the person answered Not now about in this process.
AskNow == IF unsure THEN profile # acc /\ profile # declined ELSE Widens(acc, profile)

\* The mode the turn's actions use.
TurnMode == IF unsure THEN "ask" ELSE Capped(cur, ceil')

PromptEnforce ==
    IF AskNow THEN Asked(Enforce(TurnMode))
    ELSE Enforce(TurnMode)

\* How a turn's tool step in mode m is handled, after the turn's question
\* about a change, if it asked one.
StepEnforce(m) ==
    LET mode == IF unsure THEN "ask" ELSE m
    IN IF AskNow THEN Asked(Enforce(mode)) ELSE Enforce(mode)

\* A prompt whose model reply waits while the client changes the mode with
\* session/set_config_option (midset) or session/set_mode (midlegacy). The
\* turn's check runs first, as in Prompt. The change then applies as
\* SetConfig and SetLegacy apply it, and the reply's tool call is enforced in
\* the mode the session has at that step.
MidTurn(kind, v) ==
    LET ok == v \in Modes
        next == IF ok THEN v ELSE cur
        chk == TurnCheck
    IN /\ cur' = next
       /\ profile' = IF ok THEN v ELSE chk.p
       /\ acc' = IF ok /\ ~unsure THEN v ELSE chk.a
       /\ ceil' = IF ok /\ chk.c # "none" THEN Wider(chk.c, v) ELSE chk.c
       /\ saved' = TRUE
       /\ last' = Obs(kind, v, ok, FALSE, NoView, StepEnforce(Capped(next, ceil')), profile')
       /\ declined' = IF unsure /\ profile # acc THEN profile ELSE declined
       /\ UNCHANGED unsure

Prompt ==
    /\ CheckAtTurn
    /\ saved' = TRUE
    /\ last' = Obs("prompt", "none", TRUE, FALSE, NoView, PromptEnforce, profile')
    /\ UNCHANGED cur
    /\ declined' = IF unsure /\ profile # acc THEN profile ELSE declined
    /\ UNCHANGED unsure

\* A new fx acp process resumes the session.
Resume ==
    /\ saved
    /\ CheckAtStart
    /\ LET resumed == Eff(acc') IN
           /\ cur' = Served(resumed)
           /\ last' = Obs("resume", "none", TRUE, TRUE, SessionView(Served(resumed)), "none", profile)
    /\ UNCHANGED saved

\* A new fx acp process starts a new session. The check at its session/new
\* finds the disk as the start left it.
Fresh ==
    /\ CheckAtStart
    /\ LET started == Eff(acc') IN
           /\ cur' = Served(started)
           /\ last' = Obs("fresh", "none", TRUE, TRUE, SessionView(Served(started)), "none", profile)
    /\ saved' = FALSE

\* session/new in the running process.
NewSession ==
    /\ CheckAtSession
    /\ LET opened == Eff(acc') IN
           /\ cur' = IF unsure THEN "ask" ELSE opened
           /\ last' = Obs("new", "none", TRUE, TRUE, SessionView(IF unsure THEN "ask" ELSE opened), "none", profile)
    /\ saved' = FALSE

\* Another fx process (the CLI's /permissions, or another ACP process)
\* saves a mode. Only the disk changes; the guard sees it at its next check.
External(v) ==
    /\ profile' = v
    /\ last' = Obs("other", v, TRUE, FALSE, NoView, "none", v)
    /\ UNCHANGED <<acc, ceil, cur, saved>>

\* `fx status --json` in the workspace, run beside the ACP process.
Status ==
    /\ last' = Obs("status", "none", TRUE, TRUE, StatusView(Eff(profile)), "none", profile)
    /\ UNCHANGED <<profile, acc, ceil, cur, saved>>

\* Only a start changes the uncertain window; a person's set in it is not
\* accepted, so the hold stays.
DoSet(v) == SetConfig(v) /\ UNCHANGED <<unsure, declined>>
DoLegacy(v) == SetLegacy(v) /\ UNCHANGED <<unsure, declined>>
DoExternal(v) == External(v) /\ UNCHANGED <<unsure, declined>>
DoNew == NewSession /\ UNCHANGED <<unsure, declined>>
DoStatus == Status /\ UNCHANGED <<unsure, declined>>

Next ==
    \/ \E v \in Values : DoSet(v) \/ DoLegacy(v)
    \/ \E v \in Values, kind \in MidOps : MidTurn(kind, v)
    \/ \E v \in Modes : DoExternal(v)
    \/ Prompt
    \/ Resume
    \/ Fresh
    \/ DoNew
    \/ DoStatus

Spec == Init /\ [][Next]_vars

-----------------------------------------------------------------------------
(* Safety properties. EnforceTable and AskedTable restate the expected    *)
(* handling so a change to Enforce or Asked is caught.                     *)

EnforceTable == [m \in Modes |->
                    IF m = "ask" THEN "asked/no-run"
                    ELSE IF m = "auto" THEN "reviewed/ran"
                    ELSE "direct/ran"]

AskedTable == [m \in Modes |->
                  IF m = "ask" THEN "asked/no-run"
                  ELSE IF m = "auto" THEN "asked+reviewed/ran"
                  ELSE "asked/ran"]

SessionOps == {"new", "resume", "fresh"}
ChangeOps == {"set", "legacy"} \cup MidOps

ListsExactlyCliModes ==
    last.hasView =>
        /\ last.view.listed = ModesCsv
        /\ last.view.names = NamesCsv
        /\ last.view.legacyListed \in {ModesCsv, "n/a"}

SchemaClean == last.hasView => last.view.schemaOk

\* A shown mode is the one the session's actions use (Shown).
ReportsEnforcedMode ==
    (last.hasView /\ last.op # "status") => /\ last.view.current = Shown
                                            /\ last.view.legacy \in {Shown, "n/a"}

\* Status reads the saved mode from disk, which may hold a change the open
\* process has not accepted.
StatusShowsSavedMode == last.op = "status" => last.view.current = Eff(profile)

SessionsStartFromAccepted ==
    last.op \in SessionOps => /\ cur = IF unsure THEN "ask" ELSE Eff(acc)
                              /\ last.view.legacy = cur
                              /\ last.view.legacyListed = ModesCsv

DefaultIsAuto ==
    (last.op \in SessionOps /\ acc = "unset" /\ ~unsure) => cur = "auto"

UnknownRejected == last.op \in ChangeOps => (last.ok <=> last.arg \in Modes)

ChangeIsSaved ==
    (last.op \in ChangeOps /\ last.ok) => /\ cur = last.arg
                                          /\ profile = last.arg
                                          /\ (~unsure => acc = last.arg)

\* The person's choice takes effect at once, even after an outside narrowing.
ChoiceTakesEffect == (last.op \in ChangeOps /\ last.ok /\ ~unsure) => Enforced = last.arg

StoredIsProfile == last.stored = profile

\* The open session's actions use exactly the mode the person accepted, or ask
\* while an uncertain start holds them.
EnforcedIsAccepted == Enforced = IF unsure THEN "ask" ELSE Eff(acc)

TypeOK ==
    /\ profile \in Modes \cup {"unset"}
    /\ acc \in Modes \cup {"unset"}
    /\ ceil \in Modes \cup {"none"}
    /\ cur \in Modes
    /\ saved \in BOOLEAN
    /\ unsure \in BOOLEAN
    /\ declined \in Modes \cup {"unset", "none"}

\* A rejected change leaves the session, the profile and the guard as they were.
\* One during a turn leaves only what the turn's own check does.
RejectedChangesNothing ==
    [][(last'.op \in ChangeOps /\ ~last'.ok) =>
           /\ cur' = cur
           /\ last'.op \in MidOps \/ UNCHANGED <<profile, acc, ceil>>
           /\ last'.op \in MidOps => /\ profile' = TurnCheck.p
                                     /\ acc' = TurnCheck.a
                                     /\ ceil' = TurnCheck.c]_vars

\* A prompt's handling matches the mode its actions use, after one question
\* about a widening.
PromptEnforcesMode ==
    [][last'.op = "prompt" =>
           last'.enforce = IF AskNow THEN AskedTable[Enforced']
                           ELSE EnforceTable[Enforced']]_vars

\* A change during a turn applies at the turn's next tool step, lowered to
\* the cap, after the turn's one question about a change.
ToolStepEnforcesMode ==
    [][last'.op \in MidOps =>
           last'.enforce = IF AskNow THEN AskedTable[Enforced']
                           ELSE EnforceTable[Enforced']]_vars

\* An outside narrowing caps the very prompt that finds it.
NarrowingCapsAtOnce ==
    [][(last'.op = "prompt" /\ profile # acc /\ Narrows(acc, profile)) =>
           Rank(Enforced') <= Rank(Eff(profile))]_vars

\* A widening found at a turn is put back on disk.
WideningPutBack ==
    [][(last'.op = "prompt" /\ ~unsure /\ Widens(acc, profile)) => profile' = acc]_vars

\* After an uncertain start a declined change is Not now: the file keeps it.
NotNowWritesNothing ==
    [][(last'.op = "prompt" /\ unsure /\ profile # acc) => profile' = profile]_vars

\* Only the person's choice raises the mode actions use above the accepted
\* one: an outside widening, a new session, or a new process never does.
OutsideWideningNeverRaises ==
    [][Rank(Enforced') > Rank(Enforced) =>
           \/ last'.op \in ChangeOps
           \/ Rank(Enforced') <= Rank(Eff(acc))]_vars

\* Only the person's choice raises the accepted mode.
AcceptedRisesOnlyByChoice ==
    [][Rank(Eff(acc')) > Rank(Eff(acc)) => last'.op \in ChangeOps]_vars

\* The record keeps only a fingerprint, so a start that finds the saved mode
\* changed accepts nothing, narrowing or widening, and holds every action.
UnattributedChangeHeld ==
    [][(last'.op \in {"resume", "fresh"} /\ profile # acc) => (acc' = acc /\ unsure')]_vars

\* A session's actions only reach full access when the person picks it, or
\* when it starts while full access is the accepted mode.
FullAccessOnlyByChoice ==
    [][(Enforced' = "full-access" /\ Enforced # "full-access") =>
           \/ (last'.op \in ChangeOps /\ last'.arg = "full-access")
           \/ (last'.op \in SessionOps /\ acc = "full-access")]_vars
=============================================================================
