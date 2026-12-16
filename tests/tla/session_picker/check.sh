#!/bin/sh
# Model-check SessionOpen.tla, opening a saved session from the session
# picker (`fx -r`, `/resume`): SessionPickerOpen in
# src/core/session/session_persistence.zig and its steps in
# src/core/app/app_session_runtime.zig. Each config must meet its verdict.
#
# design-b.cfg is the design and must pass, with its liveness rules.
# design-b-busy-launch.cfg is the design with the launch on a session of
# this folder that another fx holds (`fx -c`), whose busy row "f" forks.
# current.cfg is fx before: Enter opens, decodes, replays, finalizes, and
# installs on the UI thread, which breaks UiNeverSlow. design-a.cfg runs the
# replay on the worker too, where it reads app state the UI thread changes
# (NoWorkerReadsAppState). In design-b a session that last worked in another
# folder that still exists, and that no other fx has open, asks first: "n"
# opens it here and moves it, "y" restarts fx in that folder or, while other
# agents are busy, marks the question refused and keeps it, and Esc or an
# arrow key drops the question. A launch that names such a session
# (`fx --resume <id>`) opens its row once a listing shows it, which asks, and
# opens it here only when no listing can. Each mutant-*.cfg plants one bug in
# design-b:
#
#   install-after-cancel    a finished open installs after Esc     NoHalfOpen
#   second-enter            Enter while opening starts another     OneOpen
#   esc-frees-worker-result Esc frees what the worker still holds  NoUseAfterFree
#   drop-keeps-lock         a dropped result is not closed         LocksOwned
#   pending-starts-early    a queued open takes the worker slot an
#                           abandoned open still runs in, so that
#                           open's result loses its owner          NoUseAfterFree
#   notice-to-shell         a conversion's notice goes to the
#                           store's hook, into the open transcript OldKeptUntilInstall
#   theme-during-finalize   a theme change lands while the worker
#                           finalizes, which reads the theme       NoWorkerReadsAppState
#   shell-freed-before-join teardown frees the screen before the
#                           worker ends                            ShellOutlivesWorker
#   failure-on-selection    a failed open marks whatever row is
#                           selected                               FailureOnItsRow
#   hold-until-polled       an abandoned open holds the theme until
#                           a poll frees it, which never comes on a
#                           hidden instance                        ThemeNotWedged (temporal)
#   switch-keeps-picker     Ctrl+X shows another instance and
#                           leaves the picker's open running, so
#                           the hidden instance holds the theme    ThemeNotWedged (temporal)
#   card-keeps-picker       a subagent's wait card, lent over the
#                           picker, shows that subagent and leaves
#                           the picker's open running              ThemeNotWedged (temporal)
#   footer-keeps-open       a picker that takes the footer, such
#                           as a sign-in fx opens, closes this one
#                           and leaves its open running            OpenNeedsPicker
#   refuse-after-teardown   the install's checks, such as the
#                           model of a session that saved none,
#                           refuse after the old session closed    OldKeptUntilInstall
#   check-after-open        the read opens the session here, which
#                           moves it, and asks about its folder
#                           after                                  NoMoveBeforeAnswer
#   restart-over-work       "y" restarts fx while another instance
#                           is open or a turn runs                 NoRestartOverWork
#   ask-keeps-lock          the read takes the session's lock and
#                           keeps it while the question shows      AskHoldsNothing
#   ask-while-held          the read skips the busy check and asks
#                           about a session another fx holds       AskOnlyWhenFree
#   launch-skips-question   a launch that names a session of
#                           another folder opens it here though a
#                           listing shows its row                  LaunchAsksWhenShown
#   fork-takes-source-lock  the fork's read takes the lock of the
#                           session it copies, which another fx
#                           holds                                  NoLockOnHeld
#   fork-skips-question     the fork of a session of another
#                           folder opens here without asking       NoMoveBeforeAnswer
#   handoff-drops-hold      a closed instance hands its running
#                           finalize off, and the theme hold no
#                           longer sees it                         NoWorkerReadsAppState
#   release-under-worker    the exit frees the themes the session
#                           kept while a finalize it left past the
#                           handover still reads them              NoWorkerReadsAppState
#
# current.cfg, design-a.cfg, and each mutant check only TypeOK and the rule
# they must break, so the verdict does not depend on which TLC worker finds a
# violation first.
#
# The simulate-*.cfg configs run random behaviors without and with failed
# opens; SIM_RUNS sets how many (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF2
SessionOpen design-b -
SessionOpen design-b-busy-launch -
SessionOpen current UiNeverSlow
SessionOpen design-a NoWorkerReadsAppState
SessionOpen mutant-install-after-cancel NoHalfOpen
SessionOpen mutant-second-enter OneOpen
SessionOpen mutant-esc-frees-worker-result NoUseAfterFree
SessionOpen mutant-drop-keeps-lock LocksOwned
SessionOpen mutant-pending-starts-early NoUseAfterFree
SessionOpen mutant-notice-to-shell OldKeptUntilInstall
SessionOpen mutant-theme-during-finalize NoWorkerReadsAppState
SessionOpen mutant-shell-freed-before-join ShellOutlivesWorker
SessionOpen mutant-failure-on-selection FailureOnItsRow
SessionOpen mutant-hold-until-polled temporal
SessionOpen mutant-switch-keeps-picker temporal
SessionOpen mutant-card-keeps-picker temporal
SessionOpen mutant-footer-keeps-open OpenNeedsPicker
SessionOpen mutant-refuse-after-teardown OldKeptUntilInstall
SessionOpen mutant-check-after-open NoMoveBeforeAnswer
SessionOpen mutant-restart-over-work NoRestartOverWork
SessionOpen mutant-ask-keeps-lock AskHoldsNothing
SessionOpen mutant-ask-while-held AskOnlyWhenFree
SessionOpen mutant-launch-skips-question LaunchAsksWhenShown
SessionOpen mutant-fork-takes-source-lock NoLockOnHeld
SessionOpen mutant-fork-skips-question NoMoveBeforeAnswer
SessionOpen mutant-handoff-drops-hold NoWorkerReadsAppState
SessionOpen mutant-release-under-worker NoWorkerReadsAppState
SessionOpen simulate-ideal simulate $sim
SessionOpen simulate-nonideal simulate $sim
EOF2
