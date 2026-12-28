#!/bin/sh
# Model-check automatic permission review wait and trust invariants with TLC,
# and require each config's expected verdict.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh review-wait-v4 auto-review-v4-trust
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ReviewWait review-wait-v4 -
ReviewWait review-wait-v4-mutant-prompts-unavail V4NeverAsksOnAutoReview
ReviewWait review-wait-v4-mutant-prompts-control V4ControlFileAlwaysHeld
ReviewWait review-wait-v4-mutant-runs-timeout V4RunsOnlyApproved
ReviewWait review-wait-v4-mutant-retry-permanent V4NoRetryAfterPermanent
AutoReviewV4Trust auto-review-v4-trust -
AutoReviewV4Trust mutant-dirty-exec-direct DirtyExecNeverSkipsReview
AutoReviewV4Trust mutant-trust-unsafe-fallback TrustFileUnsafeNeverTrusts
VERDICTS
