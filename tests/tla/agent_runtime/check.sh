#!/bin/sh
# Model-check the empty-reply nudge, the malformed tool call feedback, the
# recovery after a reply cut off at its output limit, and the response language
# guard in the agent step loop (src/libfx/agent/runtime/orchestrator.zig and
# response_language.zig) with TLC and require each config's expected verdict.
#
# EmptyReply.tla is the empty-reply nudge (src/libfx/agent/runtime/orchestrator.zig).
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
#   summarize-first   "Summarize what you just did." sent instead           EverySeparateEmptyNudged
#
# ResponseLanguage.tla is the response language guard
# (src/libfx/agent/runtime/response_language.zig). response-language.cfg is the
# design and must pass. response-language-today.cfg is fx before the fix of
# #809, which rejected the reply to a non-English request that quoted English
# (RequestedLanguageAccepted). response-language-first-cut.cfg is the first fix
# of #809, whose letter scan stopped at a cut-short lead byte and ignored
# combining accents, and whose word list held words that other languages use
# (RequestedLanguageAccepted). response-language-second-cut.cfg is the second
# fix, whose contraction rule took "Can'a" for English and whose clause
# splitter knew only ASCII spaces (RequestedLanguageAccepted). The third fix
# is the mutation break-hides below: only LF ended a clause.
# response-language-fourth-cut.cfg is the fourth fix, whose clause and word
# scans read quotations, brackets, and code spans unlike the script scan,
# whose word list took "And'a" for "and", and which read a request in another
# script as Latin when the English it quoted outweighed it
# (RequestedLanguageAccepted).
# response-language-limit.cfg adds requests that run into the English with no
# punctuation, have only clauses of fewer than three words, have a stray
# backtick, or share only "the", "that", or a capital "I" with it, which the
# guard still misreads (RequestedLanguageAccepted). Each
# response-language-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   accent-only       only an accented letter makes the guard abstain       RequestedLanguageAccepted
#   cut-hides         the letter scan stops at a cut-short lead byte        RequestedLanguageAccepted
#   marks-ignored     a combining accent is not an accent                   RequestedLanguageAccepted
#   shared-hides      the word list has words other languages use           RequestedLanguageAccepted
#   stem-hides        a contraction stem counts before any ending           RequestedLanguageAccepted
#   space-hides       only ASCII spaces split words                         RequestedLanguageAccepted
#   break-hides       a line break other than LF ends no clause             RequestedLanguageAccepted
#   quote-hides       quotations and code spans count as prose words        RequestedLanguageAccepted
#   suffix-hides      a function word counts before any ending              RequestedLanguageAccepted
#   long-hides        quoted English outweighs a request in another script  RequestedLanguageAccepted
#   abstain-all       the guard never expects a script                      EnglishGuardKept
#   retry-twice       no cap on corrections                                 OneCorrection
#   tools-reject      a reply with tool calls is replaced                   CallsKept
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
#   no-raise      the turn keeps the limit that ran out         RaisedAfterCut
#   drop-parts    the answer keeps only the reply that ended it AnswerHasEveryPart
#
# OutputLimitTrace.tla checks turns of the built fx binary against that
# model; tests/tla/drivers/agent_runtime/output_limit.ts runs it.
#
# turn-events*.cfg check what the loop tells a front end through
# AgentRuntimeDeps.emit: in order, every event, and its lent payload freed
# once, by the loop; and what the client sees of the turn: one turn at a
# time, one end, each ask resolved once, each tool result after its call,
# nothing after the end, a cancel that ends the turn as cancelled, a loop that
# emits nothing after a cancel but the end and its open call's end, a
# cancelled turn that ends (a temporal property, under LiveSpec's fairness),
# and, in libfx mode, a cancel that hands the queued steers back. turn-events.cfg is fx acp and fx
# ask, turn-events-queued.cfg the TUI, and turn-events-libfx.cfg the Node
# addon and fx-core.wasm. turn-events-today.cfg is fx before emit, whose
# push_event and push_diff_block took the loop's payload (LoopFrees). Each
# turn-events-mutation-*.cfg plants one defect, checked against the rule it
# names alone:
#
#   keep-lent         the TUI queues the lent payload, not a copy        MemorySafe
#   free-in-front     a front end frees a lent payload                    MemorySafe
#   no-free           the loop never frees what it emitted                NoLeak
#   drop-kind         a front end drops notices                           Complete
#   bypass-queue      the TUI shows text ahead of its queue               InOrder
#   second-turn       a second prompt starts a turn while one runs        OneTurnAtATime
#   double-end        the loop emits the end twice                        EndsOnce
#   answer-twice      a cancel resolves the ask, and its answer counts    AskResolvedOnce
#   result-first      the first call's result comes before the call       ResultAfterCall
#   late-event        text comes after the end                            NothingAfterEnd
#   cancel-as-done    the end of a cancelled turn says it is done         CancelEnds
#   drop-steers       a cancelled libfx turn drops its queued steers      CancelHandsBack
#   cancel-late       the loop runs the rest of the turn after a cancel   StopsAfterCancel
#   cancel-hang       the loop emits nothing after a cancel, not the end  CancelledTurnEnds
#   no-end            the loop never emits the end                        CancelledTurnEnds
#   result-twice      the loop emits each tool_end twice                  ResultAfterCall
#
# Each of the last eleven also has a turn-events-mutation-<name>-others.cfg,
# which must pass: the defect breaks only the rule it names. cancel-hang and
# no-end break a temporal property, so their configs check it alone and
# expect "temporal".
#
# TurnEventsTrace.tla checks turns of the built fx binary against that model,
# after TurnEventsRules.tla checks each turn against the rules of
# TurnRules.tla; tests/tla/drivers/agent_runtime/turn_events.ts runs both on
# fx acp, fx ask, the TUI, the Node addon, and fx-core.wasm.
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

cd "$(dirname "$0")"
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
OutputLimit output-limit -
OutputLimit output-limit-deep -
OutputLimit output-limit-today NoNeedlessFailure
OutputLimit output-limit-today-text NoFalseSuccess
OutputLimit output-limit-mutation-no-cap EndsAfterThird
OutputLimit output-limit-mutation-no-reset EveryCutGetsNote
OutputLimit output-limit-mutation-run-cut CutCallNeverRuns
OutputLimit output-limit-mutation-ignore-limit StepsBounded
OutputLimit output-limit-mutation-no-raise RaisedAfterCut
OutputLimit output-limit-mutation-drop-parts AnswerHasEveryPart
ResponseLanguage response-language -
ResponseLanguage response-language-today RequestedLanguageAccepted
ResponseLanguage response-language-first-cut RequestedLanguageAccepted
ResponseLanguage response-language-second-cut RequestedLanguageAccepted
ResponseLanguage response-language-fourth-cut RequestedLanguageAccepted
ResponseLanguage response-language-limit RequestedLanguageAccepted
ResponseLanguage response-language-mutation-accent-only RequestedLanguageAccepted
ResponseLanguage response-language-mutation-cut-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-marks-ignored RequestedLanguageAccepted
ResponseLanguage response-language-mutation-shared-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-stem-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-space-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-break-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-quote-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-suffix-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-long-hides RequestedLanguageAccepted
ResponseLanguage response-language-mutation-abstain-all EnglishGuardKept
ResponseLanguage response-language-mutation-retry-twice OneCorrection
ResponseLanguage response-language-mutation-tools-reject CallsKept
MCTurnEvents turn-events -
MCTurnEvents turn-events-queued -
MCTurnEvents turn-events-libfx -
MCTurnEvents turn-events-today LoopFrees
MCTurnEvents turn-events-mutation-keep-lent MemorySafe
MCTurnEvents turn-events-mutation-free-in-front MemorySafe
MCTurnEvents turn-events-mutation-no-free NoLeak
MCTurnEvents turn-events-mutation-drop-kind Complete
MCTurnEvents turn-events-mutation-bypass-queue InOrder
MCTurnEvents turn-events-mutation-second-turn OneTurnAtATime
MCTurnEvents turn-events-mutation-second-turn-others -
MCTurnEvents turn-events-mutation-double-end EndsOnce
MCTurnEvents turn-events-mutation-double-end-others -
MCTurnEvents turn-events-mutation-answer-twice AskResolvedOnce
MCTurnEvents turn-events-mutation-answer-twice-others -
MCTurnEvents turn-events-mutation-result-first ResultAfterCall
MCTurnEvents turn-events-mutation-result-first-others -
MCTurnEvents turn-events-mutation-late-event NothingAfterEnd
MCTurnEvents turn-events-mutation-late-event-others -
MCTurnEvents turn-events-mutation-cancel-as-done CancelEnds
MCTurnEvents turn-events-mutation-cancel-as-done-others -
MCTurnEvents turn-events-mutation-drop-steers CancelHandsBack
MCTurnEvents turn-events-mutation-drop-steers-others -
MCTurnEvents turn-events-mutation-cancel-late StopsAfterCancel
MCTurnEvents turn-events-mutation-cancel-late-others -
MCTurnEvents turn-events-mutation-cancel-hang temporal
MCTurnEvents turn-events-mutation-cancel-hang-others -
MCTurnEvents turn-events-mutation-no-end temporal
MCTurnEvents turn-events-mutation-no-end-others -
MCTurnEvents turn-events-mutation-result-twice ResultAfterCall
MCTurnEvents turn-events-mutation-result-twice-others -
VERDICTS
