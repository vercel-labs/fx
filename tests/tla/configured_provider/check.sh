#!/bin/sh
# Model-check custom model connections (src/core/config/configured_provider.zig
# and the adapters in src/gateway/) with TLC and require each config's expected
# verdict.
#
# ConfiguredRequest.tla: which effort level and request fields reach the wire,
# the level an effort the model does not offer runs at, with no notice on any
# request, and the note after a
# reply that ran out of output tokens. configured-request.cfg,
# configured-request-deep.cfg, and configured-request-off-ladder.cfg, whose
# level name fx cannot place, are the design and must pass.
# configured-request-today.cfg is fx before the change, where a level a custom
# model declares was never sent (ConfiguredEffortSent). Each
# configured-request-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   owned-key            a fragment replaces a field fx owns          OwnedKeysKeepFxValue
#   undeclared-effort    a level the model does not declare is sent   EffortOnlyWhenDeclared
#   request-beats-level  the model's own field wins over the level's  LevelBeatsRequest
#   drop-undeclared      an undeclared effort is sent as no level     EffortFitsTheWish
#   notice-per-send      every request prints an effort notice        NoEffortNotice
#   wrong-limit-field    the limit always travels as max_tokens       LimitInConfiguredField
#   no-cap               a third cut reply in a row gets a note       AtMostTwoNotesInARow
#   resend-again         a request already at low is lowered again    NeverLowTwiceInARow
#
# ConfiguredCatalog.tla: the model list, with the server's own list fetched
# only when the connection's settings ask for it. configured-catalog.cfg is the
# design. configured-catalog-today.cfg is fx before the change, which never
# asked the server (FetchOnAsks).
#
#   probe-when-off      a connection that did not ask is probed         NoRequestWhenOff
#   wrong-token         a token goes to another connection              TokenStaysWithItsConnection
#   stale-reply         a reply for a connection the person left lands  ShownBelongsToSelected
#   drop-declared       the server's list replaces the declared models  DeclaredAlwaysShown
#   failure-keeps-list  a failed refresh keeps the server's old list  FallbackIsDeclared
#   silent-failure      a failure shows no line                         FailureSaysSo
#   no-deadline         a request waits forever on a silent server      RequestSettles
#
# ConfiguredDeadlines.tla: how long one request waits to connect, for the first
# response, and for the next bytes. configured-deadlines.cfg is the design.
# The two today configs are fx before the change: its built-in bounds wait too
# long for a connection that asked for less (NeverPastConfigured), and give up
# on a local model that needs longer (NeverBeforeConfigured).
#
#   early                        a wait ends one tick early            NeverBeforeConfigured
#   stall-counts-whole-response  the stall bound times the whole reply NeverBeforeConfigured
#   no-stall-bound               a silent response is never given up   NeverPastConfigured
#   unnamed-failure              a timeout does not say which wait     FailureNamesItsWait
#
# ConfiguredResume.tla: resuming a session whose connection the person edited.
# configured-resume.cfg is the design. configured-resume-today.cfg is fx before
# the change, which reported a changed binding as a credential that was
# temporarily unavailable (ChangedBindingSaysSo).
#
#   sends   a changed binding sends the history to the new one   HistoryStaysOnItsBinding
#   strict  an edit outside the binding refuses the resume      UnchangedBindingResumes
#
# ConfiguredAuth.tla: the `command` auth type (`src/core/auth/command_token.zig`,
# `command_auth.zig`, `command_helper.zig`, and
# `src/gateway/configured_transport.zig`), where a helper program prints a
# connection's token. configured-auth-design-a.cfg
# runs the helper for every request; configured-auth-design-b.cfg and its
# deep variant keep one token per connection and run at most one helper per
# connection. Both must pass. The deep variant runs three token generations
# with Exits = FALSE: shutdown is checked by design-b and the shutdown
# mutants; turning it on in the deep variant makes TLC generate 1.7 times the
# states (33.6 million against 20.1 million) and take 1.6 times as long. The two today configs are fx before the change:
# the token comes from an environment variable (TokenFromHelper), and the
# first 401 ends the request (RejectedOnlyAfterRefresh). The simulate configs
# are random runs of design b with and without bad events.
#
#   no-single-flight  two helper runs at once for one connection    OneRunPerConnection
#   refresh-loop      a 401 runs the helper again and again         RefreshCapped
#   resend-same       a 401 resends the refused token               ResendHasNewToken
#   send-expired      a token fx knows has expired is sent          NoExpiredTokenSent
#   no-deadline       a helper that hangs is never stopped          RequestSettles
#   orphan-helper     a cancel leaves the helper running            NoOrphanRun
#   shared-cache      a request sends another connection's token    TokenStaysWithItsConnection
#   silent-failure    a failed request does not say why             FailureSaysSo
#   rejoin-no-run     a woken request whose token is gone waits      WaitingHasRun
#                     with no run to answer it
#   collect-expired   a woken request takes a token marked expired   NoExpiredTokenSent
#   today-shutdown    a token request after shutdown starts a run   NoRunAfterShutdown
#   shutdown-keeps-run  shutdown leaves a run going                 NoRunAfterShutdown
#   commit-no-recheck a request that awaited a task starts a run    NoRunAfterShutdown
#                     after shutdown (no closing check on re-lock)
#   shutdown-no-wait  shutdown returns while a stopped task or an   ShutdownWaits
#                     await is still going
#   today-await       fx before the fix: commit-no-recheck and      NoRunAfterShutdown
#                     shutdown-no-wait together
#
# configured-auth-today-waiter is fx before the fix: a request a run woke fails
# with "lost" when another request's 401 dropped the token first (NoLostDelivery).
#
# tests/tla/drivers/configured_provider/driver.ts runs the built fx along
# these models.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh configured-request configured-catalog-mutation-stale-reply
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ConfiguredRequest configured-request -
ConfiguredRequest configured-request-deep -
ConfiguredRequest configured-request-off-ladder -
ConfiguredRequest configured-request-today ConfiguredEffortSent
ConfiguredRequest configured-request-mutation-owned-key OwnedKeysKeepFxValue
ConfiguredRequest configured-request-mutation-undeclared-effort EffortOnlyWhenDeclared
ConfiguredRequest configured-request-mutation-request-beats-level LevelBeatsRequest
ConfiguredRequest configured-request-mutation-drop-undeclared EffortFitsTheWish
ConfiguredRequest configured-request-mutation-notice-per-send NoEffortNotice
ConfiguredRequest configured-request-mutation-wrong-limit-field LimitInConfiguredField
ConfiguredRequest configured-request-mutation-no-cap AtMostTwoNotesInARow
ConfiguredRequest configured-request-mutation-resend-again NeverLowTwiceInARow

ConfiguredCatalog configured-catalog -
ConfiguredCatalog configured-catalog-today FetchOnAsks
ConfiguredCatalog configured-catalog-mutation-probe-when-off NoRequestWhenOff
ConfiguredCatalog configured-catalog-mutation-wrong-token TokenStaysWithItsConnection
ConfiguredCatalog configured-catalog-mutation-stale-reply ShownBelongsToSelected
ConfiguredCatalog configured-catalog-mutation-drop-declared DeclaredAlwaysShown
ConfiguredCatalog configured-catalog-mutation-failure-keeps-list FallbackIsDeclared
ConfiguredCatalog configured-catalog-mutation-silent-failure FailureSaysSo
ConfiguredCatalog configured-catalog-mutation-no-deadline temporal

ConfiguredDeadlines configured-deadlines -
ConfiguredDeadlines configured-deadlines-today NeverPastConfigured
ConfiguredDeadlines configured-deadlines-today-slow-server NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-early NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-stall-counts-whole-response NeverBeforeConfigured
ConfiguredDeadlines configured-deadlines-mutation-no-stall-bound NeverPastConfigured
ConfiguredDeadlines configured-deadlines-mutation-unnamed-failure FailureNamesItsWait

ConfiguredResume configured-resume -
ConfiguredResume configured-resume-today ChangedBindingSaysSo
ConfiguredResume configured-resume-mutation-sends HistoryStaysOnItsBinding
ConfiguredResume configured-resume-mutation-strict UnchangedBindingResumes

ConfiguredAuth configured-auth-design-a -
ConfiguredAuth configured-auth-design-b -
ConfiguredAuth configured-auth-design-b-deep -
ConfiguredAuth configured-auth-today TokenFromHelper
ConfiguredAuth configured-auth-today-revoked RejectedOnlyAfterRefresh
ConfiguredAuth configured-auth-today-waiter NoLostDelivery
ConfiguredAuth configured-auth-today-collect-expired NoExpiredTokenSent
ConfiguredAuth configured-auth-today-shutdown NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-shutdown-keeps-run NoRunAfterShutdown
ConfiguredAuth configured-auth-design-b-await -
ConfiguredAuth configured-auth-today-await NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-commit-no-recheck NoRunAfterShutdown
ConfiguredAuth configured-auth-mutation-shutdown-no-wait ShutdownWaits
ConfiguredAuth configured-auth-mutation-no-single-flight OneRunPerConnection
ConfiguredAuth configured-auth-mutation-refresh-loop RefreshCapped
ConfiguredAuth configured-auth-mutation-resend-same ResendHasNewToken
ConfiguredAuth configured-auth-mutation-send-expired NoExpiredTokenSent
ConfiguredAuth configured-auth-mutation-no-deadline temporal
ConfiguredAuth configured-auth-mutation-orphan-helper NoOrphanRun
ConfiguredAuth configured-auth-mutation-shared-cache TokenStaysWithItsConnection
ConfiguredAuth configured-auth-mutation-silent-failure FailureSaysSo
ConfiguredAuth configured-auth-mutation-rejoin-no-run WaitingHasRun
ConfiguredAuth configured-auth-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ConfiguredAuth configured-auth-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
BearerFile bearer-current-file Supported
BearerFile bearer-design-a -
BearerFile bearer-design-b -
BearerFile bearer-mutant-same Changed
BearerFile bearer-stale Fresh
BearerFile bearer-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
BearerFile bearer-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
VERDICTS
