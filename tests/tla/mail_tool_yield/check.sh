#!/bin/sh
# Model-check MailToolYield (coalesced, non-interrupting shell-tool yield for
# joining `.child` mail across worker_runtime.zig, managed_execution.zig,
# action_executor.zig, and shell.zig) with TLC and require each config's
# expected verdict.
#
# mail-tool-yield.cfg is the design and must pass.
# mail-tool-yield-today.cfg is fx before the change (never arms mail_yield_since).
# Each mail-tool-yield-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   bump-on-burst            2nd mail overwrites mail_yield_since       MailYieldSinceStable
#   interrupt-on-mail        PostMail interrupts generation stream      NoInterruptOnMail
#   skip-mail-grace          MailYieldDue omits mail burst grace        MailYieldRespectsGrace
#   skip-cmd-grace           MailYieldDue omits command start grace     MailYieldRespectsGrace
#   pop-clears-mail-yield    PopUserSteer clears mail_yield_since       NoLostMailYield
#   no-rearm-end-batch       EndBatch skips re-arming at depth 0        NoLostMailYield
#   no-rearm-release-switch  ReleaseSwitch skips re-arming              NoLostMailYield
#   no-arm-start-tool        StartTool skips arming queued mail         NoLostMailYield
#   arm-in-batch             arms while batch_depth > 0                 NoYieldInsideBatch
#   no-clear-on-hold         HoldSwitch leaves mail_yield_since armed   NoMailYieldWhileHeldOrCompactingOrIdle
#   no-clear-on-compact      StartCompaction leaves mail_yield_since    NoMailYieldWhileHeldOrCompactingOrIdle
#   no-clear-on-drain        TakeSteeringBoundary omits clear           NoMailYieldWithoutMail
#   no-clear-on-finish       FinishProcessing omits clear               YieldClearsWhenInactive
#   delay-user-by-mail       UserYieldDue waits for mail burst grace    UserSteerNotDelayedByMailBatch
#   mail-sets-tool-yield     PostMail sets user/parent tool_yield       ToolYieldOnlyForUser
#   tty-reread-on-cancel     CompleteTtyYield re-reads flags on cancel  NoTtyKilledOnYield
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh mail-tool-yield mail-tool-yield-mutation-bump-on-burst
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
MailToolYield mail-tool-yield -
MailToolYield mail-tool-yield-today NoLostMailYield
MailToolYield mail-tool-yield-mutation-bump-on-burst MailYieldSinceStable
MailToolYield mail-tool-yield-mutation-interrupt-on-mail NoInterruptOnMail
MailToolYield mail-tool-yield-mutation-skip-mail-grace MailYieldRespectsGrace
MailToolYield mail-tool-yield-mutation-skip-cmd-grace MailYieldRespectsGrace
MailToolYield mail-tool-yield-mutation-pop-clears-mail-yield NoLostMailYield
MailToolYield mail-tool-yield-mutation-no-rearm-end-batch NoLostMailYield
MailToolYield mail-tool-yield-mutation-no-rearm-release-switch NoLostMailYield
MailToolYield mail-tool-yield-mutation-no-arm-start-tool NoLostMailYield
MailToolYield mail-tool-yield-mutation-arm-in-batch NoYieldInsideBatch
MailToolYield mail-tool-yield-mutation-no-clear-on-hold NoMailYieldWhileHeldOrCompactingOrIdle
MailToolYield mail-tool-yield-mutation-no-clear-on-compact NoMailYieldWhileHeldOrCompactingOrIdle
MailToolYield mail-tool-yield-mutation-no-clear-on-drain NoMailYieldWithoutMail
MailToolYield mail-tool-yield-mutation-no-clear-on-finish YieldClearsWhenInactive
MailToolYield mail-tool-yield-mutation-delay-user-by-mail UserSteerNotDelayedByMailBatch
MailToolYield mail-tool-yield-mutation-mail-sets-tool-yield ToolYieldOnlyForUser
MailToolYield mail-tool-yield-mutation-tty-reread-on-cancel NoTtyKilledOnYield
VERDICTS
