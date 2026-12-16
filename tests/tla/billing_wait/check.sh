#!/bin/sh
# Model-check BillingWait, the requests that wait on a billing refusal (out of
# credits, a used-up AI Gateway budget, a Codex or Grok plan limit), and
# require each config's expected verdict.
#
# design-a and design-b must pass every rule and Heals. current is fx before
# the design: only the person's answer moves a wait, so Heals breaks. Each
# mutant-*.cfg plants one defect in a design, and the rule named for it must
# catch it. The simulate-*.cfg configs run random behaviors under ideal and
# non-ideal conditions; SIM_RUNS sets how many (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<EOV
BillingWait current temporal
BillingWait design-a -
BillingWait design-b -
BillingWait mutant-signal-any-key OnlyMatching
BillingWait mutant-resend-twice OncePerSignal
BillingWait mutant-cancelled-resend NoCancelledResend
BillingWait mutant-no-interval BoundedRate
BillingWait mutant-answer-after-done NoAnswerToEnded
BillingWait mutant-account-switch SameAccount
BillingWait mutant-retell-own-try ParentToldOnce
BillingWait mutant-signal-storm SignalTriesBounded
BillingWait simulate-ideal simulate $sim
BillingWait simulate-nonideal simulate $sim
EOV
