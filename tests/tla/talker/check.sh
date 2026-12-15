#!/bin/sh
# Model-check the Fast Talker requests of live steering v2 (src/core/talker/)
# with TLC, and require each config's expected verdict.
#
# design.cfg and design-deep.cfg are the design and must pass. Each
# mutant-*.cfg plants one defect, and the rule it names must catch it:
#
#   one-lane            a request waits until no other one runs  Independent
#   unbounded           attempts start past the bound while
#                       cancelled ones still run                 TalkerBounded
#   double-report       a timed-out attempt reports again when
#                       its transport returns                    OneReport
#   cancel-ignored      a cancelled attempt still reports        CancelledSilent
#   malformed-dropped   a reply that is no valid JSON gets no
#                       outcome                                  ReportDecides
#   newest-facts        a reply names the newest facts, not its
#                       consult's, and live steering refuses it  ReportDecides
#   token-pass-model    a Token Pass session sends the reviewer's
#                       model                                    RequestKept
#   extra-tool          the request offers the reviewer's tool   RequestKept
#   drops-strict        the request drops strict routing         RequestKept
#   fallback-sends      a route with no usable model sends       FallbackSendsNothing
#   any-tool-clarifies  a call of any tool asks the person       OnlyAskClarifies
#   malformed-no-usage  a malformed reply's usage is lost        UsageOnce
#
# simulate-ideal.cfg and simulate-nonideal.cfg check 20,000 random behaviors
# of up to 40 steps past the exhaustive bounds, without and with faults.
#
# bun tests/tla/drivers/talker/driver.ts walks the real attempts and live
# steering along the design's state graph.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design mutant-one-lane
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
TalkerAttempts design -
TalkerAttempts design-deep -
TalkerAttempts mutant-one-lane Independent
TalkerAttempts mutant-unbounded TalkerBounded
TalkerAttempts mutant-double-report OneReport
TalkerAttempts mutant-cancel-ignored CancelledSilent
TalkerAttempts mutant-malformed-dropped ReportDecides
TalkerAttempts mutant-newest-facts ReportDecides
TalkerAttempts mutant-token-pass-model RequestKept
TalkerAttempts mutant-extra-tool RequestKept
TalkerAttempts mutant-drops-strict RequestKept
TalkerAttempts mutant-fallback-sends FallbackSendsNothing
TalkerAttempts mutant-any-tool-clarifies OnlyAskClarifies
TalkerAttempts mutant-malformed-no-usage UsageOnce
TalkerAttempts simulate-ideal simulate -simulate num=20000 -depth 40 -seed 1
TalkerAttempts simulate-nonideal simulate -simulate num=20000 -depth 40 -seed 1
VERDICTS
