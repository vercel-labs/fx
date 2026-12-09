#!/bin/sh
# Model-check the copy consent of one shell call through the built-in provider
# with TLC, and require each config's expected verdict.
#
# The design configs must pass: a repository the profile's `copy` key covers
# runs with no question, in any channel; a repository it does not cover gets one
# question where a person can answer, and a refusal where nobody can. A witness
# must be violated, which shows its path can happen. Each planted mutant must
# break the rule it names.
#
#   copy-before-consent  a copy before the yes                   NoCopyWithoutConsent
#   repo-file-grants     a file in the repository grants the copy NoCopyWithoutConsent
#   ask-despite-config   a covered repository is asked about      NoQuestionWhenCovered
#   headless-refused     a covered headless run is refused        CoveredNeverRefused
#   other-yes-counts     a yes from anyone but the person counts  PersonOnlyYes
#
# ProviderRun.tla is the model of the built-in provider. Its consent part is
# what this folder checks; the run lock and copy parts are checked by the other
# configs of the same model.
#
# Needs Java 11+ and tla2tools.jar, as ../../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh provider-run-config-covers provider-run-mutant-repo-file-grants
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=tests/tla/lib/tlc.sh
. ../../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
ProviderRun provider-run-design-a -
ProviderRun provider-run-design-a-two-agents-yes-config -
ProviderRun provider-run-config-covers -
ProviderRun provider-run-headless-covered -
ProviderRun provider-run-sub-agent-covered -
ProviderRun provider-run-headless -
ProviderRun provider-run-sub-agent -
ProviderRun provider-run-witness-headless-runs NoRunWithoutQuestionHeadless
ProviderRun provider-run-current-asks-despite-config NoQuestionWhenCovered
ProviderRun provider-run-current-headless-needs-record CoveredNeverRefused
ProviderRun provider-run-mutant-copy-before-consent NoCopyWithoutConsent
ProviderRun provider-run-mutant-repo-file-grants NoCopyWithoutConsent
ProviderRun provider-run-mutant-other-yes-counts PersonOnlyYes
VERDICTS
