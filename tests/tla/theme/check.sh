#!/bin/sh
# Model-check TerminalColors, the background a theme sets in the terminal
# (OSC 11 and OSC 111) with the terminal as a second actor, and require each
# config's expected verdict.
#
# design-a.cfg, the code, and design-b.cfg must pass, each on both terminal
# kinds (the fx app's, and tmux, which derives its color-scheme report from
# the pane's background); they take about 5 minutes each. Each current-*.cfg is a
# naive design that breaks a rule, and each mutant-*.cfg plants one bug in
# design A that its rule must catch. The simulate-*.cfg configs run random
# behaviors of design A with and without faults; SIM_RUNS sets how many
# (default 20000).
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
TerminalColors current-no-reset GivesBack
TerminalColors current-echo NoOwnEcho
TerminalColors current-program-mode OneMode
TerminalColors mutant-no-exit-reset GivesBack
TerminalColors mutant-no-suspend-reset GivesBack
TerminalColors mutant-no-switch-reset GivesBack
TerminalColors mutant-echo NoOwnEcho
TerminalColors mutant-tag-at-reply NoOwnEcho
TerminalColors mutant-no-resend Shows
TerminalColors mutant-tmux-reports NoOwnEcho
TerminalColors mutant-no-read-on-release Follows
TerminalColors simulate-ideal simulate $sim
TerminalColors simulate-nonideal simulate $sim
CHECKS
