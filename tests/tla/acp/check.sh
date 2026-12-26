#!/bin/sh
# Model-check the ACP models with TLC and require each config's expected
# verdict.
#
# AcpPermissionModes: the ACP permission-mode contract, which matches the CLI's
# /permissions. AcpSpeed: the per-session Standard, Fast, and Ultrafast speed
# contract. AcpPromptDelivery: steering and queued prompts as the sh.fx spec
# defines them, which haven't landed in src/acp/ yet. AcpFollow: following a
# session on several connections and catching up by log position, likewise
# not landed. AcpSessionState: session state, session/status, and list
# change hints, likewise not landed. AcpSharedSession: what the clients of
# one session see of each other's prompts, approvals, cancels, and presence,
# likewise not landed. AcpSubagents: child sessions in the shape of ACP's
# Subagent Sessions, likewise not landed. Their Today configs show fx now, and each
# must fail on the rule it names. The other configs must pass, and so must
# AcpPromptDeliveryAnswers, which checks that fx's answers carry no next_turn
# today.
#
# AcpHistoryPages: paging a long chat's history back from its newest page
# while fx appends to the log or rewrites it. Its planted bugs must each fail
# on the rule they name.
#
# AcpStopReasons: ACP v1 stop reasons for fx acp, fx's own names for libfx, and
# a stop reason that agrees with what the next prompt holds, for every cause: a
# failed turn that fx keeps in its history ends with end_turn, one it leaves out
# ends with refusal, and a step-limit stop ends with max_turn_requests and keeps
# its turn.
# AcpConfigCategories: only the model option has config category `model`.
# AcpCommandOutput: command progress text stays valid UTF-8 when a chunk ends
# inside a character. Their fixed configs must pass. The configs with fx's
# behavior before the fix (Unmapped, StepLimitRefused, KeptRefused, Shared, Raw)
# and the planted bugs (LibfxMapped, StepLimitDropped, DroppedEnded, SharedTail,
# NoFlush) must each violate the named invariant.
#
# The planted bugs and the runs of the real `fx acp` binary are in
# ../drivers/acp/:
#   bun ../drivers/acp/permission_modes/check-spec.ts
#   bun ../drivers/acp/permission_modes/driver.ts
#   bun ../drivers/acp/speed/check-spec.ts
#   bun ../drivers/acp/speed/driver.ts
#   bun ../drivers/acp/conformance/driver.ts
#   bun ../drivers/acp/prompt_delivery/check-spec.ts
#   bun ../drivers/acp/prompt_delivery/driver.ts   # today's fx acp; --model rules fails until the rules land
#   bun ../drivers/acp/follow/check-spec.ts
#   bun ../drivers/acp/session_state/check-spec.ts
#   bun ../drivers/acp/session_state/driver.ts   # today's fx acp; --model rules fails until the rules land
#   bun ../drivers/acp/shared_session/check-spec.ts
#   bun ../drivers/acp/subagents/check-spec.ts
#
# With --ci it also runs every ../drivers/acp/*/driver.ts against
# zig-out/bin/fx, as CI does; the planted bugs stay local, since they measure
# the checks, not the code. Name configs to check only those.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes, and Bun and a
# built fx for --ci.
set -eu

ci=false
if [ "${1:-}" = "--ci" ]; then
    ci=true
    shift
fi

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

status=0
tlc_verdicts "$@" <<'EOF' || status=1
MCAcpPermissionModes MCAcpPermissionModes -
# AcpNotices: what a client with and without ACP v1 Session Notices gets for
# each kind of text fx emits about a turn, and for the text of each cause that
# ends a turn. MCAcpNotices must pass; Before is fx before the rule, the two
# Head configs are fx before the turn-failure notice (the provider error exit
# or the response-language exit still sends a system notice), and the other
# seven are planted bugs, each caught by the invariant named.
# ../drivers/acp/notices/driver.ts runs the real fx acp.
AcpNotices MCAcpNotices -
AcpNotices MCAcpNoticesBefore OperationalAsNotice
AcpNotices MCAcpNoticesHeadProviderError NoTurnEndingNotice
AcpNotices MCAcpNoticesHeadLanguage NoTurnEndingNotice
AcpNotices MCAcpNoticesFailureNotice FailureReportIsMessage
AcpNotices MCAcpNoticesSavedReplyNotice ConversationStaysMessages
AcpNotices MCAcpNoticesFragmentNotice OneNoticePerMessage
AcpNotices MCAcpNoticesPlainNotice NoticeNeedsCapability
AcpNotices MCAcpNoticesNoRotate AssistantSplit
AcpNotices MCAcpNoticesLibfxContextText LibfxShowsNoContext
AcpNotices MCAcpNoticesLibfxHidesSession LibfxOtherwisePlain
# AcpCompaction: what fx acp sends when a session compacts its context, live,
# across session/resume reconnects, and on session/load replay, for clients
# advertising session.compaction, session.notices, neither, or libfx's minimal
# kernel. MCAcpCompaction must pass; the Before configs show fx before this
# change and each mutant config plants one bug caught by its named invariant.
# ../drivers/acp/compaction/driver.ts runs the real fx acp.
AcpCompaction MCAcpCompaction -
AcpCompaction MCAcpCompactionBefore CompactionClientGetsUpdates
AcpCompaction MCAcpCompactionBeforeDone NonCompactionClientGetsDone
AcpCompaction MCAcpCompactionUpdateWithoutCap UpdateNeedsCapability
AcpCompaction MCAcpCompactionDoneToCompaction CompactionClientGetsNoDone
AcpCompaction MCAcpCompactionNoticeWithoutCap NoticeNeedsCapability
AcpCompaction MCAcpCompactionLibfxDone LibfxGetsNoDone
AcpCompaction MCAcpCompactionDuplicateStart ProgressThenOneEnd
AcpCompaction MCAcpCompactionReuseIdAfterFail LiveIdsUnique
AcpCompaction MCAcpCompactionResumeReuseId LiveIdsUnique
AcpCompaction MCAcpCompactionMissingEnd StartedMustEnd
AcpCompaction MCAcpCompactionReplayWithoutCap ReplayMatchesSaved
AcpCompaction MCAcpCompactionNoRotate AssistantSplit
MCAcpSpeed MCAcpSpeed -
AcpStopReasons MCAcpStopReasons -
AcpStopReasons MCAcpStopReasonsUnmapped AcpStopReasonValid
AcpStopReasons MCAcpStopReasonsLibfxMapped LibfxKeepsNames
AcpStopReasons MCAcpStopReasonsStepLimitRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsStepLimitDropped TurnLimitKeepsTurn
AcpStopReasons MCAcpStopReasonsKeptRefused RefusalLeavesTurnOut
AcpStopReasons MCAcpStopReasonsDroppedEnded DroppedTurnRefuses
AcpConfigCategories MCAcpConfigCategories -
AcpConfigCategories MCAcpConfigCategoriesShared ModelPickerFirst
AcpCommandOutput MCAcpCommandOutput -
AcpCommandOutput MCAcpCommandOutputRaw ProgressValidUtf8
AcpCommandOutput MCAcpCommandOutputSharedTail NothingLost
AcpCommandOutput MCAcpCommandOutputNoFlush NothingLost
MCAcpPromptDelivery MCAcpPromptDelivery -
MCAcpPromptDelivery MCAcpPromptDeliveryRefusals -
MCAcpPromptDelivery AcpPromptDeliveryToday-interrupt NoSteerWaitsOnReply
MCAcpPromptDelivery AcpPromptDeliveryToday-lost NothingLost
MCAcpPromptDelivery AcpPromptDeliveryToday-dropped DeliveryValues
MCAcpPromptDelivery AcpPromptDeliveryToday-late LateRunTogether
MCAcpPromptDelivery AcpPromptDeliveryToday-withdraw PendingRefused
MCAcpPromptDelivery AcpPromptDeliveryAnswers -
MCAcpFollow MCAcpFollow -
MCAcpFollow AcpFollowToday-busy JoinWorks
MCAcpFollow AcpFollowToday-ids StableIds
MCAcpFollow AcpFollowToday-position PositionCurrent
MCAcpFollow AcpFollowToday-replay ReplaySaid
MCAcpSessionState MCAcpSessionState -
MCAcpSessionState MCAcpSessionStateLists -
MCAcpSessionState AcpSessionStateToday-state StateCurrent
MCAcpSessionState AcpSessionStateToday-order UpdatesWhileRunning
MCAcpSessionState AcpSessionStateToday-list ListFresh
MCAcpSessionState AcpSessionStateToday-busy ListAnswered
MCAcpSessionState AcpSessionStateToday-status StatusTruthful
MCAcpSharedSession MCAcpSharedSession -
MCAcpSharedSession MCAcpSharedSessionThree -
MCAcpSharedSession AcpSharedSessionToday-request RequestReachesAll
MCAcpSharedSession AcpSharedSessionToday-prompts EchoComplete
MCAcpSharedSession AcpSharedSessionToday-clients RosterCurrent
MCAcpSharedSession AcpSharedSessionToday-cancel CancelStops
MCAcpSharedSession AcpSharedSessionToday-stop StopEffect
MCAcpSubagents MCAcpSubagents -
# AcpHistoryPages: a client pages a long chat's history back from its newest
# page while fx appends to the log or rewrites it. MCAcpHistoryPages must
# pass; the four planted bugs must each be caught by the rule named.
AcpHistoryPages MCAcpHistoryPages -
AcpHistoryPages MCAcpHistoryPagesNoSeqCheck PagesAreTheReplay
AcpHistoryPages MCAcpHistoryPagesAnyStart PagesAreTheReplay
AcpHistoryPages MCAcpHistoryPagesPartPlusOne PagesAreTheReplay
AcpHistoryPages MCAcpHistoryPagesCutLost TopIsWhole
MCAcpSubagents AcpSubagentsToday-ids WorkReachesClient
MCAcpSubagents AcpSubagentsToday-replay ReplayComplete
MCAcpSubagents AcpSubagentsToday-stop ParentStopStopsChildren
MCAcpSubagents AcpSubagentsToday-request RequestShown
MCAcpSubagents AcpSubagentsToday-cancel ChildCancelWorks
MCAcpSubagents AcpSubagentsToday-prompt ChildPromptsWork
EOF

if [ "$ci" = true ]; then
    for driver in ../drivers/acp/*/driver.ts; do
        echo "driver ${driver#../drivers/acp/}"
        if ! bun "$driver"; then
            echo "FAIL  ${driver#../drivers/acp/}"
            status=1
        fi
    done
fi
exit "$status"
