#!/bin/sh
# Model-check the ACP models with TLC and require each config's expected
# verdict.
#
# AcpPermissionModes: the ACP permission-mode contract, which matches the CLI's
# /permissions, and a mode change made during a turn, which applies to the turn's
# next action. AcpSpeed: the per-session Standard, Fast, and Ultrafast speed
# contract. AcpSessionTarget: how a request that names a session is answered,
# under ACP v1's error rules, in fx acp and in libfx's minimal kernel (the
# SDK's _sh.fx/* methods). AcpSystemPrompt: the client's systemPrompt on session/new,
# session/load and session/resume, and the prompt each turn sends.
# AcpPromptDelivery: steering and queued prompts as the sh.fx spec
# defines them. AcpSessions: one connection holding many sessions, each with
# its own turn and workspace. AcpTurnEvents: what a client hears of a
# running turn: the sh.fx turn events it lists, a shell call's
# sh.fx/commandResult, and ACP v1's compaction updates. AcpToolDiffs: the diff an edit's tool call shows, before
# approval and once it is committed. AcpFollow: following a session on several
# connections and catching up by log position, which hasn't landed in
# src/acp/ yet. AcpSessionState: session state, session/status, and list
# change hints, which fx acp follows. AcpSharedSession: what the clients of
# one session see of each other's prompts, approvals, cancels, presence, and the
# list of connected clients,
# likewise not landed. AcpSubagents: child sessions in the shape of ACP's
# Subagent Sessions, likewise not landed. AcpForkRewind: forking a session
# before a prompt and rewinding one, likewise not landed. Their Before configs show fx before
# the fixes, their Today configs show fx now, and each must fail on the rule it
# names. The other configs must pass. AcpConfigTurn: session/set_config_option
# while a turn runs: answered at once, and the running turn keeps its own
# settings.
# AcpTakeover: a session after its holder dies: the next holder repairs the turn,
# removes the dead holder's folder (built with the takeover; `today` is the code before it), and
# restores nothing. AcpDisconnect: a client that disconnects: a client that lists
# sh.fx/keepTurnOnDisconnect keeps its turns, any other's running turn stops,
# and fx never waits for the gone client.
# AcpLeader: the lock of a session names its holder and the holder's leader
# socket, so another fx acp can find the holder. A process whose socket cannot
# start still takes the lock and empties the record a dead holder left. Its
# Today config shows fx acp before the record.
#
# AcpTuiLeader: the TUI as a session leader (S14a). Each holder is a TUI or fx acp,
# and both write a record and a folder. A crash leaves them for the next holder to
# take over, a TUI listens before it locks and clears its record on a normal exit,
# and a connection that joins a TUI-led session gets AcpJoin's rules. Its Today config
# shows a TUI that writes no record, and AcpTuiLeaderJoinToday a TUI that refuses a
# join. Each planted bug has a config that must violate
# the rule it names, and an -others config where every other rule holds. The witness
# configs must be violated, so the model reaches the states it describes.
#
# AcpTuiClient: the TUI as a client of its own session (S14c). Each of a turn's
# messages comes from one of its hook points, and one delivery puts it on the TUI's
# in-memory queue and on a joiner's socket, so both read the same messages in the same
# order; a local host event reaches only the TUI; and the TUI draws each event once,
# from its worker events in shadow mode and from the messages in protocol mode. Its
# Today config is the TUI before S14c-2(a) (X150): it never reached an edit's deferred
# completion, and its turn's end closed that card as failed, which SameMessages alone
# catches. Its
# Before config shows the TUI before S14c-1, which builds no messages. Each planted bug
# has a config that must violate the rule it names, and an -others config where every
# other rule holds. ../drivers/acp/tui_client/driver.ts runs the real TUI and fx acp.
#
# AcpCompactionAudience: who hears a compaction in a shared session, as
# MCAcpCompactionAudience. Design a delivers the end and the done line in one
# audience step; design b sends the done line in a second step, which a joiner
# can fall into, so its row names the rule it breaks. The simulate rows run
# design a with and without churn during an end. The current-* rows are today's
# code and the mutant-* rows remove one guard from design a; they run in the
# full check only, since --ci leaves them out.
#
# AcpJoin: a second connection joins a session another connection of the same
# process has open. Its load replays the saved turns, the running copy, a notice
# when the copy dropped part of the turn, and the answer; a resume gives the
# answer and the updates after it; a follower changes nothing. Its Today config
# shows fx before the join, where a second connection's load is refused.
# A join is two steps under the audience lock (LoadList and AnswerLoad, ResumeList and
# AnswerResume), and no update reaches a joiner before its answer (AnswerFirst). The
# AcpJoin-early-answer rows plant a live update before the answer: early-resume breaks
# AnswerFirst alone (its -others config holds), early-answer also breaks LoadSeesAll,
# since a load's notice must be followed by its answer. AcpJoin-witness-listed shows
# that the window is reached. Those rows keep Outbox FALSE: the join as fx acp writes it
# today, its replay and answer written in the audience hold, which AcpJoin-held-replay
# shows breaks NoWriteUnderHold. MCAcpJoin has Outbox TRUE, the outbox join that replaces
# it: a hold only appends to memory, a member is listed as pending before its replay,
# and each connection's drain writes its FIFO with no lock held (NoWriteUnderHold,
# EachFrameOnceInOrder, OutboxBounded). Planted: write-under-hold (also breaks
# EachFrameOnceInOrder, so its -others leaves that out), listed-after-replay, and
# outbox-no-cap, each with an -others config. Each joiner gets the copy and the live
# updates in its own connection's version (Listing, OwnVersion); planted
# joiner-shared-filter gives every joiner one connection's version, with an -others config.
# AcpSessionReaders: the two readers of one session, the owner's and a follower's:
# a start claims the prompt slot and waits while a taken turn is joined, a reap
# takes a finished turn out and joins it, and a close refuses new starts, unregisters,
# waits for the uses, waits for the running turn to end in its slot, and frees. Its Today config shows
# fx today, where two starts can both see an empty slot. The design (Rules TRUE)
# is not landed yet, and the model says so at its top. The model also holds the
# configured provider lists: a list is freed only when no connection, session or
# turn holds it (NoProviderListReadAfterFree). mutant-free-at-conn-end frees a
# connection's list at its end, and mutant-free-at-conn-end-others shows that it
# breaks no other rule.
# AcpSharedInput: two clients on one session, the owner and a follower, and the
# input each one sends: prompts with delivery none, steer or queue, cancels,
# and a follower's load, close, and disconnect. One order serves all clients,
# each answer goes to its sender at most once, a prompt's chunk goes to the
# other clients, a leaving follower's waiting input is withdrawn, and a running
# turn keeps the system prompt it started with, a new turn uses the current one,
# and no cancel from a client that may send one is ignored. Its Today config shows fx before
# the follower's input, where a follower only watches, and it must violate
# FollowerPromptRuns.
# AcpJoinTrace: the real fx acp, with followers on its leader socket, run through
# six plans and checked against AcpJoin. Its driver's --ci run requires every plan
# ACCEPTED on the built binary; --model today is the control, REJECTED throughout.
#
# AcpSessionStaysOpen: one session with three clients, O (the stdio connection
# and the opener) and two leader-socket followers, through join, close, input
# end, prompts, cancel, permission requests, mode changes, a crash, and the
# process exit. Design A hands the owner pointer to the oldest follower, and
# design B keeps process-owned members in join order. The current config is the
# code at 3710141de6, where the owner's leave closes the session for every
# client. Each current-* config breaks one rule, each mutant-* config plants one
# bug that its named invariant must catch, and the simulate-* configs run random
# behaviors. Ideal has no crash and no input end. The last holder of a session
# with no member left closes it (LastHolderCloses): mutant-b-holder-keeps-open is
# fx before that close, where a leaver that read the session with another member
# only let go of it, and mutant-b-stale-close closes on a stale read while a
# member remains (StaysOpenWhileMember). The last leave stops the running turn,
# whoever started it, on a close, and on an input end unless the leaver or the
# turn's sender kept (LastLeaveStopsUnkeptTurn): mutant-b-left-turn-runs is the
# model before that rule, which let a turn that an earlier leaver left running go
# on, and mutant-b-left-turn-runs-others shows that it breaks no other rule. The
# last close ends every queued prompt, those an earlier last leave left to run
# included (LastCloseEndsQueuedWork): mutant-b-last-close-keeps-left-work
# withdraws only the closer's own, and its -others config breaks no other rule.
# The last member's input end keeps its queued prompts (LastInputEndKeepsQueue):
# mutant-b-stale-follows is fx before the last leave looked at the members at that
# moment, whose stale leaver withdrew them as a follower's and then closed at once.
# mutant-b-wait-no-recheck is fx's last holder before it looked at the members
# again after waiting for kept work: it closes on a client that joined during the
# wait (StaysOpenWhileMember).
# An input end where the leaver or the turn's sender kept leaves a turn of that
# sender running (LastInputEndKeepsKeptTurn): mutant-b-last-stops-kept stops a
# kept turn at the last input end, mutant-b-stop-kept-queued stops it there only
# while its sender has a prompt queued, and each -others config shows that its
# mutant breaks no other rule. A turn keeps by its own sender's keep, also when
# it is a queued prompt of another client than the turn before it:
# mutant-b-keep-carries-kept is fx before, where the record kept a kept turn's
# keep for the next sender's turn (LastLeaveStopsUnkeptTurn; its -others config
# also leaves out LastLeaverRule, the same rule for a last leaver that sent the
# turn), and mutant-b-keep-carries-unkept carries an unkept turn's keep
# (LastInputEndKeepsKeptTurn). mutant-b-stale-holders is fx before a holder
# looked at the holder count and lowered it in one step: a last member that sees
# the hold of a leaver that has not let go yet only lets go too, and nobody
# closes the session (LastHolderCloses).
#
# AcpApprovals: approvals across the clients of one session. A turn's permission
# question goes to every client that has the session open. The first valid answer
# decides, and the other clients are told. Only the client that sent the turn's
# prompt may choose "allow for this session". A leaving client's question is not
# asked again, and it is denied when no client is left. A joiner gets the open
# question after its replay. Design A gives each client its own request id, and
# design B gives the session one id space, shared with host tool requests. The
# current-* configs are today's code, which sends the question to the main client
# only and asks it again when the main leaves. Each mutant-* config plants one bug
# that its named invariant or property must catch, and the simulate-* configs run
# random behaviors. The witness-* configs must reach a state that a rule forbids,
# so the model is not vacuous. Time and the cost of a stuck client are not modelled.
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
#   bun ../drivers/acp/session_target/check-spec.ts
#   bun ../drivers/acp/session_target/driver.ts   # kernel plans need the native addon
#   bun ../drivers/acp/sessions/check-spec.ts
#   bun ../drivers/acp/sessions/driver.ts
#   bun ../drivers/acp/system_prompt/check-spec.ts
#   bun ../drivers/acp/system_prompt/driver.ts
#   bun ../drivers/acp/conformance/driver.ts
#   bun ../drivers/acp/prompt_delivery/check-spec.ts
#   bun ../drivers/acp/prompt_delivery/driver.ts   # the sh.fx rules; --model today is fx acp before them; --self-check plants admission-not-reply
#   bun ../drivers/acp/follow/check-spec.ts
#   bun ../drivers/acp/follow/driver.ts   # one connection: replayed message ids
#   bun ../drivers/acp/config_turn/check-spec.ts
#   bun ../drivers/acp/config_turn/driver.ts   # set_config_option during a turn
#   bun ../drivers/acp/disconnect/check-spec.ts
#   bun ../drivers/acp/disconnect/driver.ts   # a client that disconnects
#   bun ../drivers/acp/leader/check-spec.ts
#   bun ../drivers/acp/leader/driver.ts   # the real fx acp against AcpLeader
#   bun ../drivers/acp/tui_leader/check-spec.ts   # AcpTuiLeader: the design, today, planted bugs, witnesses
#   bun ../drivers/acp/tui_leader/publish.ts   # the real TUI: each published change in a later session/load answer
#   bun ../drivers/acp/tui_client/driver.ts   # the real TUI and fx acp, the same turn messages; accepted by --model rules, rejected by --model today (X150)
#   bun ../drivers/acp/takeover/check-spec.ts   # AcpTakeover: the design, today, planted bugs, witnesses
#   bun ../drivers/acp/takeover/driver.ts   # the real fx acp through the takeover plans, against AcpTakeoverTrace
#   bun ../drivers/acp/join/check-spec.ts
#   bun ../drivers/acp/join/driver.ts   # the real fx acp with followers, against AcpJoinTrace
#   bun ../drivers/acp/session_state/check-spec.ts
#   bun ../drivers/acp/session_state/driver.ts   # the rules; --model state leaves out the list hints
#   bun ../drivers/acp/shared_session/check-spec.ts
#   bun ../drivers/acp/subagents/check-spec.ts
#   bun ../drivers/acp/fork_rewind/check-spec.ts
#   bun ../drivers/acp/session_readers/check-spec.ts
#   bun ../drivers/acp/catalog_load/check-spec.ts   # AcpCatalogLoad: the design, today, planted bugs, witnesses
#   bun ../drivers/acp/shared_input/check-spec.ts
#   bun ../drivers/acp/shared_input/driver.ts   # the real fx acp with a follower's input, against AcpSharedInputTrace
#   bun ../drivers/acp/approvals/check-spec.ts
#   bun ../drivers/acp/approvals/driver.ts   # the real fx acp with a follower's permission question, against AcpApprovalsTrace
#   bun ../drivers/acp/shared_session/driver.ts   # the real fx acp with the clients of one session, against AcpSharedSessionTrace
#   bun ../drivers/acp/compaction_audience/driver.ts   # the real fx acp with the clients of one compaction, against AcpCompactionAudienceTrace; --model rules (the default) fails on today's code until the fix lands, --model today is fx acp before it, --self-check plants faults
#
# With --ci it also runs every ../drivers/acp/*/driver.ts, and the TUI leader's
# join.ts and publish.ts, against
# zig-out/bin/fx, as CI does; the planted bugs stay local, since they measure
# the checks, not the code. Name configs to check only those.
#
# CI runs --ci in two jobs side by side: --ci --shard K/2 runs only shard K of
# the configs and of the drivers, as ci-shards.txt assigns them. A spec or
# driver that ci-shards.txt does not name runs in its default shard, so nothing
# is left out. --list prints what would run, one config or driver a line, and
# --list-shards prints every --ci config and driver with its shard;
# scripts/tests/test_tla_acp_shards.py checks that the shards cover --ci once.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes, and Bun and a
# built fx for --ci.
set -eu

ci=false
shard=""
sharded=false
list=false
list_shards=false
while [ "$#" -gt 0 ]; do
    case "$1" in
    --ci) ci=true ;;
    --shard)
        [ "$#" -ge 2 ] || { echo "check.sh: --shard needs K/N" >&2; exit 2; }
        shard=$2
        sharded=true
        shift
        ;;
    --shard=*) shard=${1#--shard=} sharded=true ;;
    --list) list=true ;;
    --list-shards) list_shards=true ;;
    -*) echo "check.sh: unknown option $1" >&2; exit 2 ;;
    *) break ;;
    esac
    shift
done
if [ "$ci" = false ] && { [ "$sharded" = true ] || [ "$list" = true ] || [ "$list_shards" = true ]; }; then
    echo "check.sh: --shard, --list and --list-shards need --ci" >&2
    exit 2
fi

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

# Every config this run checks: spec, config, expected verdict, TLC flags. The
# list holds comment lines, which tlc_verdicts skips; configs() drops them.
config_lines() {
cat <<'EOF'
MCAcpPermissionModes MCAcpPermissionModes -
# permission-modes-mutant-turn-start plants a turn that enforces its actions with the mode it started
# with; ActionUsesModeInForce must catch it.
MCAcpPermissionModes permission-modes-mutant-turn-start ActionUsesModeInForce
# AcpNotices: what a client with and without ACP v1 Session Notices gets for
# each kind of text fx emits about a turn, and for the text of each cause that
# ends a turn. MCAcpNotices must pass; Before is fx before the rule, the two
# Head configs are fx before the turn-failure notice (the provider error exit
# or the response-language exit still sends a system notice), and the other
# five are planted bugs, each caught by the invariant named.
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
MCAcpSpeed MCAcpSpeed -
MCAcpSessionTarget MCAcpSessionTarget -
MCAcpSessionTarget AcpSessionTargetBefore-unknown UnknownSessionAnswer
MCAcpSessionTarget AcpSessionTargetBefore-close CloseIdempotent
MCAcpSessionTarget AcpSessionTargetBefore-oversize NeverAuthCode
MCAcpSessionTarget MCAcpSessionTargetOne -
MCAcpSessionTarget AcpSessionTargetBefore-many OthersStayOpen
MCAcpSessions MCAcpSessions -
MCAcpSessions MCAcpSessionsOverlap AtMostOneRunning
MCAcpSessions AcpSessionsToday-others OthersUntouched
MCAcpSessions AcpSessionsToday-reuse ReuseKeepsTurn
MCAcpSessions AcpSessionsToday-overlap -
MCAcpTurnEvents MCAcpTurnEvents -
MCAcpTurnEvents MCAcpTurnEventsPlain -
MCAcpTurnEvents MCAcpTurnEventsSome -
MCAcpTurnEvents AcpTurnEventsToday Complete
MCAcpTurnEvents AcpTurnEventsRootField StandardOnly
MCAcpToolDiffs MCAcpToolDiffs -
MCAcpToolDiffs MCAcpToolDiffsAsk -
MCAcpToolDiffs AcpToolDiffsToday Complete
MCAcpSystemPrompt MCAcpSystemPrompt -
MCAcpSystemPrompt AcpSystemPromptBefore-v1-refused V1Accepted
MCAcpSystemPrompt AcpSystemPromptBefore-old-accepted OtherShapesRefused
MCAcpSystemPrompt AcpSystemPromptBefore-load-ignores LoadAppliesPrompt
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
MCAcpPromptDelivery AcpPromptDeliveryToday-stopped StopKeepsSteers
MCAcpPromptDelivery AcpPromptDeliveryToday-late LateRunTogether
MCAcpPromptDelivery AcpPromptDeliveryToday-withdraw PendingRefused
MCAcpFollow MCAcpFollow -
MCAcpFollow AcpFollowToday-busy JoinWorks
MCAcpFollow AcpFollowToday-ids StableIds
MCAcpFollow AcpFollowIds -
MCAcpFollow AcpFollowToday-position PositionCurrent
MCAcpFollow AcpFollowToday-replay ReplaySaid
MCAcpSessionState MCAcpSessionState -
MCAcpSessionState MCAcpSessionStateLists -
MCAcpSessionState AcpSessionStateToday-state StateCurrent
MCAcpSessionState AcpSessionStateToday-order UpdatesWhileRunning
MCAcpSessionState AcpSessionStateToday-list ListFresh
MCAcpSessionState AcpSessionStateToday-status StatusTruthful
MCAcpSharedSession MCAcpSharedSession -
MCAcpSharedSession MCAcpSharedSessionThree -
MCAcpSharedSession AcpSharedSessionToday-request RequestReachesAll
MCAcpSharedSession AcpSharedSessionToday-prompts EchoComplete
MCAcpSharedSession AcpSharedSessionToday-clients RosterCurrent
MCAcpSharedSession AcpSharedSessionToday-cancel CancelStops
MCAcpSharedSession AcpSharedSessionOptIn -
MCAcpSharedSession AcpSharedSessionWitness-optin NoUnlistedOpen
MCAcpSharedSession AcpSharedSessionWitness-steer NoSteerSent
MCAcpSharedSession AcpSharedSessionToday-joiner JoinerListedBeforeAnswer
MCAcpSharedSession AcpSharedSessionToday-sender ChunkSenderGate
MCAcpSharedSession AcpSharedSessionToday-stop StopEffect
MCAcpSubagents MCAcpSubagents -
MCAcpSubagents AcpSubagentsToday-ids WorkReachesClient
MCAcpSubagents AcpSubagentsToday-replay ReplayComplete
MCAcpSubagents AcpSubagentsToday-stop ParentStopStopsChildren
MCAcpSubagents AcpSubagentsToday-request RequestShown
MCAcpSubagents AcpSubagentsToday-cancel ChildCancelWorks
MCAcpSubagents AcpSubagentsToday-prompt ChildPromptsWork
MCAcpForkRewind MCAcpForkRewind -
MCAcpForkRewind AcpForkRewindToday-fork ForkAvailable
MCAcpForkRewind AcpForkRewindToday-rewind RewindAvailable
MCAcpConfigTurn MCAcpConfigTurn -
MCAcpConfigTurn AcpConfigTurnToday AnswersDuringTurn
MCAcpDisconnect MCAcpDisconnect -
MCAcpDisconnect MCAcpDisconnectPlain -
MCAcpDisconnect AcpDisconnectToday-keep KeptTurnsComplete
MCAcpDisconnect AcpDisconnectToday-wait NeverWaitsForGoneClient
MCAcpLeader MCAcpLeader -
MCAcpLeader AcpLeaderToday temporal
MCAcpTuiLeader MCAcpTuiLeader -
MCAcpTuiLeader AcpTuiLeaderToday temporal
MCAcpTuiLeader AcpTuiLeaderJoinToday -
MCAcpTuiLeader AcpTuiLeader-mixed -
MCAcpTuiLeader AcpTuiLeader-acp-only -
MCAcpTuiLeader AcpTuiLeader-tui-lock-before-listen ListenFirst
MCAcpTuiLeader AcpTuiLeader-tui-lock-before-listen-others -
MCAcpTuiLeader AcpTuiLeader-tui-exit-holding NormalExitClears
MCAcpTuiLeader AcpTuiLeader-tui-exit-holding-others -
MCAcpTuiLeader AcpTuiLeader-takeover-skipped temporal
MCAcpTuiLeader AcpTuiLeader-takeover-skipped-others -
MCAcpTuiLeader AcpTuiLeader-takeover-own-folder LiveFolderKept
MCAcpTuiLeader AcpTuiLeader-takeover-own-folder-others -
MCAcpTuiLeader AcpTuiLeader-joiner-dup LoadSeesAll
MCAcpTuiLeader AcpTuiLeader-joiner-dup-others -
MCAcpTuiLeader AcpTuiLeader-copy-outside-lock LoadSeesAll
MCAcpTuiLeader AcpTuiLeader-copy-outside-lock-others -
MCAcpTuiLeader AcpTuiLeader-release-before-commit CopyHoldsUntilCommit
MCAcpTuiLeader AcpTuiLeader-release-before-commit-others -
MCAcpTuiLeader AcpTuiLeader-release-outside-hold CommitAndReleaseTogether
MCAcpTuiLeader AcpTuiLeader-release-outside-hold-others -
MCAcpTuiLeader AcpTuiLeader-delivery-skips-copy DropIsNoted
MCAcpTuiLeader AcpTuiLeader-delivery-skips-copy-others -
MCAcpTuiLeader AcpTuiLeader-copy-one-kind OwnKind
MCAcpTuiLeader AcpTuiLeader-copy-one-kind-others -
MCAcpTuiLeader AcpTuiLeader-prompt-not-in-copy LoadSeesAll
MCAcpTuiLeader AcpTuiLeader-prompt-not-in-copy-others -
MCAcpTuiLeader AcpTuiLeader-command-not-held HeldWhileRunning
MCAcpTuiLeader AcpTuiLeader-command-not-held-others -
MCAcpTuiLeader AcpTuiLeader-witness-joined WitnessJoined
MCAcpTuiLeader AcpTuiLeader-witness-crashed-folder WitnessCrashedFolderTaken
MCAcpTuiLeader AcpTuiLeader-witness-load-after-drop WitnessLoadAfterDrop
AcpCatalogLoad AcpCatalogLoad -
AcpCatalogLoad AcpCatalogLoadToday NoWaitUnderLock
AcpCatalogLoad AcpCatalogLoad-wait-under-lock NoWaitUnderLock
AcpCatalogLoad AcpCatalogLoad-wait-under-lock-others -
AcpCatalogLoad AcpCatalogLoad-switch-under-lock NoWaitUnderLock
AcpCatalogLoad AcpCatalogLoad-switch-under-lock-others -
AcpCatalogLoad AcpCatalogLoad-install-stale NoStaleInstall
AcpCatalogLoad AcpCatalogLoad-install-stale-others -
AcpCatalogLoad AcpCatalogLoad-refresh-waits NoJoinWhenLoaded
AcpCatalogLoad AcpCatalogLoad-refresh-waits-others -
AcpCatalogLoad AcpCatalogLoad-cold-answers-at-once NoEarlyCold
AcpCatalogLoad AcpCatalogLoad-cold-answers-at-once-others -
AcpCatalogLoad AcpCatalogLoad-witness-overlap WitnessOverlap
AcpCatalogLoad AcpCatalogLoad-witness-joiner WitnessJoinerWaits
AcpCatalogLoad AcpCatalogLoad-host-fetch -
AcpCatalogLoad AcpCatalogLoad-keep-cancelled-load NoInheritedCancel
AcpCatalogLoad AcpCatalogLoad-keep-cancelled-load-others -
AcpCatalogLoad AcpCatalogLoad-witness-joins-kept WitnessJoinsKept
AcpCatalogLoad AcpCatalogLoad-witness-load-after-cancel WitnessLoadAfterCancel
AcpCatalogLoad AcpCatalogLoad-joiner-fetches-inline AtMostOneFetch
AcpCatalogLoad AcpCatalogLoad-joiner-fetches-inline-others -
AcpCatalogLoad AcpCatalogLoad-witness-inline-joiner WitnessInlineJoiner
AcpCatalogLoad AcpCatalogLoad-any-list-answers NoEarlyCold
AcpCatalogLoad AcpCatalogLoad-any-list-answers-others -
AcpCatalogLoad AcpCatalogLoad-waiter-adopts-cancel NoInheritedCancel
AcpCatalogLoad AcpCatalogLoad-waiter-adopts-cancel-others -
AcpCatalogLoad AcpCatalogLoad-waiter-adopts-cancel-shared NoInheritedSharedEnd
AcpCatalogLoad AcpCatalogLoad-waiter-adopts-cancel-host NoInheritedCancel
AcpCatalogLoad AcpCatalogLoad-waiter-adopts-cancel-host-others -
AcpCatalogLoad AcpCatalogLoad-witness-shared-end WitnessSharedEnd
AcpCatalogLoad AcpCatalogLoad-witness-shared-end-host WitnessSharedEnd
MCAcpTuiClient MCAcpTuiClient -
MCAcpTuiClient AcpTuiClient-protocol -
MCAcpTuiClient AcpTuiClientToday SameMessages
MCAcpTuiClient AcpTuiClientToday-others -
MCAcpTuiClient AcpTuiClientBefore SameMessages
MCAcpTuiClient AcpTuiClient-worker-mapping SameMessages
MCAcpTuiClient AcpTuiClient-worker-mapping-others -
MCAcpTuiClient AcpTuiClient-local-leak LocalStaysLocal
MCAcpTuiClient AcpTuiClient-local-leak-others -
MCAcpTuiClient AcpTuiClient-draw-both DrawnOnce
MCAcpTuiClient AcpTuiClient-draw-both-others -
MCAcpTuiClient AcpTuiClient-witness-done WitnessDone
AcpTakeover AcpTakeover -
AcpTakeover AcpTakeover-today temporal
AcpTakeover AcpTakeover-today-rest -
AcpTakeover AcpTakeover-remove-live NoLiveFolderRemoved
AcpTakeover AcpTakeover-remove-no-lock FolderRemovedByHolder
AcpTakeover AcpTakeover-remove-on-timeout NoRemovalAfterTimeout
AcpTakeover AcpTakeover-two-holders AtMostOneHolder
AcpTakeover AcpTakeover-restore-grant GrantOwnedByHolder
AcpTakeover AcpTakeover-restore-queue QueueOwnedByHolder
AcpTakeover AcpTakeover-restore-question QuestionOwnedByHolder
AcpTakeover AcpTakeover-continue-turn CallsAreAsked
AcpTakeover AcpTakeover-line-by-other LineWrittenByHolder
AcpTakeover AcpTakeover-remove-plain NoPlainEntryRemoved
AcpTakeover AcpTakeover-probe-first NoProbeOfFailedFolder
AcpTakeover AcpTakeover-witness-busy NoBusyLoad
AcpTakeover AcpTakeover-witness-repair NoRepairedTurn
AcpTakeover AcpTakeover-witness-cleanup NoDeadFolderRemoved
AcpTakeover AcpTakeover-witness-reconnect NoFollowerConnected
MCAcpCompactionAudience AcpCompactionAudience-design-a -
MCAcpCompactionAudience AcpCompactionAudience-design-a-main-plain -
MCAcpCompactionAudience AcpCompactionAudience-design-a-no-lister -
MCAcpCompactionAudience AcpCompactionAudience-design-b PlainGetsExactlyOneDone
MCAcpCompactionAudience AcpCompactionAudience-design-b-ideal -
MCAcpCompactionAudience AcpCompactionAudience-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
MCAcpCompactionAudience AcpCompactionAudience-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
MCAcpJoin MCAcpJoin -
MCAcpJoin AcpJoinToday temporal
MCAcpJoin AcpJoin-early-answer AnswerFirst
MCAcpJoin AcpJoin-early-answer-resume AnswerFirst
MCAcpJoin AcpJoin-early-answer-resume-others -
MCAcpJoin AcpJoin-early-answer-notice LoadSeesAll
MCAcpJoin AcpJoin-witness-listed WitnessListed
MCAcpJoin AcpJoin-held-replay NoWriteUnderHold
MCAcpJoin AcpJoin-write-under-hold NoWriteUnderHold
MCAcpJoin AcpJoin-write-under-hold-others -
MCAcpJoin AcpJoin-listed-after-replay EachFrameOnceInOrder
MCAcpJoin AcpJoin-listed-after-replay-others -
MCAcpJoin AcpJoin-outbox-no-cap OutboxBounded
MCAcpJoin AcpJoin-outbox-no-cap-others -
MCAcpJoin AcpJoin-joiner-shared-filter OwnVersion
MCAcpJoin AcpJoin-joiner-shared-filter-others -
MCAcpSessionReaders MCAcpSessionReaders -
MCAcpSessionReaders AcpSessionReadersToday AtMostOneWorker
MCAcpSessionReaders AcpSessionReaders-mutant-free-at-conn-end NoProviderListReadAfterFree
MCAcpSessionReaders AcpSessionReaders-mutant-free-at-conn-end-others -
MCAcpSharedInput MCAcpSharedInput -
MCAcpSharedInput AcpSharedInputToday temporal
AcpSessionStaysOpen current-stays-open StaysOpenWhileMember
AcpSessionStaysOpen current-one-main OneMainInJoinOrder
AcpSessionStaysOpen current-denied DeniedOnlyWhenNoMember
AcpSessionStaysOpen design-a -
AcpSessionStaysOpen design-b -
AcpSessionStaysOpen mutant-a-captured NoDanglingClient
AcpSessionStaysOpen mutant-a-newest OneMainInJoinOrder
AcpSessionStaysOpen mutant-a-free NoDanglingClient
AcpSessionStaysOpen mutant-a-close-cancels-others LeaveAffectsOnlyOwnInput
AcpSessionStaysOpen mutant-b-free NoDanglingClient
AcpSessionStaysOpen mutant-b-free-freed SessionFreedWhenIdle
AcpSessionStaysOpen mutant-b-exit-early NoExitWhileServing
AcpSessionStaysOpen mutant-b-join-withdraws LastKeepQueueRuns
AcpSessionStaysOpen mutant-close-cancels-others LeaveAffectsOnlyOwnInput
AcpSessionStaysOpen mutant-leave-keeps-queue LeftInputNeverRuns
AcpSessionStaysOpen mutant-mode-any MainChangesModeOnly
AcpSessionStaysOpen mutant-last-no-cancel LastLeaverRule
AcpSessionStaysOpen mutant-b-holder-keeps-open LastHolderCloses
AcpSessionStaysOpen mutant-b-stale-close StaysOpenWhileMember
AcpSessionStaysOpen mutant-b-left-turn-runs LastLeaveStopsUnkeptTurn
AcpSessionStaysOpen mutant-b-left-turn-runs-others -
AcpSessionStaysOpen mutant-b-last-close-keeps-left-work LastCloseEndsQueuedWork
AcpSessionStaysOpen mutant-b-last-close-keeps-left-work-others -
AcpSessionStaysOpen mutant-b-stale-follows LastInputEndKeepsQueue
AcpSessionStaysOpen mutant-b-stale-follows-others -
AcpSessionStaysOpen mutant-b-wait-no-recheck StaysOpenWhileMember
AcpSessionStaysOpen mutant-b-last-stops-kept LastInputEndKeepsKeptTurn
AcpSessionStaysOpen mutant-b-last-stops-kept-others -
AcpSessionStaysOpen mutant-b-stop-kept-queued LastInputEndKeepsKeptTurn
AcpSessionStaysOpen mutant-b-stop-kept-queued-others -
AcpSessionStaysOpen mutant-b-keep-carries-kept LastLeaveStopsUnkeptTurn
AcpSessionStaysOpen mutant-b-keep-carries-kept-others -
AcpSessionStaysOpen mutant-b-keep-carries-unkept LastInputEndKeepsKeptTurn
AcpSessionStaysOpen mutant-b-keep-carries-unkept-others -
AcpSessionStaysOpen mutant-b-stale-holders LastHolderCloses
AcpSessionStaysOpen mutant-b-join-while-closing NoJoinWhileClosing
AcpSessionStaysOpen mutant-b-join-while-closing-keep LastKeepQueueRuns
AcpSessionStaysOpen mutant-b-join-while-closing-others -
AcpSessionStaysOpen simulate-ideal-a simulate -simulate num=20000 -depth 20 -seed 1
AcpSessionStaysOpen simulate-nonideal-a simulate -simulate num=20000 -depth 20 -seed 1
AcpSessionStaysOpen simulate-ideal-b simulate -simulate num=20000 -depth 20 -seed 1
AcpSessionStaysOpen simulate-nonideal-b simulate -simulate num=20000 -depth 20 -seed 1
AcpApprovals approvals-design-a -
AcpApprovals approvals-design-b -
AcpApprovals approvals-current-fanout EveryClientGetsQuestion
AcpApprovals approvals-current-reask NoReAsk
AcpApprovals approvals-current-sender-always OnlySenderAlways
AcpApprovals approvals-mutant-a-always-anyone OnlySenderAlways
AcpApprovals approvals-mutant-a-second-answer DecisionStable
AcpApprovals approvals-mutant-a-no-cancel OthersTold
AcpApprovals approvals-mutant-a-reask NoReAsk
AcpApprovals approvals-mutant-a-joiner-misses EveryClientGetsQuestion
AcpApprovals approvals-mutant-a-no-deny-last DeniedWhenNoClient
AcpApprovals approvals-mutant-a-foreign-id WinnerHadRequest
AcpApprovals approvals-mutant-a-write-after OthersTold
AcpApprovals approvals-mutant-a-follower-dropped ValidAnswerNotRefused
AcpApprovals approvals-mutant-b-host-collide IdsDistinct
AcpApprovals approvals-simulate-ideal-a simulate -simulate num=20000 -depth 20 -seed 1
AcpApprovals approvals-simulate-nonideal-a simulate -simulate num=20000 -depth 20 -seed 1
AcpApprovals approvals-simulate-ideal-b simulate -simulate num=20000 -depth 20 -seed 1
AcpApprovals approvals-simulate-nonideal-b simulate -simulate num=20000 -depth 20 -seed 1
AcpApprovals approvals-witness-follower NoFollowerWin
AcpApprovals approvals-witness-always NoAlwaysWin
AcpApprovals approvals-single-a -
AcpApprovals approvals-single-b -
EOF
if [ "$ci" = false ]; then
cat <<'EOF'
MCAcpCompactionAudience AcpCompactionAudience-current-gate OnlyListingGetsUpdates
MCAcpCompactionAudience AcpCompactionAudience-current-no-done PlainGetsExactlyOneDone
MCAcpCompactionAudience AcpCompactionAudience-current-no-done-plain-only PlainGetsExactlyOneDone
MCAcpCompactionAudience AcpCompactionAudience-mutant-gate-per-session OnlyListingGetsUpdates
MCAcpCompactionAudience AcpCompactionAudience-mutant-replay-to-plain OnlyListingGetsUpdates
MCAcpCompactionAudience AcpCompactionAudience-mutant-done-to-listing ListingGetsNoDone
MCAcpCompactionAudience AcpCompactionAudience-mutant-two-done PlainGetsExactlyOneDone
MCAcpCompactionAudience AcpCompactionAudience-mutant-end-before-progress ProgressThenEnd
MCAcpCompactionAudience AcpCompactionAudience-mutant-drop-progress ListingGetsProgress
MCAcpCompactionAudience AcpCompactionAudience-mutant-drop-end ListingGetsEnd
MCAcpCompactionAudience AcpCompactionAudience-mutant-drop-done ExactlyOneEndOrDone
MCAcpCompactionAudience AcpCompactionAudience-mutant-stall-end temporal
MCAcpCompactionAudience AcpCompactionAudience-mutant-failover-resend OnlyListingGetsUpdates
MCAcpCompactionAudience AcpCompactionAudience-mutant-no-replay-after-end JoinerSeesSameAsPresent
EOF
fi
}

configs() {
    config_lines | awk 'NF && $1 !~ /^#/'
}

# The --ci drivers: each driver.ts in ../drivers/acp/, by its folder's name, and the TUI
# leader's join.ts and publish.ts, by their path without .ts, so a joiner of a TUI-led
# session is checked on every ACP change too (R-later-carry (b)).
drivers() {
    for driver in ../drivers/acp/*/driver.ts; do
        name=${driver#../drivers/acp/}
        echo "${name%/driver.ts}"
    done
    echo tui_leader/join
    echo tui_leader/publish
}

# The file a driver name runs: <name>/driver.ts, or <name>.ts for a name with a folder.
driver_path() {
    case "$1" in
    */*) echo "../drivers/acp/$1.ts" ;;
    *) echo "../drivers/acp/$1/driver.ts" ;;
    esac
}

# Prints "<shard> config <spec> <config> <expect> [flags]" for each config and
# "<shard> driver <name>" for each driver, from ci-shards.txt. Exits 2 when a
# name has two shards, names nothing that --ci runs, or has no such shard.
assign() {
    work=$(mktemp -d "${TMPDIR:-/tmp}/fx-tla-acp-shards.XXXXXX")
    configs >"$work/configs"
    drivers >"$work/drivers"
    awk '
        FILENAME == ARGV[1] {
            sub(/#.*/, "")
            if (NF == 0) next
            if ($1 == "shards") { count = $2; next }
            if ($1 == "default") { fallback = $2; next }
            key = $2 " " $3
            if (key in shard) {
                printf "check.sh: ci-shards.txt names %s in shard %s and in shard %s\n", key, shard[key], $1 > "/dev/stderr"
                bad = 1
            }
            shard[key] = $1
            next
        }
        FILENAME == ARGV[2] { key = "spec " $1; line = $0; kind = "config" }
        FILENAME == ARGV[3] { key = "driver " $1; line = $1; kind = "driver" }
        {
            used[key] = 1
            print ((key in shard) ? shard[key] : fallback), kind, line
        }
        END {
            if (count !~ /^[1-9][0-9]*$/ || fallback !~ /^[1-9][0-9]*$/ || fallback > count) {
                print "check.sh: ci-shards.txt needs \"shards N\" and \"default K\" with 1 <= K <= N" > "/dev/stderr"
                bad = 1
            }
            for (key in shard) {
                if (!(key in used)) {
                    printf "check.sh: ci-shards.txt names %s, which --ci does not run\n", key > "/dev/stderr"
                    bad = 1
                }
                if (shard[key] !~ /^[1-9][0-9]*$/ || shard[key] > count) {
                    printf "check.sh: ci-shards.txt puts %s in shard %s, but there are %s\n", key, shard[key], count > "/dev/stderr"
                    bad = 1
                }
            }
            exit bad ? 2 : 0
        }
    ' ci-shards.txt "$work/configs" "$work/drivers" >"$work/assigned" || {
        rm -rf "$work"
        exit 2
    }
    cat "$work/assigned"
    rm -rf "$work"
}

if [ "$list_shards" = true ]; then
    assigned=$(assign) || exit 2
    printf '%s\n' "$assigned" | awk '{ print $1, $2, ($2 == "config" ? $3 " " $4 : $3) }'
    exit 0
fi

want=""
if [ "$sharded" = true ]; then
    count=$(awk '$1 == "shards" { print $2 }' ci-shards.txt)
    case "$shard" in
    */*) want=${shard%%/*} total=${shard#*/} ;;
    *) want="" total="" ;;
    esac
    case "$want$total" in
    '' | *[!0-9]*) want=0 ;;
    esac
    if [ "${total:-}" != "$count" ] || [ "$want" -lt 1 ] || [ "$want" -gt "$count" ]; then
        echo "check.sh: --shard $shard: ci-shards.txt has $count shards, so give K/$count with 1 <= K <= $count" >&2
        exit 2
    fi
    selected=$(assign) || exit 2
    selected=$(printf '%s\n' "$selected" | awk -v k="$want" '$1 == k { $1 = ""; sub(/^ /, ""); print }')
else
    selected=$( (configs | sed 's/^/config /'; [ "$ci" = false ] || drivers | sed 's/^/driver /') )
fi

if [ "$list" = true ]; then
    printf '%s\n' "$selected" | awk 'NF { print $1, ($1 == "config" ? $2 " " $3 : $2) }'
    exit 0
fi

status=0
printf '%s\n' "$selected" | awk '$1 == "config" { $1 = ""; sub(/^ /, ""); print }' | tlc_verdicts "$@" || status=1

if [ "$ci" = true ]; then
    for name in $(printf '%s\n' "$selected" | awk '$1 == "driver" { print $2 }'); do
        driver=$(driver_path "$name")
        echo "driver ${driver#../drivers/acp/}"
        if ! bun "$driver"; then
            echo "FAIL  ${driver#../drivers/acp/}"
            status=1
        fi
    done
fi
exit "$status"
