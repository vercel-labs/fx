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
# TalkerConnection.tla models the endpoint, account, model, and effort of a
# request on a Codex or Grok connection. connection-design.cfg and
# connection-design-two.cfg are the design, each ask carrying the connection
# active when it starts, and must pass. connection-current-held.cfg is the
# code before it, whose attempts kept the connection they were created with,
# and connection-design-a.cfg recreates the attempts on every change; each
# breaks the rule it names. Each connection-mutant-*.cfg plants one defect:
#
#   gateway-route         the request goes to AI Gateway         OnConnection
#   foreign-entry         the route reads the other provider's
#                         fast_talker entry                      ModelRule
#   inherits-main-effort  an unset effort sends the main
#                         agent's                                DefaultEffortRule
#   unlisted-effort       a named level the model does not list
#                         is sent                                EffortListed
#   unlisted-sends        a model the account's catalog does
#                         not list is sent                       UnlistedSendsNothing
#   chained               the request continues an earlier
#                         response                               Fresh
#   timeout-unavailable   a deadline reports unavailable         TimeoutReported
#   cancel-reports        a cancelled attempt still reports      CancelledSilent
#   cancel-stops-main     a cancel cuts the main stream          MainUnaffected
#
# bun tests/tla/drivers/talker/driver.ts walks the real attempts and live
# steering along the design's state graph, and
# bun tests/tla/drivers/talker/connection.ts walks the real routes and
# attempts on the Codex and Grok serializers along TalkerConnection.tla.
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
TalkerConnection connection-design -
TalkerConnection connection-design-two -
TalkerConnection connection-current-held AccountAtStart
TalkerConnection connection-design-a ChangeKeepsAttempts
TalkerConnection connection-mutant-gateway-route OnConnection
TalkerConnection connection-mutant-foreign-entry ModelRule
TalkerConnection connection-mutant-inherits-main-effort DefaultEffortRule
TalkerConnection connection-mutant-unlisted-effort EffortListed
TalkerConnection connection-mutant-unlisted-sends UnlistedSendsNothing
TalkerConnection connection-mutant-chained Fresh
TalkerConnection connection-mutant-timeout-unavailable TimeoutReported
TalkerConnection connection-mutant-cancel-reports CancelledSilent
TalkerConnection connection-mutant-cancel-stops-main MainUnaffected
TalkerConnection connection-simulate simulate -simulate num=20000 -depth 30 -seed 1
VERDICTS
