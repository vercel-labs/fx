#!/bin/sh
# Model-check one turn with user hooks (HookTurn.tla) and folder trust for
# user hooks (FolderTrust.tla; the code each names in its header) with TLC and
# require each config's expected verdict.
#
# hook-turn.cfg is the design and must pass. hook-turn-deep.cfg is the same
# design with a longer turn (MaxSteps = 7) and must pass too. Each
# hook-turn-mutation-*.cfg plants one defect, and the rule it names must catch
# it:
#
#   no-stop-cap         the Stop cap is not checked before the Stop hook starts  StopCapBound
#   model-after-cancel  a cancel does not stop the model call; the loop calls the model  NoWorkAfterCancel
#   run-after-cancel    a tool run does not check the cancel flag; the call runs  NoWorkAfterCancel
#   fail-allows           a failed PreToolUse hook counts as an allow              ToolRunsWithGrant
#   no-retry-cap          the PermissionDenied cap is not checked before its hook  RetryCapBound
#   sibling-after-stop    continue: false lets a remaining sibling call start      NoSiblingAfterStop
#   cancel-grants         cancelling mid-chain keeps an earlier hook's allow       ToolRunsWithGrant
#   session-stays-marked  cancelling SessionStart leaves the session marked        CancelledSessionStartUnmarked
#
# folder-trust.cfg is the folder trust design on four surfaces (MaxEdits = 1)
# and folder-trust-two-edits.cfg checks two edits per file across two symmetric
# surfaces; both include schema migration, corruption, and disable toggles and
# must pass. Each folder-trust-mutation-*.cfg plants one defect:
#
#   skip-surface   one surface starts hooks with no check            NoRepoHookInUntrustedFolder
#   check-at-load  the check runs only at load, not before each start  NoRepoHookInUntrustedFolder
#   approve-now    the check before a start does not compare the snapshot
#                  with the file, so an approval of the new file starts
#                  the old hook                                       NoHookFromChangedFile
#   changed-passes a hook whose approved file changed counts as one
#                  that waits, so the action it guards goes ahead     ChangedGuardDenies
#   reload-waits   an unreadable trust file during checkBeforeRun
#                  downgrades an active source to waits               ChangedGuardDenies
#   disabled-runs  checkBeforeRun ignores a disabled hook on disk     NoDisabledHookRuns
#   newer-writes   Apply or Untrust overwrites a version > 2 file     NewerTrustReadOnly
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
HookTurn hook-turn -
HookTurn hook-turn-deep -
HookTurn hook-turn-mutation-no-stop-cap StopCapBound
HookTurn hook-turn-mutation-model-after-cancel NoWorkAfterCancel
HookTurn hook-turn-mutation-run-after-cancel NoWorkAfterCancel
HookTurn hook-turn-mutation-fail-allows ToolRunsWithGrant
HookTurn hook-turn-mutation-no-retry-cap RetryCapBound
HookTurn hook-turn-mutation-sibling-after-stop NoSiblingAfterStop
HookTurn hook-turn-mutation-cancel-grants ToolRunsWithGrant
HookTurn hook-turn-mutation-session-stays-marked CancelledSessionStartUnmarked
FolderTrust folder-trust -
FolderTrust folder-trust-two-edits -
FolderTrust folder-trust-mutation-skip-surface NoRepoHookInUntrustedFolder
FolderTrust folder-trust-mutation-check-at-load NoRepoHookInUntrustedFolder
FolderTrust folder-trust-mutation-approve-now NoHookFromChangedFile
FolderTrust folder-trust-mutation-changed-passes ChangedGuardDenies
FolderTrust folder-trust-mutation-reload-waits ChangedGuardDenies
FolderTrust folder-trust-mutation-disabled-runs NoDisabledHookRuns
FolderTrust folder-trust-mutation-newer-writes NewerTrustReadOnly
VERDICTS
