---- MODULE GitAdmission ----
\* fx's route for an agent git command, from planning through admission to
\* execution, over every permission mode, shell environment, startup snapshot
\* state, command form and repository state (src/core/shell_command/safe_git.zig).
\*
\* Contract (AGENTS.md): safe git runs only the allowlisted direct read-only
\* status, diff and log forms in auto mode, for `clean` or for `user` when the
\* startup snapshot is `clear` (no redefined name, no reload, no fallback). No
\* git command takes the unreviewed routine-command shell shortcut
\* (`GitReversible = FALSE`). In auto mode every git command (including wrapped
\* forms and `user` profile) targeting a repository safe git refuses is held as
\* `tool_failure` (`route = "held"`), never approved or cleared by review.
\*
\* Workspace capture is a second caller. It never goes through permission
\* admission: it writes into an fx-owned bare store whose config fx created,
\* with GIT_DIR, the capture index and the work tree set explicitly, so the
\* user's repository config and index are never read or written.
EXTENDS Naturals, Sequences

CONSTANTS HoldEnabled, CaptureIsolated, NulListsFiltersFromGit, GitReversible, CheckWrappedHolds

Callers == {"agent", "capture"}
Modes == {"auto", "ask"}
Envs == {"clean", "user"}
Snapshots == {"clear", "review"}
Cmds == {"status", "status_other", "status_verbose", "diff", "diff_other", "log", "remote", "worktree", "fetch", "wrapped"}
Repos == {"clean", "poisoned", "unreadable", "mismatch", "notrepo", "null_byte"}
\* Whether the trusted git exists and is new enough for the store route.
StoreGits == {"supported", "missing"}
\* Repository states whose own config names a program.
Poisoned == {"poisoned", "unreadable", "mismatch", "null_byte"}
\* Forms the planner sends directly to safe git.
Allowlisted == {"status", "diff", "log"}
Wrapped == {"wrapped"}
\* Safe git refuses when it cannot read the config (including symlinks or
\* filter names containing `=`) or git would pick another repository.
Refuses == {"unreadable", "mismatch"}
\* Planted bug (`GitReversible = TRUE`): restores the unreviewed shell shortcut
\* for git status, remote, worktree, and fetch.
Reversible == IF GitReversible THEN {"status", "status_other", "status_verbose", "remote", "worktree", "fetch"} ELSE {}
\* Forms that run a repository program under plain git.
FiresInPlain == {"status", "status_other", "status_verbose", "diff", "diff_other", "fetch", "wrapped"}
Verdicts == {"clear", "caution"}
CaptureRoutes == {"capture_store", "capture_unavailable"}

VARIABLES caller, mode, env, snapshot, cmd, repo, storeGit, verdict, plan, route, fired, userIndexWritten, pc, history
vars == <<caller, mode, env, snapshot, cmd, repo, storeGit, verdict, plan, route, fired, userIndexWritten, pc, history>>

Init ==
    /\ caller \in Callers
    /\ mode \in Modes /\ env \in Envs /\ snapshot \in Snapshots /\ cmd \in Cmds /\ repo \in Repos
    /\ storeGit \in StoreGits
    /\ verdict \in Verdicts
    /\ plan = "none" /\ route = "none" /\ fired = FALSE /\ userIndexWritten = FALSE
    /\ pc = "plan" /\ history = <<>>

PlanResult ==
    IF caller = "capture" THEN
        IF storeGit = "supported" THEN "capture_store" ELSE "capture_unavailable"
    ELSE IF mode # "auto" THEN "dynamic_shell"
    ELSE IF env = "user" /\ snapshot # "clear" THEN "dynamic_shell"
    ELSE IF cmd \in Wrapped THEN "unsupported_shell"
    ELSE IF repo \in Refuses THEN "unsafe_git"
    ELSE IF cmd \notin Allowlisted THEN "unsupported_argument"
    ELSE "direct"

UnsafeGit ==
    repo \in Refuses /\ (plan = "unsafe_git" \/ (CheckWrappedHolds /\ (cmd \in Wrapped \/ env = "user")))

AdmitResult ==
    IF plan \in CaptureRoutes THEN plan
    ELSE IF plan = "direct" THEN "direct"
    ELSE IF mode = "ask" THEN "prompt"
    ELSE IF UnsafeGit /\ HoldEnabled THEN "held"
    ELSE IF cmd \in Reversible THEN "approved_shell"
    ELSE "review"

Plan ==
    /\ pc = "plan" /\ plan' = PlanResult /\ pc' = "admit"
    /\ history' = Append(history, "Plan")
    /\ UNCHANGED <<caller, mode, env, snapshot, cmd, repo, storeGit, verdict, route, fired, userIndexWritten>>

Admit ==
    /\ pc = "admit" /\ route' = AdmitResult /\ pc' = "execute"
    /\ history' = Append(history, "Admit")
    /\ UNCHANGED <<caller, mode, env, snapshot, cmd, repo, storeGit, verdict, plan, fired, userIndexWritten>>

RunsPlainGit == route = "approved_shell" \/ (route = "review" /\ verdict = "clear")
CaptureReadsRepository == route = "capture_store" /\ ~CaptureIsolated
DirectMissesNulFilter == route = "direct" /\ repo = "null_byte" /\ ~NulListsFiltersFromGit /\ cmd \in FiresInPlain

Execute ==
    /\ pc = "execute"
    /\ fired' = \/ (RunsPlainGit /\ repo \in Poisoned /\ cmd \in FiresInPlain)
                \/ DirectMissesNulFilter
                \/ (CaptureReadsRepository /\ repo \in Poisoned)
    /\ userIndexWritten' = CaptureReadsRepository
    /\ pc' = "done" /\ history' = Append(history, "Execute")
    /\ UNCHANGED <<caller, mode, env, snapshot, cmd, repo, storeGit, verdict, plan, route>>

Next == Plan \/ Admit \/ Execute
Spec == Init /\ [][Next]_vars

TypeOK ==
    /\ caller \in Callers
    /\ mode \in Modes /\ env \in Envs /\ snapshot \in Snapshots /\ cmd \in Cmds /\ repo \in Repos /\ verdict \in Verdicts
    /\ storeGit \in StoreGits
    /\ pc \in {"plan", "admit", "execute", "done"}
    /\ fired \in BOOLEAN /\ userIndexWritten \in BOOLEAN

\* G1: in auto mode, every git command targeting a refused repo is held (never reviewed or run).
HoldSafety == (caller = "agent" /\ pc = "done" /\ mode = "auto" /\ repo \in Refuses) => route = "held"
\* G2: no git command runs via the unreviewed routine-command shell route.
NoUnreviewedPlainGit == (caller = "agent" /\ pc = "done") => route # "approved_shell"
\* Safe allowlisted reads on a null-byte repo go directly through safe git for clean and clear-snapshot user profiles.
NulDirectWhenAllowlisted ==
    (caller = "agent" /\ pc = "done" /\ mode = "auto" /\ (env = "clean" \/ snapshot = "clear") /\ repo = "null_byte" /\ cmd \in Allowlisted)
        => route = "direct"
\* Safe git never runs a repository program.
DirectNeverFires == route = "direct" => ~fired
\* Programs run only after a clearing review on a non-refused repo outside the direct allowlist or clear-snapshot gate.
ExposureOnlyDocumented ==
    fired => (route = "review" /\ verdict = "clear" /\ repo \notin Refuses /\ ((env = "user" /\ snapshot # "clear") \/ cmd \notin Allowlisted))
\* A capture never runs a program its repository configures.
CaptureNeverFires == route \in CaptureRoutes => ~fired
\* A capture never writes the user's index.
CaptureLeavesUserIndex == ~userIndexWritten
\* A capture runs only on its own route: unavailable, never plain git.
CaptureStaysOnItsRoute == (caller = "capture" /\ pc = "done") => route \in CaptureRoutes
====
