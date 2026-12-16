#!/bin/sh
# Model-check TeamPick, choosing a Vercel team for an fx login, and require
# each config's expected verdict.
#
# design-a (checks every team when the list loads) and design-b (checks the
# picked team, retries passing failures, moves the default off a refused
# team) must pass. design-b-knowable shows the rule design B cannot keep: a
# default row fx had time to check is refused. Each current-*.cfg shows a rule
# the code on main breaks, and each mutant-*.cfg plants a bug in design A that
# its rule must catch; current-fresh and mutant-fresh-save-first save a new
# fx login vercel login before its team check, mutant-fresh-save-unanswered
# saves it when AI Gateway did not answer the check, and
# mutant-fresh-save-on-stop saves it after a Ctrl+C or a hang-up stopped the
# check. design-*-n3 check both designs
# with three teams, without the fresh sign-in (about 2 minutes on 8 CPUs). simulate-* run random behaviors; SIM_RUNS sets how many
# (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 30 -seed 1"
tlc_verdicts "$@" <<EOT
TeamPick design-a -
TeamPick design-a-presser -
TeamPick design-b -
TeamPick design-a-n3 -
TeamPick design-b-n3 -
TeamPick design-b-presser -
TeamPick design-b-knowable KnowableDefaultNotRefused
TeamPick current-default NeverDefaultKnownRefused
TeamPick current-passing PassingNeverRefused
TeamPick current-record RefusalRecorded
TeamPick current-presser DefaultPresserSwitches
TeamPick current-knowable KnowableDefaultNotRefused
TeamPick current-sso SsoPickStartsSignIn
TeamPick current-fresh RefusedTeamNeverReplacesLogin
TeamPick mutant-default-saved NeverDefaultKnownRefused
TeamPick mutant-busy-refuses PassingNeverRefused
TeamPick mutant-no-cap RetriesBounded
TeamPick mutant-no-record RefusalRecorded
TeamPick mutant-yank-cursor UserCursorRespected
TeamPick mutant-commit-refused RefusedNeverCommitted
TeamPick mutant-late-commit NoCommitAfterCancel
TeamPick mutant-sso-link-only SsoPickStartsSignIn
TeamPick mutant-sso-replace-on-fail OldLoginKeptOnFailedSso
TeamPick mutant-sso-no-recheck RefusedNeverCommitted
TeamPick mutant-sso-no-select SsoSuccessSelectsTeam
TeamPick mutant-any401-login TeamLevel401NotLogin
TeamPick mutant-silent-swap SwapLossTold
TeamPick mutant-fresh-save-first RefusedTeamNeverReplacesLogin
TeamPick mutant-fresh-save-unanswered RefusedTeamNeverReplacesLogin
TeamPick mutant-fresh-save-on-stop RefusedTeamNeverReplacesLogin
TeamPick simulate-a simulate $sim
TeamPick simulate-b simulate $sim
EOT
