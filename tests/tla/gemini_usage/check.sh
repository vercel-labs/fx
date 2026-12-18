#!/bin/sh
# Model-check what fx records and shows for Google Gemini usage (the usage
# reducer in src/gateway/gemini_interactions_protocol.zig, `Ledger.record`
# in src/core/session_usage/session_usage.zig, `tierEvidence` in
# src/gateway/gemini_errors.zig, `recordKeyTier` in
# src/gateway/google_gemini.zig, src/core/auth/gemini_key_tier.zig, and
# `SignIns.connections` in src/core/app/usage_host.zig) with TLC and require
# each config's expected verdict.
#
# design-a.cfg is the design and must pass, with experimental.provider_usage
# on, and design-a-off.cfg with it off: a Gemini API key's request keeps its
# tokens and never a cost (KeyNeverPriced); a Google AI Ultra plan's request
# never keeps an amount (PlanNeverPriced); every token Google reported is
# recorded (TokensKept); a saved price never changes (NoReprice); the
# free-tier label shows only what Google's last 429 said about the key in use
# (LabelFromGoogle), only with the experiment on (LabelNeedsExperiment), and
# whenever this run's newest such 429 said free tier for that key
# (LabelUsed).
#
# design-b.cfg is the other design, a mark saved on the session's Google key
# row: the row holds every key's requests, so another key shows the label and
# LabelFromGoogle catches it.
#
# current-no-label.cfg is today's code, which marks no key; LabelUsed catches
# it.
#
# Each mutant-*.cfg plants one defect, and the rule it names must catch it:
#
#   key-estimate       a key request gets an estimated cost           KeyNeverPriced
#   no-plan-guard      a plan request keeps an amount                 PlanNeverPriced
#   skip-unpriced      a request with no price loses its tokens       TokensKept
#   reprice-on-resume  a resume prices saved key requests             NoReprice
#   any-429            a 429 without a FreeTier quota marks the key   LabelFromGoogle
#   unkeyed            the mark is not tied to the key                LabelFromGoogle
#   stale-paid         a paid quota's 429 leaves the free mark        LabelFromGoogle
#   no-gate            the mark is noted with the experiment off      LabelNeedsExperiment
#
# simulate-ideal and simulate-nonideal run random walks with up to three keys
# and six requests.
#
# tests/tla/drivers/gemini_usage/walk.ts walks the real reducer, session
# record, 429 reading, and `/usage` mapping along the model's state graph;
# run it with --self-check after this script.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh design-a mutant-unkeyed
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"

tlc_verdicts "$@" <<VERDICTS
GeminiUsage design-a -
GeminiUsage design-a-off -
GeminiUsage design-b LabelFromGoogle
GeminiUsage current-no-label LabelUsed
GeminiUsage mutant-key-estimate KeyNeverPriced
GeminiUsage mutant-no-plan-guard PlanNeverPriced
GeminiUsage mutant-skip-unpriced TokensKept
GeminiUsage mutant-reprice-on-resume NoReprice
GeminiUsage mutant-any-429 LabelFromGoogle
GeminiUsage mutant-unkeyed LabelFromGoogle
GeminiUsage mutant-stale-paid LabelFromGoogle
GeminiUsage mutant-no-gate LabelNeedsExperiment
GeminiUsage simulate-ideal simulate $sim
GeminiUsage simulate-nonideal simulate $sim
VERDICTS
