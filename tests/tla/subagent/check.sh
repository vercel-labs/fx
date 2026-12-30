#!/bin/sh
# Model-check main's messages into its subagents' running turns
# (Owner.steer in src/core/subagent/managed_owner.zig) with TLC and require
# each config's expected verdict.
#
# StopMessage models main's stop and its next messages to a subagent
# (Runtime.stopChild and the message path in tool_host.zig, and the subagent
# group in src/core/agent/runtime/parallel_execution.zig). stop-message.cfg and
# stop-message-deep.cfg are the design and must pass, with every rule.
# stop-message-today.cfg, -today-order.cfg, -today-loss.cfg and
# -today-start.cfg are fx before it, one defect each. Each
# stop-message-mutation-*.cfg plants one defect. A defect can break more than
# one rule at about the same depth, so each of these configs checks only the
# rule named for it:
#
#   refuse-ending        a message to a stopped, ending turn is refused        RefusedOnlyWhenClosing
#   no-order             a step's calls to one subagent run in any order        StopRunsFirst
#   uncounted            a stop's answer leaves out the unread messages         NoSilentLoss
#   join-user-ending     a message joins a turn the user stopped                NoSilentLoss
#   read-after-stop      a stopped turn still reads messages                    CountedNeverRead
#   drop-waiting-at-end  the stopped turn's end drops the waiting messages      NoSilentLoss
#   queue-closing        a message to a closing subagent waits, and goes with it  NoSilentLoss
#   unmark-early         a closed subagent whose work ended is unmarked until its
#                        close is written, and takes a message that goes with it  ClosingHoldsNothing
#   gap-blind            a stop or close after a work ended, before its slot goes
#                        on, answers as for a running turn and acts on nothing   GapStopHonest
#   leftover-gap         a stop of a turn that ended, whose slot kept its unread
#                        messages, reaches nothing: the hook queues them and
#                        they run after the stop                                StopHoldsForQueued
#   leftover-uncounted   a stop or close of such a turn drops the kept
#                        messages and does not count them                       NoSilentLoss
#   close-leaves-kept    a close of such a turn leaves the kept messages with
#                        the closing subagent                                   ClosingHoldsNoKept
#   gap-uncounted        a stop or close of the work the host chose, before its
#                        turn begins, drops its messages and counts none        NoSilentLoss
#   stale-unstarted      a chosen work fails before its turn begins and the
#                        slot still counts its messages as unstarted, so a stop
#                        or close after it counts them again                    UnstartedGone
#   recount              a stop or close of a turn that is already ending counts
#                        again the unread messages the stop before it counted   CountedOnce
#   start-next-turn      a message to a starting turn waits for the next one    JoinsStartingWork
#   note-after-take      the idle note is decided after the next turn took the
#                        waiting messages, so it says idle while a turn starts   IdleNoteHonest
#   names-busy           a new subagent's start names every other open one      NamesTheIdle
#   no-cap               a subagent's turn is continued past the hook's cap     ContinueCapped
#
# stop-message-before-idle.cfg and -before-names.cfg are fx before the idle
# note: no report says its subagent is idle, and no start names any.
#
# StopMessageTrace.tla checks runs of the built fx binary against it;
# tests/tla/drivers/subagent/stop-message.test.ts runs it.
#
# The SteerQueue configs:
#
# steer-queue.cfg, steer-queue-deep.cfg and steer-queue-rules.cfg are the
# design and must pass. The deep one asks nothing of the report rule, so it
# checks the queue with three subagents; steer-queue-rules.cfg checks every
# report rule.
# steer-queue-today.cfg is fx before it: one list for every subagent, with
# settled entries counted and kept until the same subagent starts again, and
# steer-queue-today-close.cfg its second defect, a closed subagent's entries
# kept (both are reached at the same depth, so each config checks one). Each
# steer-queue-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   global-waiting   unread messages counted across every subagent  RefusedOnlyWhenFull
#   settled-count    a subagent's read messages still counted       RefusedOnlyWhenFull
#   off-by-one       a subagent refused one message early           RefusedOnlyWhenFull
#   no-limit         no limit at all                                WaitingBounded
#   no-start-prune   a new work keeps the last work's entries      EntriesFromThisWork
#   no-close-forget  a closed subagent keeps its entries            ClosedHoldsNothing
#   accept-keeps-rule  an accepted message leaves the report rule as it was
#                                                                   AcceptedSetsRule
#   restart-default  a restart gives every subagent the default report rule
#                                                                   IdleRuleLogged
#   queue-sets-idle-rule  a message that waits while no work runs sets the
#                    report rule, which no line writes              IdleRuleLogged
#   replay-sets-rule  a replayed call of a waiting message sets its rule again
#                                                                   ReplayChangesNothing
#   settle-drops-queued-rule  the work waiting messages start runs under the
#                    old rule                                       AcceptedSetsRule
#
# steer-queue-today-rule-refusal.cfg and -today-rule-restart.cfg are fx before
# the report rule fixes: a refused message set the rule, and only
# a spawn line wrote it, so a restart lost a rule a message changed while the
# subagent worked.
#
# SteerQueueTrace.tla checks runs of the built fx binary against the model;
# tests/tla/drivers/subagent/driver.ts runs it.
#
# The QuietRelay configs:
#
# QuietRelay models fx's note to a parent when its subagent's shell command
# crosses the quiet limit (noteChildQuiet in tool_host.zig, raised by
# agent_adapter.zig and app_worker_runtime.zig), and the parent's wait that
# the note wakes. quiet-relay.cfg and quiet-relay-deep.cfg are the design and
# must pass. Each quiet-relay-mutation-*.cfg plants one defect, and the rule it
# names must catch it:
#
#   relay-late-notice   a later notice in the same spell is relayed     OnePerSpell
#   relay-after-close   a note for a closed subagent is posted          NoRelayAfterClose
#   relay-report-never  a note for report="never" is posted             NoRelayWhenReportNever
#   relay-user-turn     a note for started_by="user" is posted          NoRelayOnUserTurn
#   relay-active        a note for an active command is posted          NoRelayWhileActive
#   silent-drop         a note the full mailbox refuses is not logged   EveryCrossingAccounted
#   no-cap             a note is posted past the mailbox bound         MailboxBounded
#   check-first        the wait checks the mailbox before it registers NoSleepOnMail
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh steer-queue steer-queue-mutation-no-start-prune
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
#
# The MainMail configs:
#
# MainMail models how a subagent's report or message reaches main
# (postMailWith, takeSteeringBoundaryIntoInner and finishProcessing in
# src/core/agent/worker_runtime.zig, runAskTurn in src/core/cli/cli_ask.zig)
# and what wait says about it (Runtime.waitForMail in tool_host.zig).
# main-mail.cfg is the design where turns take mail, the app and fx ask;
# main-mail-acp.cfg is ACP, whose turns never do. Both must pass.
# main-mail-today.cfg is fx ask before it: no turn takes mail, so a report
# that reached an open turn waits for the next one. main-mail-today-acp.cfg
# is ACP before it: wait says the report follows. Each
# main-mail-mutation-*.cfg plants one defect:
#
#   wait-always-follows  wait says it follows whatever the mail does   WaitHonest
#   lost-at-finish       a finished turn drops the mail left for it    NoneLost
#   close-with-mail      a final boundary closes with mail unread      JoinsOpenTurn
#   hangup-next-turn     the loop starts a turn after the terminal hung up  NoTurnAfterHangUp
#
# main-mail-hangup.cfg is fx ask with the terminal hang-up: a tool question
# that finds it gone starts no turn after it (`HangUp`, `NoTurnAfterHangUp`).
#
# main-mail-commit.cfg is the design where the host commits a finished turn
# in a step of its own, as the app's main loop does: mail that missed the
# turn waits for the commit (the worker's commit gate) unless the gate
# gives up, and the gate never waits for a commit that is not coming. Two
# more planted defects, each caught by the rule named for it:
#
#   no-gate              the next turn starts before the commit              CommitBeforeNextTurn
#   stuck-gate           a commit leaves the gate's count as it was          GateNeverStuck
#   drop-unacknowledged  a finish the loop drops unsaved (a cancel, a            GateNeverStuck
#                        session switch) leaves the count as it was
#   compact-first        a compaction is saved before an earlier finish's commit  CommitBeforeCompaction
#
# main-mail-cooperative.cfg is the browser terminal, whose turn saves its
# compaction on its own stack: it holds the save until no finish waits, and
# must pass. publish-at-once, the browser terminal before that hold, saves at
# once and must break CommitBeforeCompaction. main-mail-cooperative-pacer.cfg
# adds paced text that holds a finish's commit while the save waits, with the
# host's steps fair: the pulse reveals it, so the liveness rule PacerAdvances
# must hold. pulse-no-tick, a pulse that reveals no paced text, must break it.
# The browser terminal also runs the commit gate, and saves each piece of a
# running turn on its stack behind every waiting finish, as its compaction:
#
#   cooperative-no-gate  the next turn starts without the gate             CommitBeforeNextTurn
#   piece-at-once        a turn's piece is saved with a finish waiting     PieceAfterCommit
#
# tests/tla/drivers/subagent/main-mail.test.ts checks runs of the built fx
# against it (MainMailTrace.tla) where turns commit as they finish, as in
# fx ask and ACP.
#
# main-mail-handoff.cfg is the design where the host hands a subagent's mail
# to its main loop before the worker's queue, as the app does
# (postDelivery and deliverReports in src/core/app/app_agents_runtime.zig).
# A reply that ends empty is followed by a check that first waits, at most a
# bound, for mail in that hand-off (wait_for_handoff_mail), so the mail takes
# the nudge's place, and it ends at once when older work keeps mail out of the
# turn. Three more planted defects:
#
#   nudge-blind          an empty reply's check ignores the hand-off        NoNudgeWithMail
#   unbounded-wait       the worker waits for the hand-off with no bound    WaitBounded
#   wait-behind          the worker keeps waiting for mail that older work    NoPointlessWait
#                        keeps out of the turn
#
# The WaitNudge configs:
#
# WaitNudge models main's wait against subagent works that end with nothing
# to post (Runtime.waitForMail, workEnded, nudgeWaiter in tool_host.zig, and
# WorkerRuntime.waitForPostOrNudge): wait always returns, so TLC never reaches
# a blocked wait that nothing can wake (a deadlock). wait-nudge.cfg is the
# design and must pass. wait-nudge-today.cfg is fx before it: the end nudged
# before it cleared the busy flag, so a wait that began in between blocked for
# good. wait-nudge-mutation-check-first.cfg plants one defect, a wait that
# reads the busy flags before it registers. Both must reach a deadlock. No
# trace driver runs fx along it: the inline tests in tool_host.zig and
# "a wait that starts as a subagent's work ends with nothing to report still
# returns" in tests/e2e/gateway-stream-lifecycle.test.ts hold fx in the gap.
#
# The TurnStop configs:
#
# TurnStop models every cancel of a subagent's turns on the child's own
# agent, whose one worker runs the parent's works' turns among the person's
# turns and its own child's reports: the work's start (hostedTurnBegins and
# hostedPromptNamed in managed_owner.zig), the parent's stop and close
# (stopHostedTurn, stopTurnWorkLocked in tool_host.zig), the slot's wait for
# the run (waitForCompletion in app_agents_runtime.zig), the person's Esc, the
# worker's take and end (cancelRunningTurn and stopTurn in
# src/core/agent/worker_runtime.zig), the loop's commit, the session's cancel
# marker and log turn (Session.turnBegins and TurnMarks), the screen's "Cancelled"
# (finishCancelNotice in app_worker_runtime.zig), and a crash.
# turn-stop.cfg is the design and must pass, and turn-stop-simulate.cfg walks
# it at random. Each turn-stop-current-*.cfg is fx before a fix,
# and each turn-stop-mutation-*.cfg plants one defect; the rule each
# names must catch it:
#
#   current-untargeted-poll  the slot's wait cancels whatever turn runs while
#                            the work's stop flag is set                    StopOnlyItsTurn
#   current-split-stop       the stop reads that its turn runs, lets go of
#                            the lock, then cancels the turn that runs then  StopOnlyItsTurn
#   current-stale-label      the next turn continues a log turn a failed
#                            commit left open, so its mark names the turn
#                            before                                          SyncedMarkNamesItsTurn
#   mutation-counted         earlier fx: a stop latches "the next turn" by a
#                            count of turns begun, which a failed start
#                            leaves armed                                    StopOnlyItsTurn
#   mutation-counted-skips   the same: a turn queued ahead moves the count,
#                            so the stop cancels it and the work's own runs  StopReachesItsTurn
#   mutation-unlabeled-mark  earlier fx: one synced flag, so a later turn's
#                            mark settles an earlier turn whose end failed
#                            to save                                         ShownCancelKept
#
# No trace driver runs fx along it: the tests that name it in
# managed_owner.zig, tool_host.zig, worker_runtime.zig and
# app_worker_runtime.zig hold fx at each step.
#
# The ParentApproval configs:
#
# ParentApproval models a subagent's approval request reaching main and main
# answering it (requestChildPermission and registerApproval in
# src/core/subagent/execution.zig, noteChildApproval and answerApproval in
# tool_host.zig, the registry in approval_registry.zig, awaitMailOrQuiet and
# the fx ask loop in src/core/cli/cli_ask.zig). The request is registered
# before its note is posted, and the mark that counts it noted runs only after
# the post returned; a failed post refuses it at once. `PostNote` and
# `MarkNoted` are separate because the ask loop can block between them
# (`Block`), and only the mark's wake (or the loop's 50 ms re-check, `Wake`)
# lets it look at the fallback again. approve runs the exact call through
# main's own check, and fx ask's fallback refuses the waiting requests once
# main is idle with no mail and the loop is not blocked. parent-approval.cfg
# is the design and must pass. parent-approval-today.cfg is fx before this
# change: no note and no approve, so a waiting request is never answered,
# which TLC reports as a deadlock. Each parent-approval-mutation-*.cfg plants
# one defect, and the rule or deadlock named for it must catch it:
#
#   final-answer  approve resolves allowed without main's check      Authority
#   note-first    the note is posted before the request is
#                 registered                                         NoLostApprove
#   early-stall   the fallback counts a request that is not yet
#                 noted                                              FallbackOnlyAfterSeen
#   no-fallback   no fallback: a waiting request stays unanswered    deadlock
#   note-lost     a failed note leaves the request registered
#                 and waiting                                        deadlock
#   no-nudge      the mark does not wake the blocked loop, so a
#                 request noted after the loop looked is never
#                 answered                                           deadlock
#   refuse-first  main's stop refuses the request before it cancels
#                 the subagent's turn, as fx did before, so the
#                 subagent can save the call as refused              StopSavesCancelled
#   reload-cancel-first
#                 ACP reload cancels the prompt and denies pending
#                 approvals before interruptApprovalWaits stops the
#                 waiting children                                   ReloadStopsWaiting
#
# No trace driver runs fx along it yet. The inline tests "a stop cancels the
# child's turn before it refuses the request the child waits on" and "a close
# cancels the child's turn ..." in tool_host.zig hold fx between the stop's two
# steps.
#
# The QuestionRoute configs:
#
# QuestionRoute models where a subagent's question goes (ask_user_question in
# src/tools/agent/ask_user_question.zig, posted as the child's own message by
# messageParent in tool_host.zig): to its parent, never the user. The parent
# answers with a message back, relays it to its own parent, or, as main, asks
# the user in its own box, with a nested child, a parent busy in a long tool,
# Esc on the box, a stopped turn, a closed child, and a full mailbox.
# question-route.cfg and question-route-deep.cfg are the design and must pass.
# question-route-today.cfg is fx before it: the child's question opens a box
# on the user's screen. Each question-route-mutation-*.cfg plants one defect,
# and the rule it names must catch it:
#
#   route-to-main     a grandchild's question goes to main            QuestionsGoUp
#   wrong-child       an answer goes to another open child             AnswersReachAsker
#   silent-drop       a question fx cannot post is not read back       NoSilentLoss
#   no-cap            a question is posted past the mailbox bound      MailboxBounded
#   mail-after-close  a closed child keeps its mail                    ClosedHoldsNothing
#   idle-only         mail reaches only an idle parent, so a busy one
#                     never reads the question                        temporal
#
# QuestionRouteTrace.tla checks runs of the built fx against it;
# tests/tla/drivers/subagent/question-route.test.ts runs them.
#
# The MonitorWake configs:
#
# MonitorWake models a subagent's own monitors: which agent an event wakes,
# when the parent hears of it (reports.reportable), and what the parent's
# stop, a close, and a restart leave (app_monitor_runtime.zig).
# monitor-wake.cfg is the design and must pass. Each
# monitor-wake-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   report-each      every event's turn reports to the parent    QuietWhileWatching
#   opener-decides   the report is ruled out as the turn starts  EndNotLost
#   user-keeps-end   an end that joined the person's turn        EndNotLost
#   kid-swallowed    an event's turn hides a joined report       KidPassedOn
#   quiet-failure    a failed silent turn is not reported        FailureReported
#   stop-keeps-mon   the parent's stop leaves the monitors       StopEndsWatching
#   stop-keeps-mail  it leaves their waiting events              StopEndsWatching
#   mark-once        the mark clears while the turn still ends   StoppedTurnLeavesNone
#   close-keeps-rec  a close leaves the saved record             ClosedWatchesNothing
#   resume-forgets   a restart starts none of them again         RecordMatches

set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SteerQueue steer-queue -
SteerQueue steer-queue-deep -
SteerQueue steer-queue-rules -
SteerQueue steer-queue-today RefusedOnlyWhenFull
SteerQueue steer-queue-today-close ClosedHoldsNothing
SteerQueue steer-queue-mutation-global-waiting RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-settled-count RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-off-by-one RefusedOnlyWhenFull
SteerQueue steer-queue-mutation-no-limit WaitingBounded
SteerQueue steer-queue-mutation-no-start-prune EntriesFromThisWork
SteerQueue steer-queue-mutation-no-close-forget ClosedHoldsNothing
SteerQueue steer-queue-today-rule-refusal RefusalChangesNothing
SteerQueue steer-queue-today-rule-restart IdleRuleLogged
SteerQueue steer-queue-mutation-accept-keeps-rule AcceptedSetsRule
SteerQueue steer-queue-mutation-restart-default IdleRuleLogged
SteerQueue steer-queue-mutation-queue-sets-idle-rule IdleRuleLogged
SteerQueue steer-queue-mutation-replay-sets-rule ReplayChangesNothing
SteerQueue steer-queue-mutation-settle-drops-queued-rule AcceptedSetsRule
StopMessage stop-message -
StopMessage stop-message-deep -
StopMessage stop-message-today RefusedOnlyWhenClosing
StopMessage stop-message-today-order StopRunsFirst
StopMessage stop-message-today-loss NoSilentLoss
StopMessage stop-message-today-start JoinsStartingWork
StopMessage stop-message-mutation-refuse-ending RefusedOnlyWhenClosing
StopMessage stop-message-mutation-no-order StopRunsFirst
StopMessage stop-message-mutation-uncounted NoSilentLoss
StopMessage stop-message-mutation-join-user-ending NoSilentLoss
StopMessage stop-message-mutation-read-after-stop CountedNeverRead
StopMessage stop-message-mutation-drop-waiting-at-end NoSilentLoss
StopMessage stop-message-mutation-queue-closing NoSilentLoss
StopMessage stop-message-mutation-unmark-early ClosingHoldsNothing
StopMessage stop-message-mutation-gap-blind GapStopHonest
StopMessage stop-message-mutation-leftover-gap StopHoldsForQueued
StopMessage stop-message-mutation-leftover-uncounted NoSilentLoss
StopMessage stop-message-mutation-close-leaves-kept ClosingHoldsNoKept
StopMessage stop-message-mutation-gap-uncounted NoSilentLoss
StopMessage stop-message-mutation-stale-unstarted UnstartedGone
StopMessage stop-message-mutation-recount CountedOnce
StopMessage stop-message-mutation-start-next-turn JoinsStartingWork
StopMessage stop-message-before-idle IdleNoteHonest
StopMessage stop-message-before-names NamesTheIdle
StopMessage stop-message-mutation-note-after-take IdleNoteHonest
StopMessage stop-message-mutation-names-busy NamesTheIdle
StopMessage stop-message-mutation-no-cap ContinueCapped
MainMail main-mail -
MainMail main-mail-acp -
MainMail main-mail-today JoinsOpenTurn
MainMail main-mail-today-acp WaitHonest
MainMail main-mail-mutation-wait-always-follows WaitHonest
MainMail main-mail-mutation-lost-at-finish NoneLost
MainMail main-mail-mutation-close-with-mail JoinsOpenTurn
MainMail main-mail-commit -
MainMail main-mail-mutation-no-gate CommitBeforeNextTurn
MainMail main-mail-mutation-stuck-gate GateNeverStuck
MainMail main-mail-mutation-drop-unacknowledged GateNeverStuck
MainMail main-mail-mutation-compact-first CommitBeforeCompaction
MainMail main-mail-cooperative -
MainMail main-mail-mutation-publish-at-once CommitBeforeCompaction
MainMail main-mail-cooperative-pacer -
MainMail main-mail-mutation-pulse-no-tick temporal
MainMail main-mail-mutation-cooperative-no-gate CommitBeforeNextTurn
MainMail main-mail-mutation-piece-at-once PieceAfterCommit
MainMail main-mail-handoff -
MainMail main-mail-mutation-nudge-blind NoNudgeWithMail
MainMail main-mail-mutation-unbounded-wait WaitBounded
MainMail main-mail-mutation-wait-behind NoPointlessWait
MainMail main-mail-hangup -
MainMail main-mail-mutation-hangup-next-turn NoTurnAfterHangUp
QuietRelay quiet-relay -
QuietRelay quiet-relay-deep -
QuietRelay quiet-relay-mutation-relay-late-notice OnePerSpell
QuietRelay quiet-relay-mutation-relay-after-close NoRelayAfterClose
QuietRelay quiet-relay-mutation-relay-report-never NoRelayWhenReportNever
QuietRelay quiet-relay-mutation-relay-user-turn NoRelayOnUserTurn
QuietRelay quiet-relay-mutation-relay-active NoRelayWhileActive
QuietRelay quiet-relay-mutation-silent-drop EveryCrossingAccounted
QuietRelay quiet-relay-mutation-no-cap MailboxBounded
QuietRelay quiet-relay-mutation-check-first NoSleepOnMail
TurnStop turn-stop -
TurnStop turn-stop-simulate simulate -simulate num=20000 -depth 20 -seed 1
TurnStop turn-stop-current-untargeted-poll StopOnlyItsTurn
TurnStop turn-stop-current-split-stop StopOnlyItsTurn
TurnStop turn-stop-current-stale-label SyncedMarkNamesItsTurn
TurnStop turn-stop-mutation-counted StopOnlyItsTurn
TurnStop turn-stop-mutation-counted-skips StopReachesItsTurn
TurnStop turn-stop-mutation-unlabeled-mark ShownCancelKept
WaitNudge wait-nudge -
WaitNudge wait-nudge-today deadlock
WaitNudge wait-nudge-mutation-check-first deadlock
ParentApproval parent-approval -
ParentApproval parent-approval-acp -
ParentApproval parent-approval-today deadlock
ParentApproval parent-approval-mutation-final-answer Authority
ParentApproval parent-approval-mutation-note-first NoLostApprove
ParentApproval parent-approval-mutation-early-stall FallbackOnlyAfterSeen
ParentApproval parent-approval-mutation-no-fallback deadlock
ParentApproval parent-approval-mutation-note-lost deadlock
ParentApproval parent-approval-mutation-no-nudge deadlock
ParentApproval parent-approval-mutation-acp-no-ask temporal
ParentApproval parent-approval-mutation-refuse-first StopSavesCancelled
ParentApproval parent-approval-mutation-reload-cancel-first ReloadStopsWaiting
QuestionRoute question-route -
QuestionRoute question-route-deep -
QuestionRoute question-route-today NoChildAsksUser
QuestionRoute question-route-mutation-route-to-main QuestionsGoUp
QuestionRoute question-route-mutation-wrong-child AnswersReachAsker
QuestionRoute question-route-mutation-silent-drop NoSilentLoss
QuestionRoute question-route-mutation-no-cap MailboxBounded
QuestionRoute question-route-mutation-mail-after-close ClosedHoldsNothing
QuestionRoute question-route-mutation-idle-only temporal
# The TuiParentApproval configs:
# The trial (step 3b) and a must break: the trial breaks NoStaleLent (a lent
# copy outliving its wait), a breaks NoStalePrompt (the call frees its review).
# a2, b and c must pass; c is the code in this change (the prompt owns its
# copy, so NoStalePrompt holds by construction).
# lend_routed, free_anyway, note_typed, screen_worker and flag_left_behind each
# break the rule named on its row. screen_worker is a screen that cannot open,
# submitting its deny through the screen's own worker instead of the request's
# owner. flag_left_behind reads the mark that keeps a command's fx mcp call
# with the person from the kid's own prompt, which a lend empties.
# Two defects have no config because they cannot fail: no_withdraw (one request
# per kid) and b_note_keeps_prompt (b's free guard waits on the prompt).
# The simulate pair runs under ideal and non-ideal conditions.
#
TuiParentApproval tui-approval-current-trial NoStaleLent
TuiParentApproval tui-approval-design-a NoStalePrompt
TuiParentApproval tui-approval-design-a-person NoStalePrompt
TuiParentApproval tui-approval-design-a2 -
TuiParentApproval tui-approval-design-a2-person -
TuiParentApproval tui-approval-design-b -
TuiParentApproval tui-approval-design-c -
TuiParentApproval tui-approval-design-b-person -
TuiParentApproval tui-approval-mutant-lend-routed NoPersonPromptForParentRouted
TuiParentApproval tui-approval-mutant-free-anyway NoStalePrompt
TuiParentApproval tui-approval-mutant-note-typed TypedStaysWithPerson
TuiParentApproval tui-approval-mutant-screen-worker NoAnswerToNonOwner
TuiParentApproval tui-approval-mutant-flag-left-behind BlockedWhileShown
TuiParentApproval tui-approval-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
TuiParentApproval tui-approval-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
# The ViewWaits configs:
# ViewWaits models what a view shows for the person-only items in its tree
# (lendPrompt, settleLentQuestion and waitingNote in app_agents_runtime.zig;
# attach and stopSet; a child's question prompt and status row). It models
# approvals only as far as the one-item order needs them; their routing and
# their review memory stay in TuiParentApproval.tla.
#   design-a and design-b are the two designs and must pass every rule. A
#   copies the item into the view and settles a pass later; b projects it
#   from the child's live state and stores nothing.
#   current-e, current-b and current-model are today: kind E shows nothing,
#   kind B says "needs you" while its picker is shown, and its "Switch to
#   another model" reaches the screen's agent.
#   Each mutant plants one defect, and the rule named for it must catch it:
#     footer-blind      the footer counts every wait, shown or not
#                                                    FooterQuietForShown
#     route-screen      an action from a view goes to the screen's agent
#                                                    ActionReachesOwner
#     a-no-settle       design A never discards a stale copy  NoStaleShown
#     lend-under-alt    a lend while the alternate screen is owned
#                                                    HeldUnderAltScreen
#     two-shown         a view adds a second item instead of replacing
#                                                    OneAtATime
#     cross-tree        a view shows another tree's item   InstanceScope
#     note-content      the note carries the question text  NoSecretToModel
#     main-answers      main answers the item           MainOnlyTellsOrStops
#     view-only         the child's own screen cannot act  OwnScreenActable
#     row-as-wait       the view shows a status row that outlived its wait
#                                                   ShownOnlyWhileWaiting
#     lend-under-picker a view lends the card under the picker it opened
#                                                    CardYieldsToPicker
#     lend-before-queued  a view lends the card after the answer and before
#                       the worker queues the picker  CardYieldsToPicker
#     lend-under-own    a view lends the card under its own prompt, such as
#                       the sign-in a card's Sign in opens  OneAtATime
#     lend-under-hook   a view lends the card while a hook checks its pick
#                                                    CardYieldsToHeldPick
#     lend-beside-hook  a view lends another card beside a held pick
#                                            NothingLentBesideHeldPick
#     check-outlives-close  a child's hook check runs on after it closed
#                                                    HeldOnlyWhileOpen
#     stale-pick        a continue keeps its pick       OnceForTheWait
#     own-model-keeps-pick  the own-screen model does not beat an older pick
#                                                    LatestChoiceWins
#   The simulate pair runs under ideal and non-ideal conditions.
#
#   view-waits-held-deep is design A three passes deeper with two children,
#   deep enough for a held pick beside another child's wait.
#
#   view-waits-chart is the same design with one child in each tree, small enough
#   to draw every state as a chart.
ViewWaits view-waits-chart -
ViewWaits view-waits-design-a -
ViewWaits view-waits-design-b -
ViewWaits view-waits-held-deep -
ViewWaits view-waits-current-e ShownWhenFree
ViewWaits view-waits-current-b FooterQuietForShown
ViewWaits view-waits-current-model ActionReachesOwner
ViewWaits view-waits-mutant-footer-blind FooterQuietForShown
ViewWaits view-waits-mutant-route-screen ActionReachesOwner
ViewWaits view-waits-mutant-a-no-settle NoStaleShown
ViewWaits view-waits-mutant-lend-under-alt HeldUnderAltScreen
ViewWaits view-waits-mutant-two-shown OneAtATime
ViewWaits view-waits-mutant-cross-tree InstanceScope
ViewWaits view-waits-mutant-note-content NoSecretToModel
ViewWaits view-waits-mutant-main-answers MainOnlyTellsOrStops
ViewWaits view-waits-mutant-view-only OwnScreenActable
ViewWaits view-waits-mutant-row-as-wait ShownOnlyWhileWaiting
ViewWaits view-waits-mutant-lend-under-picker CardYieldsToPicker
ViewWaits view-waits-mutant-lend-before-queued CardYieldsToPicker
ViewWaits view-waits-mutant-lend-under-own OneAtATime
ViewWaits view-waits-mutant-lend-under-hook CardYieldsToHeldPick
ViewWaits view-waits-mutant-lend-beside-hook NothingLentBesideHeldPick
ViewWaits view-waits-mutant-check-outlives-close HeldOnlyWhileOpen
ViewWaits view-waits-mutant-stale-pick OnceForTheWait
ViewWaits view-waits-mutant-own-model-keeps-pick LatestChoiceWins
ViewWaits view-waits-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ViewWaits view-waits-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
MonitorWake monitor-wake -
MonitorWake monitor-wake-mutation-report-each QuietWhileWatching
MonitorWake monitor-wake-mutation-opener-decides EndNotLost
MonitorWake monitor-wake-mutation-user-keeps-end EndNotLost
MonitorWake monitor-wake-mutation-kid-swallowed KidPassedOn
MonitorWake monitor-wake-mutation-quiet-failure FailureReported
MonitorWake monitor-wake-mutation-stop-keeps-mon StopEndsWatching
MonitorWake monitor-wake-mutation-stop-keeps-mail StopEndsWatching
MonitorWake monitor-wake-mutation-mark-once StoppedTurnLeavesNone
MonitorWake monitor-wake-mutation-close-keeps-rec ClosedWatchesNothing
MonitorWake monitor-wake-mutation-resume-forgets RecordMatches
VERDICTS
