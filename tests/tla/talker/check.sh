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
# TalkerGoogle.tla models the endpoint, sign-in, model, and thinking level
# of a request on a Gemini API key or plan. google-design.cfg and
# google-design-two.cfg are the design, where the route reads the levels
# Google's adapter fixes in code, and must pass. google-current-catalog.cfg
# and google-current-catalog-named.cfg are the route before it, which read
# levels only from the catalog, and google-design-wait.cfg waits for the
# catalog; each breaks the rule it names. Each google-mutant-*.cfg plants one
# defect:
#
#   fixed-minimal         an unset effort sends minimal          NoEffortRefusal
#   inherits-main-effort  an unset effort sends the main
#                         agent's                                LowestAtOnce
#   named-unchecked       a level the model does not take is
#                         sent                                   NoEffortRefusal
#   auto-lowest           auto sends the lowest level            AutoOmits
#   foreign-entry         the route reads the AI Gateway entry   ModelRule
#   gateway-route         the request goes to AI Gateway         OnRoute
#   key-endpoint          a plan request goes to the API key
#                         endpoint                               OnRoute
#   plan-sends-unserved   the plan sends a model it does not
#                         serve                                  PlanServesOnly
#   paused-sends          a plan request goes out while its
#                         allowance is paused                    PausedSendsNothing
#   resend                a failed request is sent again         OneWire
#   refresh               a 401 makes the Talker sign in again   TokensBySignIn
#   clarify-malformed     an ask_user_question call reads as
#                         malformed                              Translated
#   waits                 a steer waits for the catalog          NeverWaits
#
# TalkerCustom.tla models the endpoint, credential, model, and effort fields
# of a request on a custom connection. custom-design.cfg and
# custom-design-two.cfg are the design, where the route reads the levels the
# connection's settings declare and the attempt checks the binding in the
# settings file again before it sends, and must pass. custom-current.cfg and
# custom-current-named.cfg are the route before it, which read levels only
# from the catalog, custom-current-binding.cfg sends on a changed binding,
# and custom-design-wait.cfg waits for the catalog; each breaks the rule it
# names. Each custom-mutant-*.cfg plants one defect:
#
#   first-declared        the default is the first level the
#                         settings name                          UnrankedOmits
#   named-unchecked       a level the model does not declare is
#                         asked for                              NoEffortRefusal
#   inherits-main-effort  an unset effort sends the main
#                         agent's                                LowestAtOnce
#   auto-lowest           auto sends the lowest level            AutoOmits
#   foreign-entry         the route reads the AI Gateway entry   ModelRule
#   other-endpoint        the request goes to AI Gateway         OnBinding
#   drops-header          the request drops the extra headers    CredentialsKept
#   talker-probes         the route asks for the model list      NoDiscoveryWhenOff
#   changed-silent        a changed binding gives no event       RefusalFallsBack
#   resend                a failed request is sent again         OneWire
#   clarify-malformed     an ask_user_question call reads as
#                         malformed                              Translated
#   main-takes-talker     the main request takes the Talker's
#                         effort                                 MainKeepsOwn
#
# bun tests/tla/drivers/talker/driver.ts walks the real attempts and live
# steering along the design's state graph,
# bun tests/tla/drivers/talker/connection.ts walks the real routes and
# attempts on the Codex and Grok serializers along TalkerConnection.tla,
# bun tests/tla/drivers/talker/google.ts walks them on the real Google
# adapter, over loopback HTTP, along TalkerGoogle.tla, and
# bun tests/tla/drivers/talker/custom.ts walks them on a real custom
# connection, over loopback HTTP, along TalkerCustom.tla.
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
TalkerGoogle google-design -
TalkerGoogle google-design-two -
TalkerGoogle google-current-catalog LowestAtOnce
TalkerGoogle google-current-catalog-named NoEffortRefusal
TalkerGoogle google-design-wait NeverWaits
TalkerGoogle google-mutant-fixed-minimal NoEffortRefusal
TalkerGoogle google-mutant-inherits-main-effort LowestAtOnce
TalkerGoogle google-mutant-named-unchecked NoEffortRefusal
TalkerGoogle google-mutant-auto-lowest AutoOmits
TalkerGoogle google-mutant-foreign-entry ModelRule
TalkerGoogle google-mutant-gateway-route OnRoute
TalkerGoogle google-mutant-key-endpoint OnRoute
TalkerGoogle google-mutant-plan-sends-unserved PlanServesOnly
TalkerGoogle google-mutant-paused-sends PausedSendsNothing
TalkerGoogle google-mutant-resend OneWire
TalkerGoogle google-mutant-refresh TokensBySignIn
TalkerGoogle google-mutant-clarify-malformed Translated
TalkerGoogle google-mutant-waits NeverWaits
TalkerGoogle google-simulate simulate -simulate num=20000 -depth 30 -seed 1
TalkerCustom custom-design -
TalkerCustom custom-design-two -
TalkerCustom custom-current LowestAtOnce
TalkerCustom custom-current-named NoEffortRefusal
TalkerCustom custom-current-binding BindingAtSend
TalkerCustom custom-design-wait NeverWaits
TalkerCustom custom-mutant-first-declared UnrankedOmits
TalkerCustom custom-mutant-named-unchecked NoEffortRefusal
TalkerCustom custom-mutant-inherits-main-effort LowestAtOnce
TalkerCustom custom-mutant-auto-lowest AutoOmits
TalkerCustom custom-mutant-foreign-entry ModelRule
TalkerCustom custom-mutant-other-endpoint OnBinding
TalkerCustom custom-mutant-drops-header CredentialsKept
TalkerCustom custom-mutant-talker-probes NoDiscoveryWhenOff
TalkerCustom custom-mutant-changed-silent RefusalFallsBack
TalkerCustom custom-mutant-resend OneWire
TalkerCustom custom-mutant-clarify-malformed Translated
TalkerCustom custom-mutant-main-takes-talker MainKeepsOwn
TalkerCustom custom-simulate simulate -simulate num=20000 -depth 30 -seed 1
VERDICTS
