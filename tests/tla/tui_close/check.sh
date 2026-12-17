#!/bin/sh
# Model-check how the interactive TUI ends on an outside SIGINT, SIGTERM, or
# SIGHUP, and on its own exit (TuiClose.tla, HangupClose.tla), and require
# each config's expected verdict.
#
# current-*.cfg is today's code: each must break the one rule named.
# design-a.cfg, design-b.cfg, and design-c.cfg are the designs: each must pass
# every rule it lists. design-c is the one bounded exit (HangupClose.tla's
# hangup-design-c for an idle hang-up). current-unbounded-join is design a
# on the clock: the key exit before design c.
# mutant-*.cfg plants one defect in a design: the rule it names must catch it.
# limit-*.cfg and hangup-limit-*.cfg are known limits: the rule named breaks.
# simulate-*.cfg run random behaviors in ideal and non-ideal conditions;
# SIM_RUNS sets how many (default 20000).
# relaunch-*.cfg (TuiRelaunch.tla) check the upgrade or folder relaunch at the exit:
# relaunch-current-cut is today's cut, which never execs; relaunch-design-a
# passes; the two witnesses must be violated; each mutant names its rule.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOF
TuiClose current-tty TtyRestored
TuiClose current-int-save CloseSavesRequest
TuiClose design-a -
TuiClose design-b -
TuiClose mutant-a-no-tty TtyRestored
TuiClose mutant-a-early-uninstall TtyRestored
TuiClose mutant-a-minimal-handler CloseSavesRequest
TuiClose mutant-a-int-uninstall ShutdownNotCut
TuiClose mutant-a-no-once OneCloser
TuiClose mutant-b-cancel CloseSavesRequest
TuiClose mutant-b-no-guard ShutdownNotCut
TuiClose mutant-b-no-tty TtyRestored
TuiClose simulate-ideal simulate $sim
TuiClose simulate-nonideal simulate $sim
TuiClose simulate-ideal-b simulate $sim
TuiClose simulate-nonideal-b simulate $sim
TuiClose design-c -
TuiClose current-unbounded-join ExitWithinBudget
TuiClose mutant-c-no-deadline ExitWithinBudget
TuiClose mutant-c-cut-skips-save SessionResumable
TuiClose mutant-c-two-enders OneCloser
TuiClose mutant-c-main-gives-up SessionResumable
TuiClose mutant-c-late-signal-ends ChildrenStopped
TuiClose mutant-c-begin-before-words LastWords
TuiClose mutant-c-main-only-intent LastWords
TuiClose mutant-c-close-during-exit OneCloser
TuiClose mutant-c-finish-claims-first ChildrenStopped
TuiClose mutant-c-line-after-words LineClean
TuiClose mutant-c-end-keeps-line LineClean
TuiClose limit-c-no-closer ExitWithinBudget
HangupClose hangup-current RunningResumes
HangupClose hangup-design-a -
HangupClose hangup-design-b IdleCloseIsGraceful
HangupClose hangup-mutant-close-skips-children RunningResumes
HangupClose hangup-limit-finished FinishedCommitted
HangupClose hangup-design-c -
HangupClose hangup-mutant-c-no-deadline ExitWithinBudget
HangupClose hangup-mutant-c-begin-before-words LastWords
HangupClose hangup-mutant-c-close-during-exit OneCloser
HangupClose hangup-simulate simulate $sim
TuiRelaunch relaunch-design-a -
TuiRelaunch relaunch-current-cut RelaunchOnce
TuiRelaunch relaunch-witness-cut CutNeverExecs
TuiRelaunch relaunch-witness-cut-fail CutNeverFails
TuiRelaunch relaunch-mutant-exec-before-restore ExecAfterTeardown
TuiRelaunch relaunch-mutant-cut-exec-before-save ExecAfterTeardown
TuiRelaunch relaunch-mutant-signal-relaunches SignalNoRelaunch
TuiRelaunch relaunch-mutant-cancel-relaunches ExecOnlyCommitted
TuiRelaunch relaunch-mutant-exec-fail-two-lines ResumeOnce
TuiRelaunch relaunch-mutant-double-exec ExecOnce
EOF
