#!/bin/sh
# Model-check TerminalColors, the background a theme sets in the terminal
# (OSC 11 and OSC 111) with the terminal as a second actor, and require each
# config's expected verdict.
#
# design-a-preview.cfg is design A with the /theme list's preview, which
# shows a theme on screen before a choice, bounded to one terminal flip.
#
# design-a.cfg, the code, and design-b.cfg must pass, each on both terminal
# kinds (the fx app's, and tmux, which derives its color-scheme report from
# the pane's background); they take about 7 and 10 minutes. Each current-*.cfg
# is a naive design that breaks a rule, and each mutant-*.cfg plants one bug in
# design A that its rule must catch; mutant-switch-read-after-frame.cfg leaves
# a switch's read to the loop, as fx did before, so COLORFGBG's guess beats the
# terminal's answer. mutant-preview-keeps-want.cfg ends a /theme preview
# without giving the screen the setting's theme back. witness-echo-after-release.cfg shows a case that stays
# open: tmux's echo of a color fx already gave back, read while a query tmux
# never answers waits. The simulate-*.cfg configs run random
# behaviors of design A with and without faults; SIM_RUNS sets how many
# (default 20000).
#
# ThemeReads.tla is how the theme monitor reads the terminal's mode while a paste or
# the native clear probe can hold fx's input: reads-design.cfg must pass, and each
# reads-mutant-*.cfg plants one bug that its rule must catch;
# reads-mutant-paint-before-read.cfg gives the terminal fx's background while a
# read waits to ask, as the frames of a held switch did, so the read settles on
# the guess, reads-mutant-paint-over-owed-read.cfg gives it while a query is
# out and a second read is owed, so that read asks nothing,
# reads-mutant-bg-in-hold.cfg sets it during a hold once no read keeps it,
# reads-mutant-clear-dirty-with-no-guess.cfg lets an earlier read's deadline in
# a hold drop the read a switch left to the loop, and
# reads-mutant-guess-over-held-read.cfg lets that deadline settle the switch's
# guess before the loop does that read.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<CHECKS
TerminalColors design-a -
TerminalColors design-b -
TerminalColors design-a-preview -
TerminalColors design-a-poll -
TerminalColors current-no-reset GivesBack
TerminalColors current-echo NoOwnEcho
TerminalColors current-program-mode OneMode
TerminalColors mutant-no-exit-reset GivesBack
TerminalColors mutant-no-suspend-reset GivesBack
TerminalColors mutant-no-switch-reset GivesBack
TerminalColors mutant-no-reset-after-ris GivesBack
TerminalColors mutant-echo NoOwnEcho
TerminalColors mutant-tag-at-reply NoOwnEcho
TerminalColors mutant-no-resend Shows
TerminalColors mutant-tmux-reports NoOwnEcho
TerminalColors mutant-echo-waits NoOwnEcho
TerminalColors mutant-no-read-on-release Follows
TerminalColors mutant-switch-read-after-frame GuessLast
TerminalColors mutant-preview-keeps-want WantFollowsShown
TerminalColors mutant-poll-ris-drops-focus FocusRestoredAfterRis
TerminalColors mutant-poll-no-exit-focus-off FocusOffOnExit
TerminalColors mutant-poll-st-reset-ignored GivesBack
TerminalColors witness-echo-after-release NoOwnEcho
TerminalColors simulate-ideal simulate $sim
TerminalColors simulate-nonideal simulate $sim
ThemeReads reads-design -
ThemeReads reads-fallback -
ThemeReads reads-mutant-write-in-hold WritesHeld
ThemeReads reads-mutant-clear-dirty-before-wait NoStaleSettle
ThemeReads reads-mutant-keep-dirty-after-same DirtyHasReason
ThemeReads reads-mutant-drop-held-writes HeldSent
ThemeReads reads-mutant-held-after-read GuessLast
ThemeReads reads-mutant-paint-before-read ReadsTerminal
ThemeReads reads-mutant-paint-over-owed-read ReadsTerminal
ThemeReads reads-mutant-bg-in-hold WritesHeld
ThemeReads reads-mutant-clear-dirty-with-no-guess ReadDone
ThemeReads reads-mutant-guess-over-held-read GuessLast
ThemeReads reads-mutant-da1-before-996 CapabilitiesSound
ThemeReads reads-mutant-timeout-marks-unsupported TimeoutNeverMarksUnsupported
ThemeReads reads-mutant-focus-leaks-on-pin FocusOnlyInFallback
ThemeReads reads-mutant-focus-in-hold WritesHeld
ThemeReads reads-mutant-solicited-drops-bg ReadsTerminal
ThemeReads reads-mutant-two-fences AtMostOneFenceInFlight
CHECKS
