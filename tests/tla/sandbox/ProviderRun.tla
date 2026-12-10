----------------------------- MODULE ProviderRun -----------------------------
(***************************************************************************)
(* One or two shell calls that fx runs through `fx sandbox run` over the   *)
(* Vercel Sandbox CLI.                                                     *)
(*                                                                         *)
(* Before any sandbox CLI call:                                            *)
(* - Consent comes from `~/.fx/sandbox/config.json` (`copy`), or a person  *)
(*   answering Yes. A file in the repository never counts.                 *)
(* - The CLI link folder (`~/.fx/sandbox/vercel/.vercel/project.json`)     *)
(*   must exist; when unlinked, `fx sandbox run` stops with exit 125       *)
(*   before any Vercel Sandbox call.                                       *)
(*                                                                         *)
(* Execution and stop protocol (PR 3):                                     *)
(* - Every CLI error exits 1, the same as a command's `exit 1`, so the     *)
(*   program reads nonce-authenticated start/exit/cancel markers.          *)
(* - Signaling the local CLI does not stop the remote command. The program *)
(*   runs a second exec (`helper.sh kill <nonce>`) that writes the cancel  *)
(*   mark FIRST and then reads `<nonce>.pgid` and signals `-<pgid>`.       *)
(* - The helper (`helper.sh run`) runs under `setsid`, writes `<nonce>.pgid`*)
(*   FIRST, and THEN checks `<nonce>.cancel` before starting the command.  *)
(*   This Dekker-style second guard closes the race where a late exec      *)
(*   arrives while a stop is in flight.                                    *)
(* - The helper also guards the sandbox tree with its lock and generation  *)
(*   check so a late request never runs on a moved tree.                   *)
(* - If the stream ends after the start marker and before the exit marker, *)
(*   the program kills the remote process group and reports 255 (unknown). *)
(***************************************************************************)
EXTENDS Integers, FiniteSets

CONSTANTS
    Calls,          \* the shell calls, as model values
    Bug,            \* "none", or the one defect a config plants
    FolderKind,     \* "git" (worktree) or "plain" (non-git one-way copy)
    Identity,       \* "per_agent" or "per_worktree"
    SameOwner,      \* TRUE: every call comes from one agent; FALSE: distinct owners
    Channel,        \* "tui", "headless", or "sub_agent"
    CopyConfig,     \* "covers" or "none"
    RepoClaim,      \* TRUE: repo holds a file claiming grant (must not count)
    YesScope,       \* "process" or "config"
    Linked,         \* TRUE: ~/.fx/sandbox/vercel/.vercel/project.json exists
    Faults,         \* TRUE: CLI calls can fail, stream can end after start
    Grace,          \* ticks between fx's SIGTERM and SIGKILL
    KillTicks,      \* ticks the remote kill exec takes to land
    MaxEdits        \* Mac edits in one behavior

ASSUME Bug \in {"none", "copy_during_run", "cli_code", "signal_only_stop",
                "no_cancel_mark", "no_dirty_check", "copy_before_consent",
                "lost_as_125", "no_remote_lock", "repo_file_grants",
                "ask_despite_config", "skip_link_check", "late_exec_no_recheck",
                "pull_loses_mac_edit", "force_keeps_dirty",
                "plain_overwrite_sandbox", "plain_pull_not_refused"}
ASSUME FolderKind \in {"git", "plain"}
ASSUME Identity \in {"per_agent", "per_worktree"}
ASSUME Channel \in {"tui", "headless", "sub_agent"}
ASSUME CopyConfig \in {"none", "covers"}
ASSUME RepoClaim \in BOOLEAN
ASSUME YesScope \in {"process", "config"}
ASSUME Linked \in BOOLEAN

Owner(c) == IF SameOwner THEN "a1" ELSE c
Owners == {Owner(c) : c \in Calls}
RemoteGuard == Bug \notin {"copy_during_run", "no_remote_lock"}
Box(c) == IF Identity = "per_agent" THEN Owner(c) ELSE "worktree"
Boxes == {Box(c) : c \in Calls}
InBox(b) == {c \in Calls : Box(c) = b}

Phases == {"idle", "consent", "asking", "link", "lock", "copying", "exec", "running",
           "cleanup", "done"}
Results == {"none", "ran", "125", "143", "255", "forced", "E7", "E8", "E10"}
Files == {"f1", "f2"}

VARIABLES
    consent,        \* [Owners -> {"none", "yes", "declined"}]
    asking,         \* calls whose copy question is open
    macVer,         \* Mac worktree version
    edits,          \* Mac edits so far
    copyVer,        \* [Boxes -> -1..]: sandbox copy version (-1: none/unknown)
    dirty,          \* [Boxes -> BOOLEAN]: git sandbox has unpulled edits
    plainMac,       \* [Files -> 0..MaxEdits]: Mac file versions (plain folder)
    plainSent,      \* [Boxes -> [Files -> -1..MaxEdits]]: last sent file versions
    plainDirty,     \* [Boxes -> SUBSET Files]: files modified in sandbox (plain folder)
    holders,        \* [Boxes -> SUBSET Calls]: calls holding Mac run lock shared
    copier,         \* [Boxes -> Calls \cup {"none"}]: call holding Mac lock alone
    phase,          \* [Calls -> Phases]
    sent,           \* [Calls -> BOOLEAN]: exec request is out
    pgidWritten,    \* [Calls -> BOOLEAN]: helper wrote <nonce>.pgid
    helperChecked,  \* [Calls -> BOOLEAN]: helper checked <nonce>.cancel (used for Dekker bug)
    wantVer,        \* [Calls -> -1..]: version expected by this call
    seenVer,        \* [Calls -> -1..]: version command saw when started
    started,        \* [Calls -> BOOLEAN]: program read fxstart marker
    remote,         \* [Calls -> {"none", "running", "exited", "killed"}]
    code,           \* [Calls -> 0..1]: command exit code
    stopReq,        \* [Calls -> BOOLEAN]: fx sent SIGTERM
    term,           \* [Calls -> -1..Grace]: ticks since SIGTERM, or -1
    killWait,       \* [Calls -> -1..KillTicks]: ticks kill exec in flight, or -1
    cancelled,      \* [Calls -> BOOLEAN]: <nonce>.cancel exists in sandbox
    prog,           \* [Calls -> {"none", "live", "dead"}]
    force,          \* [Calls -> BOOLEAN]: call runs with --force
    result,         \* [Calls -> Results]
    repCode,        \* [Calls -> -1..1]
    lostSandbox,    \* non-force copy overwrote unpulled sandbox changes
    lostLocalEdit,  \* pull overwrote a conflicting Mac edit
    forceKeptDirty, \* --force kept old sandbox changes instead of discarding them
    plainPulled,    \* plain pull without paths succeeded on a plain folder (must refuse)
    copiedEarly,    \* copy happened before consent
    treeMoved,      \* copy moved tree while a command ran
    calledUnlinked  \* sandbox CLI called while Linked = FALSE

vars == <<consent, asking, macVer, edits, copyVer, dirty, plainMac, plainSent, plainDirty,
          holders, copier, phase, sent, pgidWritten, helperChecked, wantVer, seenVer,
          started, remote, code, stopReq, term, killWait, cancelled, prog, force, result,
          repCode, lostSandbox, lostLocalEdit, forceKeptDirty, plainPulled, copiedEarly,
          treeMoved, calledUnlinked>>

person == <<macVer, edits, plainMac>>
plainv == <<plainSent, plainDirty>>
marks == <<lostSandbox, lostLocalEdit, forceKeptDirty, plainPulled, copiedEarly, treeMoved, calledUnlinked>>
stopv == <<stopReq, term, killWait, cancelled>>
helperv == <<pgidWritten, helperChecked>>

PlainChanged(b) == {f \in Files : plainSent[b][f] # plainMac[f]}
PlainConflict(b) == PlainChanged(b) \cap plainDirty[b]

Granted(o) == CopyConfig = "covers" \/ consent[o] = "yes"
Counted(o) ==
    \/ IF Bug = "ask_despite_config" THEN consent[o] = "yes" ELSE Granted(o)
    \/ Bug = "repo_file_grants" /\ RepoClaim

Init ==
    /\ consent = [o \in Owners |-> "none"]
    /\ asking = {}
    /\ macVer = 0
    /\ edits = 0
    /\ copyVer = [b \in Boxes |-> -1]
    /\ dirty = [b \in Boxes |-> FALSE]
    /\ plainMac = [f \in Files |-> 0]
    /\ plainSent = [b \in Boxes |-> [f \in Files |-> -1]]
    /\ plainDirty = [b \in Boxes |-> {}]
    /\ holders = [b \in Boxes |-> {}]
    /\ copier = [b \in Boxes |-> "none"]
    /\ phase = [c \in Calls |-> "idle"]
    /\ sent = [c \in Calls |-> FALSE]
    /\ pgidWritten = [c \in Calls |-> FALSE]
    /\ helperChecked = [c \in Calls |-> FALSE]
    /\ wantVer = [c \in Calls |-> -1]
    /\ seenVer = [c \in Calls |-> -1]
    /\ started = [c \in Calls |-> FALSE]
    /\ remote = [c \in Calls |-> "none"]
    /\ code = [c \in Calls |-> 0]
    /\ stopReq = [c \in Calls |-> FALSE]
    /\ term = [c \in Calls |-> -1]
    /\ killWait = [c \in Calls |-> -1]
    /\ cancelled = [c \in Calls |-> FALSE]
    /\ prog = [c \in Calls |-> "none"]
    /\ force = [c \in Calls |-> FALSE]
    /\ result = [c \in Calls |-> "none"]
    /\ repCode = [c \in Calls |-> -1]
    /\ lostSandbox = FALSE
    /\ lostLocalEdit = FALSE
    /\ forceKeptDirty = FALSE
    /\ plainPulled = FALSE
    /\ copiedEarly = FALSE
    /\ treeMoved = FALSE
    /\ calledUnlinked = FALSE

Finish(c, res, rc) ==
    /\ phase' = [phase EXCEPT ![c] = "done"]
    /\ result' = [result EXCEPT ![c] = res]
    /\ repCode' = [repCode EXCEPT ![c] = rc]
    /\ holders' = [holders EXCEPT ![Box(c)] = @ \ {c}]
    /\ copier' = [copier EXCEPT ![Box(c)] = IF @ = c THEN "none" ELSE @]
    /\ prog' = [prog EXCEPT ![c] = IF @ = "live" THEN "dead" ELSE @]

-----------------------------------------------------------------------------
(* Placement, consent, and link check before any sandbox CLI call.         *)

Place(c) ==
    /\ phase[c] = "idle"
    /\ phase' = [phase EXCEPT ![c] = "consent"]
    /\ force' = [force EXCEPT ![c] = FALSE]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, sent,
                   helperv, wantVer, seenVer, started, remote, code, stopv, prog,
                   result, repCode, marks>>

PlaceForce(c) ==
    /\ phase[c] = "idle"
    /\ IF FolderKind = "git" THEN dirty[Box(c)] ELSE plainDirty[Box(c)] # {}
    /\ phase' = [phase EXCEPT ![c] = "consent"]
    /\ force' = [force EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, sent,
                   helperv, wantVer, seenVer, started, remote, code, stopv, prog,
                   result, repCode, marks>>

ToLinkCheck(c) ==
    /\ phase' = [phase EXCEPT ![c] = "link"]
    /\ prog' = [prog EXCEPT ![c] = "live"]

CheckConsent(c) ==
    /\ phase[c] = "consent"
    /\ IF Counted(Owner(c)) \/ Bug = "copy_before_consent"
         THEN /\ ToLinkCheck(c)
              /\ UNCHANGED <<consent, asking, result, repCode, holders, copier>>
       ELSE IF consent[Owner(c)] = "declined"
         THEN /\ Finish(c, "E8", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE IF Channel = "headless"
         THEN /\ Finish(c, "E7", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE IF Channel = "sub_agent"
         THEN /\ Finish(c, "E10", -1)
              /\ UNCHANGED <<consent, asking>>
       ELSE /\ \A d \in asking : Owner(d) # Owner(c)
            /\ asking' = asking \cup {c}
            /\ phase' = [phase EXCEPT ![c] = "asking"]
            /\ UNCHANGED <<consent, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<person, copyVer, dirty, plainv, sent, helperv, wantVer, seenVer, started,
                   remote, code, stopv, force, marks>>

AnswerYes(c) ==
    /\ phase[c] = "asking"
    /\ consent' = IF YesScope = "config"
                    THEN [o \in Owners |-> "yes"]
                    ELSE [consent EXCEPT ![Owner(c)] = "yes"]
    /\ asking' = asking \ {c}
    /\ ToLinkCheck(c)
    /\ UNCHANGED <<person, copyVer, dirty, plainv, holders, copier, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, result, repCode, marks>>

AnswerNo(c) ==
    /\ phase[c] = "asking"
    /\ consent' = [consent EXCEPT ![Owner(c)] = "declined"]
    /\ asking' = asking \ {c}
    /\ Finish(c, "E8", -1)
    /\ UNCHANGED <<person, copyVer, dirty, plainv, sent, helperv, wantVer, seenVer, started,
                   remote, code, stopv, force, marks>>

\* Link check on ~/.fx/sandbox/vercel/.vercel/project.json.
CheckLink(c) ==
    /\ phase[c] = "link"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ IF Linked \/ Bug = "skip_link_check"
         THEN /\ phase' = [phase EXCEPT ![c] = "lock"]
              /\ UNCHANGED <<holders, copier, prog, result, repCode>>
       ELSE Finish(c, "125", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

-----------------------------------------------------------------------------
(* Run lock and copy / box prep.                                           *)

ShareLock(c) ==
    LET b == Box(c) IN
    /\ phase[c] = "lock"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ ~force[c]
    /\ copyVer[b] = macVer
    /\ FolderKind = "git" => ~dirty[b]
    /\ FolderKind = "plain" => PlainChanged(b) = {}
    /\ copier[b] = "none"
    /\ calledUnlinked' = (calledUnlinked \/ ~Linked)
    /\ holders' = [holders EXCEPT ![b] = @ \cup {c}]
    /\ wantVer' = [wantVer EXCEPT ![c] = copyVer[b]]
    /\ sent' = [sent EXCEPT ![c] = TRUE]
    /\ phase' = [phase EXCEPT ![c] = "exec"]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, copier, helperv, seenVer,
                   started, remote, code, stopv, prog, force, result, repCode,
                   lostSandbox, lostLocalEdit, forceKeptDirty, plainPulled, copiedEarly, treeMoved>>

TakeLockToCopy(c) ==
    LET b == Box(c) IN
    /\ phase[c] = "lock"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ IF FolderKind = "git"
         THEN copyVer[b] # macVer \/ dirty[b] \/ force[c]
         ELSE copyVer[b] # macVer \/ PlainChanged(b) # {} \/ force[c]
    /\ copier[b] = "none"
    /\ holders[b] = {} \/ Bug = "copy_during_run"
    /\ IF FolderKind = "git" /\ dirty[b] /\ ~force[c] /\ Bug # "no_dirty_check"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED copier
       ELSE IF FolderKind = "plain" /\ PlainConflict(b) # {} /\ ~force[c] /\ Bug # "plain_overwrite_sandbox"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED copier
       ELSE IF (\E d \in InBox(b) : remote[d] = "running") /\ Bug # "copy_during_run"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED copier
       ELSE /\ copier' = [copier EXCEPT ![b] = c]
            /\ phase' = [phase EXCEPT ![c] = "copying"]
            /\ UNCHANGED <<holders, result, repCode, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

Copy(c) ==
    LET b == Box(c)
        written == IF force[c] THEN Files ELSE PlainChanged(b)
    IN
    /\ phase[c] = "copying"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ RemoteGuard => \A d \in InBox(b) : remote[d] # "running"
    /\ copyVer' = [copyVer EXCEPT ![b] = macVer]
    /\ IF FolderKind = "git"
         THEN /\ dirty' = IF force[c] /\ Bug = "force_keeps_dirty"
                            THEN dirty
                            ELSE [dirty EXCEPT ![b] = FALSE]
              /\ lostSandbox' = (lostSandbox \/ (dirty[b] /\ ~force[c]))
              /\ forceKeptDirty' = (forceKeptDirty \/ (force[c] /\ dirty[b] /\ Bug = "force_keeps_dirty"))
              /\ UNCHANGED plainv
         ELSE /\ plainSent' = [plainSent EXCEPT ![b] = [f \in Files |-> IF f \in written THEN plainMac[f] ELSE @[f]]]
              /\ plainDirty' = IF force[c] /\ Bug = "force_keeps_dirty"
                                 THEN plainDirty
                                 ELSE [plainDirty EXCEPT ![b] = @ \ written]
              /\ lostSandbox' = (lostSandbox \/ ((written \cap plainDirty[b]) # {} /\ ~force[c]))
              /\ forceKeptDirty' = (forceKeptDirty \/ (force[c] /\ plainDirty[b] # {} /\ Bug = "force_keeps_dirty"))
              /\ UNCHANGED dirty
    /\ copiedEarly' = (copiedEarly \/ ~Granted(Owner(c)))
    /\ treeMoved' = (treeMoved \/ \E d \in InBox(b) : remote[d] = "running")
    /\ calledUnlinked' = (calledUnlinked \/ ~Linked)
    /\ copier' = [copier EXCEPT ![b] = "none"]
    /\ holders' = [holders EXCEPT ![b] = @ \cup {c}]
    /\ wantVer' = [wantVer EXCEPT ![c] = macVer]
    /\ sent' = [sent EXCEPT ![c] = TRUE]
    /\ phase' = [phase EXCEPT ![c] = "exec"]
    /\ UNCHANGED <<consent, asking, person, helperv, seenVer, started, remote, code,
                   stopv, prog, force, result, repCode, lostLocalEdit, plainPulled>>

CopyFails(c) ==
    LET b == Box(c) IN
    /\ Faults
    /\ phase[c] = "copying"
    /\ prog[c] = "live"
    /\ copyVer' = [copyVer EXCEPT ![b] = -1]
    /\ Finish(c, "125", -1)
    /\ UNCHANGED <<consent, asking, person, dirty, plainv, sent, helperv, wantVer, seenVer,
                   started, remote, code, stopv, force, marks>>

-----------------------------------------------------------------------------
(* Remote helper (`helper.sh run`) and Dekker late-exec guard.             *)

\* Buggy ordering ("late_exec_no_recheck"): helper checks .cancel BEFORE writing
\* .pgid, leaving a window where Kill writes .cancel, sees no .pgid, finishes,
\* and then Start writes .pgid and launches the command orphaned.
HelperCheckBeforePgid(c) ==
    /\ Bug = "late_exec_no_recheck"
    /\ sent[c]
    /\ remote[c] = "none"
    /\ ~helperChecked[c]
    /\ ~cancelled[c]
    /\ helperChecked' = [helperChecked EXCEPT ![c] = TRUE]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, phase,
                   sent, pgidWritten, wantVer, seenVer, started, remote, code,
                   stopv, prog, force, result, repCode, marks>>

\* Correct ordering: helper writes <nonce>.pgid FIRST, then checks <nonce>.cancel.
\* If .cancel is absent, it emits fxstart and starts the command.
Start(c) ==
    /\ sent[c]
    /\ remote[c] = "none"
    /\ IF Bug = "late_exec_no_recheck"
         THEN helperChecked[c] \* already checked before writing pgid!
         ELSE ~cancelled[c]    \* wrote pgid first, then checked .cancel atomically
    /\ RemoteGuard => copier[Box(c)] = "none" /\ copyVer[Box(c)] = wantVer[c]
    /\ pgidWritten' = [pgidWritten EXCEPT ![c] = TRUE]
    /\ remote' = [remote EXCEPT ![c] = "running"]
    /\ seenVer' = [seenVer EXCEPT ![c] = copyVer[Box(c)]]
    /\ IF prog[c] = "live" /\ phase[c] = "exec"
         THEN /\ started' = [started EXCEPT ![c] = TRUE]
              /\ phase' = [phase EXCEPT ![c] = "running"]
         ELSE UNCHANGED <<started, phase>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, sent,
                   helperChecked, wantVer, code, stopv, prog, force, result, repCode, marks>>

\* Late exec arrives after Kill wrote .cancel: helper writes .pgid, sees .cancel,
\* prints fxcancelled:<nonce> and does NOT start the command.
CancelledAtStart(c) ==
    /\ Bug # "late_exec_no_recheck"
    /\ sent[c]
    /\ remote[c] = "none"
    /\ cancelled[c]
    /\ sent' = [sent EXCEPT ![c] = FALSE]
    /\ IF prog[c] = "live" /\ phase[c] = "exec"
         THEN Finish(c, "143", -1)
         ELSE UNCHANGED <<phase, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

StaleStart(c) ==
    /\ RemoteGuard
    /\ sent[c]
    /\ remote[c] = "none"
    /\ ~cancelled[c]
    /\ copier[Box(c)] = "none"
    /\ copyVer[Box(c)] # wantVer[c]
    /\ sent' = [sent EXCEPT ![c] = FALSE]
    /\ IF prog[c] = "live" /\ phase[c] = "exec"
         THEN Finish(c, "125", -1)
         ELSE UNCHANGED <<phase, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

CliFails(c) ==
    /\ Faults
    /\ phase[c] = "exec"
    /\ remote[c] = "none"
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ sent' = [sent EXCEPT ![c] = FALSE]
    /\ IF Bug = "cli_code" THEN Finish(c, "ran", 1) ELSE Finish(c, "125", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

CommandEnds(c) ==
    /\ remote[c] = "running"
    /\ IF FolderKind = "git"
         THEN /\ \E rc \in {0, 1}, wrote \in BOOLEAN :
                   /\ code' = [code EXCEPT ![c] = rc]
                   /\ dirty' = [dirty EXCEPT ![Box(c)] = @ \/ wrote]
              /\ UNCHANGED plainv
         ELSE /\ \E rc \in {0, 1}, touched \in SUBSET Files :
                   /\ code' = [code EXCEPT ![c] = rc]
                   /\ plainDirty' = [plainDirty EXCEPT ![Box(c)] = @ \cup touched]
              /\ UNCHANGED <<dirty, plainSent>>
    /\ remote' = [remote EXCEPT ![c] = "exited"]
    /\ UNCHANGED <<consent, asking, person, copyVer, holders, copier, phase, sent,
                   helperv, wantVer, seenVer, started, stopv, prog, force, result, repCode, marks>>

Report(c) ==
    /\ phase[c] = "running"
    /\ prog[c] = "live"
    /\ remote[c] = "exited"
    /\ killWait[c] = -1
    /\ Finish(c, "ran", code[c])
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopv, force, marks>>

StreamLost(c) ==
    /\ Faults
    /\ phase[c] = "running"
    /\ prog[c] = "live"
    /\ killWait[c] = -1
    /\ ~stopReq[c]
    /\ IF Bug = "lost_as_125"
         THEN /\ Finish(c, "125", -1)
              /\ UNCHANGED killWait
       ELSE /\ phase' = [phase EXCEPT ![c] = "cleanup"]
            /\ killWait' = [killWait EXCEPT ![c] = 0]
            /\ UNCHANGED <<holders, copier, prog, result, repCode>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopReq, term, cancelled, force, marks>>

-----------------------------------------------------------------------------
(* Stop: SIGTERM to fx sandbox run -> remote kill exec -> SIGKILL at Grace *)

Stop(c) ==
    /\ phase[c] \in {"link", "lock", "copying", "exec", "running"}
    /\ prog[c] = "live"
    /\ ~stopReq[c]
    /\ stopReq' = [stopReq EXCEPT ![c] = TRUE]
    /\ term' = [term EXCEPT ![c] = 0]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, phase,
                   sent, helperv, wantVer, seenVer, started, remote, code, killWait,
                   cancelled, prog, force, result, repCode, marks>>

StopBeforeExec(c) ==
    LET b == Box(c) IN
    /\ stopReq[c]
    /\ prog[c] = "live"
    /\ phase[c] \in {"link", "lock", "copying"}
    /\ copyVer' = [copyVer EXCEPT ![b] = IF phase[c] = "copying" THEN -1 ELSE @]
    /\ Finish(c, "143", -1)
    /\ UNCHANGED <<consent, asking, person, dirty, plainv, sent, helperv, wantVer, seenVer,
                   started, remote, code, stopv, force, marks>>

StopAfterExec(c) ==
    /\ stopReq[c]
    /\ prog[c] = "live"
    /\ phase[c] \in {"exec", "running"}
    /\ killWait[c] = -1
    /\ IF Bug = "signal_only_stop" \/ (Bug = "no_cancel_mark" /\ ~started[c])
         THEN /\ Finish(c, "143", -1)
              /\ UNCHANGED killWait
         ELSE /\ killWait' = [killWait EXCEPT ![c] = 0]
              /\ phase' = [phase EXCEPT ![c] = "cleanup"]
              /\ UNCHANGED <<holders, copier, prog, result, repCode>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopReq, term, cancelled, force, marks>>

\* Kill writes <nonce>.cancel FIRST, then reads <nonce>.pgid and kills the group.
KillLands(c) ==
    /\ killWait[c] = KillTicks
    /\ cancelled' = [cancelled EXCEPT ![c] = TRUE]
    /\ remote' = [remote EXCEPT ![c] = IF @ = "running" /\ pgidWritten[c] THEN "killed" ELSE @]
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ IF prog[c] = "live"
         THEN Finish(c, IF stopReq[c] THEN "143" ELSE "255", -1)
         ELSE UNCHANGED <<phase, result, repCode, holders, copier, prog>>
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, code, stopReq, term, force, marks>>

KillFails(c) ==
    /\ Faults
    /\ killWait[c] \in 0..KillTicks
    /\ prog[c] = "live"
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ Finish(c, "255", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopReq, term, cancelled, force, marks>>

SigKill(c) ==
    /\ term[c] = Grace
    /\ prog[c] = "live"
    /\ killWait' = [killWait EXCEPT ![c] = -1]
    /\ Finish(c, "forced", -1)
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, sent, helperv, wantVer,
                   seenVer, started, remote, code, stopReq, term, cancelled, force, marks>>

Reacting(c) == stopReq[c] /\ prog[c] = "live" /\ killWait[c] = -1
               /\ phase[c] \in {"link", "lock", "copying", "exec", "running"}

Tick ==
    /\ \E c \in Calls : (term[c] \in 0..(Grace - 1) /\ prog[c] = "live") \/ killWait[c] \in 0..(KillTicks - 1)
    /\ \A c \in Calls : ~(term[c] = Grace /\ prog[c] = "live")
    /\ \A c \in Calls : killWait[c] # KillTicks
    /\ \A c \in Calls : ~Reacting(c)
    /\ term' = [c \in Calls |-> IF term[c] \in 0..(Grace - 1) /\ prog[c] = "live" THEN term[c] + 1 ELSE term[c]]
    /\ killWait' = [c \in Calls |-> IF killWait[c] \in 0..(KillTicks - 1) THEN killWait[c] + 1 ELSE killWait[c]]
    /\ UNCHANGED <<consent, asking, person, copyVer, dirty, plainv, holders, copier, phase,
                   sent, helperv, wantVer, seenVer, started, remote, code, stopReq,
                   cancelled, prog, force, result, repCode, marks>>

-----------------------------------------------------------------------------
(* Mac edits and explicit pull.                                            *)

Edit ==
    /\ edits < MaxEdits
    /\ edits' = edits + 1
    /\ macVer' = macVer + 1
    /\ IF FolderKind = "git"
         THEN UNCHANGED plainMac
         ELSE \E f \in Files : plainMac' = [plainMac EXCEPT ![f] = @ + 1]
    /\ UNCHANGED <<consent, asking, copyVer, dirty, plainv, holders, copier, phase, sent,
                   helperv, wantVer, seenVer, started, remote, code, stopv, prog,
                   force, result, repCode, marks>>

\* `fx sandbox pull` (without paths):
\* - On git: runs `git apply --check` before `git apply`.
\* - On plain folders: MUST refuse with M13 (unless Bug = "plain_pull_not_refused").
Pull(b) ==
    /\ IF FolderKind = "git"
         THEN /\ dirty[b]
              /\ holders[b] = {}
              /\ copier[b] = "none"
              /\ \A d \in InBox(b) : remote[d] # "running"
              /\ IF macVer > copyVer[b] /\ Bug = "pull_loses_mac_edit"
                   THEN /\ lostLocalEdit' = TRUE
                        /\ macVer' = macVer + 1
                        /\ copyVer' = [copyVer EXCEPT ![b] = macVer + 1]
                        /\ dirty' = [dirty EXCEPT ![b] = FALSE]
                 ELSE IF macVer > copyVer[b]
                   THEN \/ /\ macVer' = macVer + 1
                           /\ dirty' = [dirty EXCEPT ![b] = FALSE]
                           /\ UNCHANGED <<copyVer, lostLocalEdit>>
                        \/ UNCHANGED <<macVer, copyVer, dirty, lostLocalEdit>>
                 ELSE /\ macVer' = macVer + 1
                      /\ copyVer' = [copyVer EXCEPT ![b] = macVer + 1]
                      /\ dirty' = [dirty EXCEPT ![b] = FALSE]
                      /\ UNCHANGED lostLocalEdit
              /\ UNCHANGED <<plainMac, plainv, plainPulled>>
         ELSE /\ plainDirty[b] # {}
              /\ holders[b] = {}
              /\ copier[b] = "none"
              /\ \A d \in InBox(b) : remote[d] # "running"
              /\ IF Bug = "plain_pull_not_refused"
                   THEN /\ plainPulled' = TRUE
                        /\ plainDirty' = [plainDirty EXCEPT ![b] = {}]
                   ELSE UNCHANGED <<plainPulled, plainDirty>>
              /\ UNCHANGED <<macVer, plainMac, copyVer, dirty, plainSent, lostLocalEdit>>
    /\ UNCHANGED <<consent, asking, edits, holders, copier, phase, sent, helperv,
                   wantVer, seenVer, started, remote, code, stopv, prog, force, result,
                   repCode, lostSandbox, forceKeptDirty, copiedEarly, treeMoved, calledUnlinked>>

AllDone == \A c \in Calls : phase[c] = "done" /\ remote[c] # "running"

Next ==
    \/ \E c \in Calls :
        \/ Place(c) \/ PlaceForce(c) \/ CheckConsent(c) \/ AnswerYes(c) \/ AnswerNo(c) \/ CheckLink(c)
        \/ ShareLock(c) \/ TakeLockToCopy(c) \/ Copy(c) \/ CopyFails(c)
        \/ HelperCheckBeforePgid(c) \/ Start(c) \/ CancelledAtStart(c) \/ StaleStart(c)
        \/ CliFails(c) \/ CommandEnds(c) \/ Report(c) \/ StreamLost(c)
        \/ Stop(c) \/ StopBeforeExec(c) \/ StopAfterExec(c) \/ KillLands(c)
        \/ KillFails(c) \/ SigKill(c)
    \/ Tick
    \/ Edit
    \/ \E b \in Boxes : Pull(b)
    \/ (AllDone /\ UNCHANGED vars)

Fairness ==
    /\ \A c \in Calls :
        /\ WF_vars(Place(c)) /\ WF_vars(CheckConsent(c)) /\ WF_vars(AnswerYes(c))
        /\ WF_vars(CheckLink(c))
        /\ WF_vars(ShareLock(c)) /\ WF_vars(TakeLockToCopy(c)) /\ WF_vars(Copy(c))
        /\ WF_vars(HelperCheckBeforePgid(c)) /\ WF_vars(Start(c))
        /\ WF_vars(CancelledAtStart(c)) /\ WF_vars(StaleStart(c))
        /\ WF_vars(CommandEnds(c)) /\ WF_vars(Report(c))
        /\ WF_vars(StopBeforeExec(c)) /\ WF_vars(StopAfterExec(c))
        /\ WF_vars(KillLands(c)) /\ WF_vars(SigKill(c))
    /\ WF_vars(Tick)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Invariants and liveness.                                                *)

TypeOK ==
    /\ consent \in [Owners -> {"none", "yes", "declined"}]
    /\ asking \subseteq Calls
    /\ phase \in [Calls -> Phases]
    /\ force \in [Calls -> BOOLEAN]
    /\ result \in [Calls -> Results]
    /\ remote \in [Calls -> {"none", "running", "exited", "killed"}]
    /\ holders \in [Boxes -> SUBSET Calls]
    /\ plainDirty \in [Boxes -> SUBSET Files]
    /\ plainPulled \in BOOLEAN

NoCopyWithoutConsent == ~copiedEarly
NoCallWithoutLink == ~calledUnlinked
NoQuestionWithoutChannel == Channel # "tui" => asking = {}
NoQuestionWhenCovered == CopyConfig = "covers" => asking = {}
CoveredNeverRefused ==
    CopyConfig = "covers" => \A c \in Calls : result[c] \notin {"E7", "E8", "E10"}

ExitTruth ==
    \A c \in Calls :
        /\ result[c] = "125" => remote[c] = "none" /\ ~sent[c]
        /\ result[c] = "ran" => remote[c] = "exited" /\ repCode[c] = code[c]
        /\ result[c] = "143" => stopReq[c]
        /\ result[c] = "255" => wantVer[c] >= 0

NoOrphanAfterStop ==
    \A c \in Calls : result[c] \in {"143", "forced", "125"} => remote[c] # "running"

SeesOwnTree == \A c \in Calls : started[c] => seenVer[c] = wantVer[c]
TreeStableDuringRun == ~treeMoved
NoSandboxWorkLost == ~lostSandbox
NoLostLocalEdit == ~lostLocalEdit
ForceDiscardsDirty == ~forceKeptDirty
NoPlainPullWithoutPath == ~plainPulled

NoRunWithoutQuestionHeadless == Channel = "headless" => \A c \in Calls : result[c] # "ran"
NeverBlocked == \A c \in Calls : result[c] # "125"

EventuallyEnds == \A c \in Calls : <>(phase[c] = "done")

=============================================================================
