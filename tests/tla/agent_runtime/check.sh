#!/bin/sh
# Model-check the empty-reply nudge, the malformed tool call feedback, the
# recovery after a reply cut off at its output limit, and the response language
# guard in the agent step loop (src/core/agent/runtime/orchestrator.zig and
# response_language.zig) with TLC and require each config's expected verdict.
#
# EmptyReply.tla is the empty-reply nudge (src/core/agent/runtime/orchestrator.zig).
# empty-reply.cfg and empty-reply-deep.cfg are the design and must pass.
# empty-reply-today.cfg is fx before it, which ended an empty reply that
# stopped for `other` with "Done." (EverySeparateEmptyNudged). Each
# empty-reply-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   no-reset          a nudge flag that survives a step that made progress  EverySeparateEmptyNudged
#   double-nudge      a nudge sent again for the reply to a nudge           NoDoubleNudge
#   ignore-limit      a nudge sent with no step left                        StepsBounded
#   placeholder       a second empty reply ends with "Done."                NoPlaceholder
#   nudge-text        a reply with text that stops for other is nudged      NudgeOnlyAfterEmptyOther
#   nudge-media       an answer of only an image or other media is nudged   NudgeOnlyAfterEmptyOther
#   summarize-first   "Summarize what you just did." sent instead           EverySeparateEmptyNudged
#
# ImitatedTurn.tla is a reply that goes on past its end with the next message
# (src/core/agent/runtime/imitated_turn.zig). imitated-turn.cfg is the design
# and must pass. imitated-turn-today.cfg is fx before it, which ran the calls
# of such a reply. Each imitated-turn-mutation-*.cfg plants one defect, and the
# rule it names must catch it:
#
#   no-cap            a note after every such reply                         EndsAfterThird
#   no-reset          a count that survives a reply with no imitated part   GoesOnByItself
#   run-call          the reply's tool call runs                            ImitatedCallNeverRuns
#   ignore-limit      a note sent with no step left                         StepsBounded
#
# ResponseLanguage.tla is the response language guard
# (src/core/agent/runtime/response_language.zig). response-language.cfg is the
# design and must pass. response-language-today.cfg is the guard before this
# change: a digit before a word, as in "2what", made a clause English, so the
# request was read as English and its reply in another script was dropped
# (RequestedLanguageAccepted). response-language-limit.cfg admits, as an
# assumption (AllowUnmarked), the one case that no text rule can remove, and the
# guard still rejects it (RequestedLanguageAccepted). Each response-language-mutation-*.cfg
# plants one defect, and the property it names must catch it:
#
#   ascii-ignored          rule a is not checked                           RequestedLanguageAccepted
#   marks-ignored          rule b is not checked                           RequestedLanguageAccepted
#   named-ignored          rule c is not checked                           RequestedLanguageAccepted
#   prefix-words           a word that only starts with an authority word  RequestedLanguageAccepted
#   english-reply-ignored  a reply with an English word is read as its script  EnglishReplyKept
#   abstain-all            the guard never expects a script                EnglishGuardKept
#   retry-twice            no cap on corrections                           OneCorrection
#   tools-reject           a reply with tool calls is replaced             CallsKept
#
# EmptyReplyTrace.tla and ResponseLanguageTrace.tla check turns of the built fx
# binary against the models; tests/tla/drivers/agent_runtime/driver.ts and
# tests/tla/drivers/agent_runtime/response_language.ts run them.
#
# malformed-tool-call.cfg and malformed-tool-call-deep.cfg are the design of
# the feedback after a reply that ends with MALFORMED_FUNCTION_CALL and must
# pass. malformed-tool-call-today.cfg is fx before it, which waited and resent
# such a reply as a server failure (EveryStallGetsFeedback). Each
# malformed-tool-call-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   no-cap            a third feedback in one step                          EndsAfterThird
#   backoff           feedback waits the backoff                            FeedbackRightAway
#   tools-off         feedback goes with tools off                          FeedbackKeepsTools
#   no-reset          the malformed count survives a step                   EveryStallGetsFeedback
#   run-call          a malformed reply's call runs                         MalformedNeverRuns
#   reconcile-loop    a malformed reply with tools off is resent            ReconcileMalformedStops
#   search-reconcile  a failed search start turns tools off                 SearchKeepsTools
#
# MalformedToolCallTrace.tla checks turns of the built fx binary against that
# model; tests/tla/drivers/agent_runtime/malformed.ts runs it.
#
# output-limit.cfg and output-limit-deep.cfg are the design of the recovery
# after a reply cut off at its output limit, and must pass.
# output-limit-today.cfg is fx before it, which dropped every call of a reply
# cut while it called tools and ended the turn (NoNeedlessFailure);
# output-limit-today-text.cfg is fx before it too, which ended a turn whose
# reply was cut before any tool call as completed (NoFalseSuccess). Each
# output-limit-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   no-cap        a third note in a row                         EndsAfterThird
#   no-reset      the cut count survives a step that was not cut  EveryCutGetsNote
#   run-cut       a call the cut left unfinished runs           CutCallNeverRuns
#   ignore-limit  a note sent with no step left                 StepsBounded
#   no-raise              the turn keeps the limit that ran out         RaisedAfterCut
#   lower-below-observed  the turn caps below a first cut's output      NeverLowerBelowObserved
#   drop-parts            the answer keeps only the reply that ended it AnswerHasEveryPart
#
# OutputLimitTrace.tla checks turns of the built fx binary against that
# model; tests/tla/drivers/agent_runtime/output_limit.ts runs it.
#
# PendingCancel.tla checks PendingCallScope cancel, settle, and immediate-stop
# conflict outcomes (src/core/agent/runtime/orchestrator.zig).
# pending-cancel-fixed.cfg is the design and must pass. Each
# pending-cancel-bug-*.cfg plants one defect, and the rule it names must catch
# it:
#
#   drop-finished         cancelAndPrepend skips buffered finished slots       EveryStartedHasExactlyOneOutcome
#   drop-tail-cancelled   persistCancelled drops remaining[1..] to pending UI  EveryStartedHasExactlyOneOutcome
#   skip-poll-terminal    cancelAndPrepend skips polling exited_unpolled slots FinishedPreservedAsCompleted
#   conflict-overwrite    resolveConflict(.immediate_stop) overwrites finished FinishedPreservedAsCompleted
#
# pending-cancel-witness-reordered.cfg checks non-vacuity by reaching a cancel
# of [running, finished, running] plus an unstarted call (NoReorderedWitness).
#
# EarlyStart.tla specifies the dev-only early-start design (code not landed yet)
# for tool calls that begin while the model is still streaming. The
# early-start-today-late, early-start-carry-next*, and early-start-simulate-next
# configs must pass (with no CHECK_DEADLOCK FALSE). The baseline failure configs
# (today-esc, naive-resend, claude-code) and each early-start-mutation-*.cfg
# plant one defect that its named rule must catch.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh empty-reply empty-reply-mutation-no-reset
#   ./check.sh malformed-tool-call malformed-tool-call-mutation-no-cap
#   ./check.sh output-limit output-limit-mutation-no-cap
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
EmptyReply empty-reply -
EmptyReply empty-reply-deep -
EmptyReply empty-reply-today EverySeparateEmptyNudged
EmptyReply empty-reply-mutation-no-reset EverySeparateEmptyNudged
EmptyReply empty-reply-mutation-double-nudge NoDoubleNudge
EmptyReply empty-reply-mutation-ignore-limit StepsBounded
EmptyReply empty-reply-mutation-placeholder NoPlaceholder
EmptyReply empty-reply-mutation-nudge-text NudgeOnlyAfterEmptyOther
EmptyReply empty-reply-mutation-nudge-media NudgeOnlyAfterEmptyOther
EmptyReply empty-reply-mutation-summarize-first EverySeparateEmptyNudged
MalformedToolCall malformed-tool-call -
MalformedToolCall malformed-tool-call-deep -
MalformedToolCall malformed-tool-call-today EveryStallGetsFeedback
MalformedToolCall malformed-tool-call-mutation-no-cap EndsAfterThird
MalformedToolCall malformed-tool-call-mutation-backoff FeedbackRightAway
MalformedToolCall malformed-tool-call-mutation-tools-off FeedbackKeepsTools
MalformedToolCall malformed-tool-call-mutation-no-reset EveryStallGetsFeedback
MalformedToolCall malformed-tool-call-mutation-run-call MalformedNeverRuns
MalformedToolCall malformed-tool-call-mutation-reconcile-loop ReconcileMalformedStops
MalformedToolCall malformed-tool-call-mutation-search-reconcile SearchKeepsTools
MalformedToolCall malformed-tool-call-early-start -
MalformedToolCall malformed-tool-call-early-start-mutation-run-call MalformedNeverRuns
OutputLimit output-limit -
OutputLimit output-limit-deep -
OutputLimit output-limit-today NoNeedlessFailure
OutputLimit output-limit-today-text NoFalseSuccess
OutputLimit output-limit-mutation-no-cap EndsAfterThird
OutputLimit output-limit-mutation-no-reset EveryCutGetsNote
OutputLimit output-limit-mutation-run-cut CutCallNeverRuns
OutputLimit output-limit-mutation-ignore-limit StepsBounded
OutputLimit output-limit-mutation-no-raise RaisedAfterCut
OutputLimit output-limit-mutation-lower-below-observed NeverLowerBelowObserved
OutputLimit output-limit-mutation-drop-parts AnswerHasEveryPart
OutputLimit output-limit-early-start -
OutputLimit output-limit-early-start-mutation-run-cut CutCallNeverRuns
ImitatedTurn imitated-turn -
ImitatedTurn imitated-turn-today ImitatedCallNeverRuns
ImitatedTurn imitated-turn-mutation-no-cap EndsAfterThird
ImitatedTurn imitated-turn-mutation-no-reset GoesOnByItself
ImitatedTurn imitated-turn-mutation-run-call ImitatedCallNeverRuns
ImitatedTurn imitated-turn-mutation-ignore-limit StepsBounded
ImitatedTurn imitated-turn-early-start -
ImitatedTurn imitated-turn-early-start-mutation-run-call ImitatedCallNeverRuns
ResponseLanguage response-language -
ResponseLanguage response-language-today RequestedLanguageAccepted
ResponseLanguage response-language-limit RequestedLanguageAccepted
ResponseLanguage response-language-mutation-ascii-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-marks-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-named-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-prefix-words RequestedLanguageAccepted
ResponseLanguage response-language-mutation-english-reply-ignored EnglishReplyKept
ResponseLanguage response-language-mutation-abstain-all EnglishGuardKept
ResponseLanguage response-language-mutation-retry-twice OneCorrection
ResponseLanguage response-language-mutation-tools-reject CallsKept
RepetitionBreaker repetition-breaker -
RepetitionBreaker repetition-breaker-today NoUnboundedRepetition
RepetitionBreaker repetition-breaker-mutation-stops-on-cap NeverStopsOnRepetitionOrSize
RepetitionBreaker repetition-breaker-mutation-stops-too-large NeverStopsOnRepetitionOrSize
RepetitionBreaker repetition-breaker-mutation-hot-retry WaitsBeforeRetry
RepetitionBreaker repetition-breaker-mutation-stuck-relaxed RelaxedOnlyAfterTwoSame
RepetitionBreaker repetition-breaker-mutation-heal-after-provider-tool ToolsOffWhileReconciling
RepetitionBreaker repetition-breaker-mutation-heal-while-reconciling NoRetryAfterToolViolation
RepetitionBreaker repetition-breaker-mutation-transport-retry NeverTransportRetry
RepetitionBreaker repetition-breaker-mutation-raise-max-tokens MaxTokensUnchanged
PendingCancel pending-cancel-fixed -
PendingCancel pending-cancel-bug-drop-finished EveryStartedHasExactlyOneOutcome
PendingCancel pending-cancel-bug-drop-tail-cancelled EveryStartedHasExactlyOneOutcome
PendingCancel pending-cancel-bug-skip-poll-terminal FinishedPreservedAsCompleted
PendingCancel pending-cancel-bug-conflict-overwrite FinishedPreservedAsCompleted
PendingCancel pending-cancel-witness-reordered NoReorderedWitness
EarlyStart early-start-today-late -
EarlyStart early-start-today-esc OneOutcome
EarlyStart early-start-naive-resend StartedAtMostOnce
EarlyStart early-start-claude-code StartedAtMostOnce
EarlyStart early-start-carry-next -
EarlyStart early-start-carry-next-3-calls -
EarlyStart early-start-carry-next-ends -
EarlyStart early-start-carry-next-hooks -
EarlyStart early-start-mutation-break-checks-running-only StartedAtMostOnce
EarlyStart early-start-mutation-start-before-save SavedFirst
EarlyStart early-start-mutation-esc-drops-siblings OneOutcome
EarlyStart early-start-mutation-says-not-run TrueOutcome
EarlyStart early-start-mutation-resume-reruns OneOutcome
EarlyStart early-start-mutation-pick-drops-step OneOutcome
EarlyStart early-start-mutation-summary-forgets OneOutcome
EarlyStart early-start-mutation-compact-while-running OneOutcome
EarlyStart early-start-mutation-start-after-stop StopsStarting
EarlyStart early-start-mutation-late-answer-starts StopsStarting
EarlyStart early-start-mutation-reject-drops StartedAtMostOnce
EarlyStart early-start-mutation-intent-wins DoneStays
EarlyStart early-start-mutation-exit-skips-gate OneOutcome
EarlyStart early-start-mutation-limit-drops-last OneOutcome
EarlyStart early-start-mutation-refusals-forgotten RefusalsEnd
EarlyStart early-start-mutation-skips-ineligible StartedIsPrefix
EarlyStart early-start-mutation-ignores-blocked StartedIsPrefix
EarlyStart early-start-mutation-early-asks NoPromptOrReviewEarly
EarlyStart early-start-mutation-hooks-starts-early HooksSkipEarly
EarlyStart early-start-simulate-next simulate -simulate num=60000 -depth 120 -seed 7

VERDICTS
