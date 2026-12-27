#!/bin/sh
# Model-check one hooks v2 event run (HookRun.tla), one hooks v2 turn
# (HookTurn.tla), and per-hook trust for hooks v2 (FolderTrust.tla) with TLC,
# and require each config's expected verdict.
#
# The code for these models is not landed yet.
#
# hookrun.cfg is the PreToolUse design and must pass. hookrun-new.cfg adds an
# unapproved new hook; hookrun-notification.cfg models Notification; both must
# pass too. Each hookrun-mutation-*.cfg plants one defect, and the rule it
# names must catch it:
#
#   broken-allows          a broken blocking hook gives no opinion          BrokenBlocks
#   allow-beats-deny       an allow wins over a deny                       DenyAlwaysBlocks
#   changed-allows         a changed hook is ignored                       ChangedBlocks
#   act-before-result      fx blocks before the result, with the right
#                          result by the wrong steps                       NoActBeforeResult
#   result-before-answer   the result comes before an exited hook answers,
#                          with another hook's deny still blocking         NoResultBeforeAnswers
#   result-without-answer  fx emits result none with no hook answer         NoResultWithoutAnswer
#   stopped-answer         a stopped hook gets an answer                    StoppedHookHasNoAnswer
#   stale-trust            fx starts a version other than the one it
#                          checked, with the right result by wrong steps   TrustBeforeStart
#   no-trust               a hook starts with no trust step                 TrustBeforeStart
#   work-after-cancel      work runs after the cancel                       NoWorkAfterCancel
#   leftover-child         a leftover child is alive when the run ends,
#                          with the right result by wrong steps             NoProcessLeft
#   no-concurrency-limit   a third hook starts past the limit               ConcurrencyBound
#   notification-acts      Notification emits a result and an act           NotificationNoResultOrAct
#   no-timeout             a hung hook never times out; the run never ends  temporal
#
# hook-turn.cfg is the v2 turn design and must pass. hook-turn-deep.cfg has a
# longer turn (MaxSteps = 7, MaxCalls = 3) and must pass too. Each
# hook-turn-mutation-*.cfg plants one defect:
#
#   no-stop-cap            the Stop cap is not checked at all; the loop goes
#                          past 3 continuations                             StopCapBound
#   stop-check-late        the cap is checked only when the Stop hook answers,
#                          so its fourth start happens                        StopStartsBelowCap
#   deny-ignored           a PreToolUse deny goes to the gate and the tool
#                          can run                                           NoDeniedRun
#   fail-does-not-block    a failed hook with if_broken block goes to the
#                          gate and the tool can run                          BrokenHookBlocks
#   fail-allows            a failed PreToolUse hook counts as an allow       ToolRunsWithGrant
#   model-after-cancel     a cancel does not stop the model call             NoWorkAfterCancel
#   run-after-cancel       a tool run does not check the cancel flag         NoWorkAfterCancel
#
# folder-trust.cfg is the per-hook trust design on two symmetric surfaces and
# must pass. Each folder-trust-mutation-*.cfg plants one defect:
#
#   skip-surface   one surface starts hooks with no check                NoRepoHookInUntrustedFolder
#   check-at-load  the check runs only at load, not before each start    TrustCheckBeforeStart
#   approve-now    the check before a start does not compare the snapshot
#                  with the file, so an approval of the new hook starts
#                  the old one                                            TrustCheckBeforeStart
#   changed-passes a hook whose approved hash changed counts as one
#                  that waits, so the action it guards goes ahead        ChangedHookBlocks
#   new-runs       a hook that was never approved starts                  NoNewHookRuns
#   new-blocks     a hook that was never approved blocks its action       NewHookDoesNotBlock
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh hook-turn hook-turn-mutation-fail-allows
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
HookRun hookrun -
HookRun hookrun-new -
HookRun hookrun-notification -
HookRun hookrun-mutation-broken-allows BrokenBlocks
HookRun hookrun-mutation-allow-beats-deny DenyAlwaysBlocks
HookRun hookrun-mutation-changed-allows ChangedBlocks
HookRun hookrun-mutation-act-before-result NoActBeforeResult
HookRun hookrun-mutation-result-before-answer NoResultBeforeAnswers
HookRun hookrun-mutation-result-without-answer NoResultWithoutAnswer
HookRun hookrun-mutation-stopped-answer StoppedHookHasNoAnswer
HookRun hookrun-mutation-stale-trust TrustBeforeStart
HookRun hookrun-mutation-no-trust TrustBeforeStart
HookRun hookrun-mutation-work-after-cancel NoWorkAfterCancel
HookRun hookrun-mutation-leftover-child NoProcessLeft
HookRun hookrun-mutation-no-concurrency-limit ConcurrencyBound
HookRun hookrun-mutation-notification-acts NotificationNoResultOrAct
HookRun hookrun-mutation-no-timeout temporal
HookTurn hook-turn -
HookTurn hook-turn-deep -
HookTurn hook-turn-mutation-no-stop-cap StopCapBound
HookTurn hook-turn-mutation-stop-check-late StopStartsBelowCap
HookTurn hook-turn-mutation-deny-ignored NoDeniedRun
HookTurn hook-turn-mutation-fail-does-not-block BrokenHookBlocks
HookTurn hook-turn-mutation-fail-allows ToolRunsWithGrant
HookTurn hook-turn-mutation-model-after-cancel NoWorkAfterCancel
HookTurn hook-turn-mutation-run-after-cancel NoWorkAfterCancel
FolderTrust folder-trust -
FolderTrust folder-trust-mutation-skip-surface NoRepoHookInUntrustedFolder
FolderTrust folder-trust-mutation-check-at-load TrustCheckBeforeStart
FolderTrust folder-trust-mutation-approve-now TrustCheckBeforeStart
FolderTrust folder-trust-mutation-changed-passes ChangedHookBlocks
FolderTrust folder-trust-mutation-new-runs NoNewHookRuns
FolderTrust folder-trust-mutation-new-blocks NewHookDoesNotBlock
VERDICTS
