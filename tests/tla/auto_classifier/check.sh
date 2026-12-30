#!/bin/sh
# Model-check what an automatic permission review sends to its provider
# (src/core/permissions/auto_classifier.zig Reviewer.review and the reviewer
# edges in src/gateway/chat_completions.zig, responses_permission_reviewer.zig,
# and src/builtins/gateway/permission_reviewer.zig) with TLC, and require each
# config's expected verdict.
#
# review-packet.cfg is the design and must pass: the Chat Completions edge
# sends only the instruction and the user context, never the pending
# assistant call. review-packet-today-*.cfg is fx before it: a DeepSeek
# thinking endpoint that cannot restore the call's omitted reasoning answers
# 400 (ReviewNeverRejected), and one that restores it from the tool-call ID
# hands the main agent's reasoning to the reviewer (NoReasoningToReviewer).
# review-packet-placeholder-if-empty-counts.cfg shows that an empty
# reasoning_content placeholder works only if the endpoint counts "" as passed
# back. Each review-packet-mutation-*.cfg plants one defect, and the rule it
# names must catch it:
#
#   placeholder     an empty reasoning_content the endpoint treats as missing  NoReasoningToReviewer
#   replay          the core forwards the call's real reasoning              NoReasoningToReviewer
#   core-text-only  the core drops the pending call for every provider       SharedPacketsUnchanged
#
# ReviewPacketTrace.tla checks runs of the built fx binary against the model;
# tests/tla/drivers/auto_classifier/driver.ts runs it.
#
# ReviewWait.tla models what fx does when a review cannot reach its reviewer
# (auto_classifier.zig Reviewer.decide, review_retry.zig, and
# tool_admission.zig promptUnavailableReview). review-wait.cfg is the design
# and must pass. review-wait-hold-child.cfg is fx before it, which held a
# subagent's action silently (NoSilentHold), and review-wait-today.cfg is fx
# before both, which held it silently with a person present (NoSilentHold).
# fx before both also gave a held action no second review; that config leaves
# out ReviewsAgain, so it breaks one rule and its verdict does not depend on
# which TLC worker finds a violation first. review-wait.cfg and
# review-wait-mutation-no-review-again.cfg check ReviewsAgain.
# Each review-wait-mutation-*.cfg plants one defect:
#
#   retry-permanent    a 401/403 (non-refreshable), 400, or filter retries  NoRetryAfterPermanent
#   retry-refresh      a review refreshes a rejected 401 more than once     RefreshOnce
#   asks-model         fx ask's no one is asked to approve               OnlyPersonOrParentAsked
#   parent-word        the parent's approval runs without its own check  RunsOnlyApproved
#   unbounded          temporary failures retry past the budget          RetriesBounded
#   runs-unavailable   a held action runs without a clear or a person    RunsOnlyApproved
#   no-review-again    the same held action gets no new review           ReviewsAgain
#
# ReviewWaitTrace.tla checks runs of the built fx against it;
# tests/tla/drivers/auto_classifier/review-wait.ts runs them.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh review-packet review-packet-today-reject
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ReviewPacket review-packet -
ReviewPacket review-packet-today-reject ReviewNeverRejected
ReviewPacket review-packet-today-restore NoReasoningToReviewer
ReviewPacket review-packet-placeholder-if-empty-counts -
ReviewPacket review-packet-mutation-placeholder NoReasoningToReviewer
ReviewPacket review-packet-mutation-replay NoReasoningToReviewer
ReviewPacket review-packet-mutation-core-text-only SharedPacketsUnchanged
ReviewWait review-wait -
ReviewWait review-wait-hold-child NoSilentHold
ReviewWait review-wait-today NoSilentHold
ReviewWait review-wait-mutation-retry-permanent NoRetryAfterPermanent
ReviewWait review-wait-mutation-retry-refresh RefreshOnce
ReviewWait review-wait-mutation-asks-model OnlyPersonOrParentAsked
ReviewWait review-wait-mutation-parent-word RunsOnlyApproved
ReviewWait review-wait-mutation-unbounded RetriesBounded
ReviewWait review-wait-mutation-runs-unavailable RunsOnlyApproved
ReviewWait review-wait-mutation-no-review-again ReviewsAgain
ReviewWait review-wait-v4 -
ReviewWait review-wait-v4-mutant-prompts-unavail V4NeverAsksOnAutoReview
ReviewWait review-wait-v4-mutant-prompts-control V4ControlFileNeverAsks
ReviewWait review-wait-v4-mutant-runs-timeout V4RunsOnlyApproved
ReviewWait review-wait-v4-mutant-retry-permanent V4NoRetryAfterPermanent
AutoReviewV4Trust auto-review-v4-trust -
AutoReviewV4Trust mutant-dirty-exec-direct DirtyExecNeverSkipsReview
AutoReviewV4Trust mutant-trust-unsafe-fallback TrustFileUnsafeNeverTrusts
TrustedContext trusted-context-b -
TrustedContext trusted-context-a -
TrustedContext trusted-context-today TrustOnlyUser
TrustedContext trusted-context-today-3382 TrustOnlyUser
TrustedContext trusted-context-a-refresh-blind TrustOnlyUser
TrustedContext trusted-context-b-skip-rule TrustOnlyUser
TrustedContext trusted-context-b-queued-report TrustOnlyUser
TrustedContext trusted-context-b-continued-report TrustOnlyUser
TrustedContext trusted-context-b-trust-none OwnRequestTrusted
TrustedContext trusted-context-b-simulate simulate -simulate num=20000 -depth 30 -seed 1
ResultViewsTrust result-views-trust-current-main NoUnreadTrustedClear
ResultViewsTrust result-views-trust-current-64k NoUnreadTrustedClear
ResultViewsTrust result-views-trust-design -
ResultViewsTrust result-views-trust-mutant-partial-read NoUnreadTrustedClear
ResultViewsTrust result-views-trust-mutant-query-counts NoUnreadTrustedClear
ResultViewsTrust result-views-trust-mutant-model-coupling NoUnreadTrustedClear
ResultViewsTrust result-views-trust-mutant-oversize-clear NoUnreadTrustedClear
ResultViewsTrust result-views-trust-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ResultViewsTrust result-views-trust-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
VERDICTS
