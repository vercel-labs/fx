#!/bin/sh
# Model-check compaction for providers that bind reasoning to its prefix,
# and require each config's expected verdict.
#
# provider-compaction.cfg and provider-compaction-deep.cfg are the design:
# the provider writes the summary block, the newest turns stay unchanged
# after it or, when the running turn alone does not fit, its first message
# follows a block over everything; a failed provider compaction falls back
# to fx's summary with the same turns after it, each step whose reasoning
# a provider binds as text (AsText). They must pass.
#
#   today                          fx's summary with bound turns kept raw         NoDroppedReasoning
#   mutation-fallback-keeps        the fallback keeps turns or steps with their
#                                  reasoning                                     NoDroppedReasoning
#   mutation-switch-sends-block    a switched-to model gets the old block        Readable
#   mutation-whole-forgets-task    the whole-turn compaction drops its message   TaskKept
#   mutation-keeps-foreign-reasoning  another model's steps keep their reasoning
#                                  after a block                                 NoDroppedReasoning
#   mutation-kept-redecide         a commit decides the kept turns' updates
#                                  again                                         FinishedUpdatesStay
#   mutation-ignores-block         a turn decides as if a block kept the effort
#                                  its turns set                                 RunsAsAsked
#   mutation-pick-keeps-decision   a model picked with another effort for a
#                                  refused request keeps the old update          RunsAsAsked
#   mutation-summary-keeps-bound   fx's summary on a model with no bound reasoning
#                                  keeps another model's bound turns raw          NoDroppedReasoning
#   mutation-resend-drops-more     a compaction request sent again without its
#                                  updates also drops an earlier message           NoDroppedReasoning
#   mutation-drop-keeps-kept       a block the provider refused is swapped for
#                                  its text with the items after it raw           NoDroppedReasoning
#
# provider-compaction-effort.cfg is the design with effort changes between
# turns (D106): each turn saves the update it decided, and a turn whose first
# request compacts with none of its steps kept decides again. Update messages
# bind no reasoning (measured live, round 12), so a compaction request that a
# fallback refuses for its updates goes once more without them.
# provider-compaction-effort-switch.cfg checks it across model switches,
# including a model picked with an effort for a refused request before any
# step of its turn, which decides again (PickBeforeReply).
#
# provider-compaction-unbound.cfg adds such a model, u1, to the design: its
# summaries keep the newest turns, m1's steps among them as text. It
# must pass.
#
# provider-compaction-refold.cfg resumes sessions an older fx saved with m1's
# turns kept raw after its own summary, the steps of the turn running then
# among them: the next turn summarizes them again before its first request.
# It must pass; mutation-refold-keeps-bound, a repair that leaves them raw,
# mutation-refold-misses-open-turn, a resume that does not count the running
# turn's kept steps, and mutation-blocked-refold-sends, a turn that sends its
# step after a PreCompact hook blocked the repair, must violate SentAfterRead.
#
# provider-compaction-refold-effort.cfg runs the same with two efforts: the
# repair drops the summarized turns' updates and the turn decides again, so
# it must pass RunsAsAsked and FinishedUpdatesStay too.
#
# compaction-cancel.cfg is a turn whose first request compacts while the
# person cancels it or fx crashes (CompactionCancel.tla), on the Gateway or
# on a provider whose build does not look at the cancel: the turn is saved
# as it starts, a finished summary is kept, each attempt looks at the
# cancel before it builds, a build that sees it goes back to that check,
# and every cancel ends the turn as interrupted and its request as
# cancelled, never failed. It must pass.
#
#   compaction-cancel-today                     fx before it                  FinishedKept
#   compaction-cancel-mutation-saves-at-request the turn is first saved at
#                                               its request                   PromptKept
#   compaction-cancel-mutation-drops-finished   a cancel drops finished notes FinishedKept
#   compaction-cancel-mutation-build-checks-only
#                                               only the build looks at the
#                                               cancel                        NothingSentAfterCancel
#
# compaction-cancel-save-fault.cfg adds a summary save that fails with an
# I/O fault, which may have left the line in the log: a turn with nothing
# else to save ends with no other write, and every turn tells the person to
# reopen the session. It must pass.
#
#   compaction-cancel-save-fault-today          fx before it: try /compact
#                                               again                         FaultSaysReopen
#   compaction-cancel-mutation-fault-writes     a turn with nothing else to
#                                               save still saves itself       NoWriteAfterFault
#   compaction-cancel-mutation-fault-retry      no write, but try /compact
#                                               again                         FaultSaysReopen
#   compaction-cancel-mutation-fault-again-retry
#                                               another compaction after the
#                                               fault says try again          FaultSaysReopen
#
# OpenTurnParts.tla is one long turn that fx compacts many times before it
# ends, and what each compaction saves on disk, through crashes, continued
# turns in both formats, an older fx that opens or forks the session, and a
# session a development build raised. open-turn-parts-design-a and
# open-turn-parts-design-a-raised-start (chained part records and every line
# of the first version, as built) must pass every rule.
#
#   open-turn-parts-current-bounded   fx before it: each line holds the turn
#                                     so far                         BoundedLine
#   open-turn-parts-current-holds     fx before it keeps the turn exact     -
#   open-turn-parts-design-b          the dropped design: the turn read back
#                                     from the log turn the newest line
#                                     names                          NewerSavedExact
#   open-turn-parts-sticky-raise      fx from the first raise to its fix:
#                                     a sticky version raise          OlderReads
#   mutation-a-reuse-name             a part numbered from the line  NoNameReuse
#   mutation-a-line-first             the line before its part       PartsCited
#   mutation-a-chain-restart          parts chained per log turn     NewerSavedExact
#   mutation-a-copy-trimmed-again     a copy's cut counted from the
#                                     turn's start                   NewerSavedExact
#   mutation-a-prewrite-names-none    a compaction before a
#                                     continuation is on disk names
#                                     no log turn                    NewerSavedExact
#   mutation-resume-keeps-raise       a resume writes with the raised
#                                     tail's version                 OlderReads
#   open-turn-parts-older-fork-marker an older fork, as built               -
#   older-fork-no-marker              no marker in new-form lines    SavedTurnExactOrLabeled
#
# CompactionHold.tla is one turn's automatic compactions and what fx does
# after one that made no progress (`window.Headway`): it holds automatic
# compaction until the request grows, stops the turn after three such
# compactions (progress is measured against the last request sent), and never holds an overflow recovery or a
# refold. compaction-hold.cfg is the design and must pass.
#
#   compaction-hold-today                  fx before it: compacts whenever
#                                          due                           NoCompactionLoop
#   compaction-hold-mutation-holds-overflow
#                                          holds an overflow recovery    ForcedRuns
#   compaction-hold-mutation-holds-refold  holds a refold                ForcedRuns
#   compaction-hold-mutation-no-cap        never stops the turn          BoundedNoProgress
#   compaction-hold-mutation-counts-every  counts every compaction       StopOnlyAtCap
#   compaction-hold-mutation-before-compacted
#                                          measures progress against the
#                                          request it compacted, not the
#                                          last one sent                 NoCompactionLoop
#   compaction-hold-witness-never-stops    the design stops a turn       WitnessNeverStops
#   compaction-hold-witness-no-overflow-while-held
#                                          an overflow comes while held  WitnessNoOverflowWhileHeld
#
# BackgroundCompaction.tla models background compaction across completed turns
# (production code not landed yet): single job per session, process-wide MaxJobs
# cap including unfinished/unreaped leftJobs, endless retries with capped
# backoff (RULES D3), permanent auth/other blocks (RULES D4), loud stop on
# SessionPersistenceUncertain (RULES H1), deferred between-turn drain before
# step-0 save, atomic quit with cancel row and single owner (RULES P2, RULES D7),
# snapshot-attributed usage, and hard-limit sync. background-compaction.cfg is
# the design and must pass.
#
#   background-compaction-witness-retry-succeeds
#                                          retry after backoff splices   WitnessNoRetrySucceeds
#   background-compaction-witness-retry-at-cap
#                                          retries keep firing at cap    WitnessNoRetryAtCap
#   background-compaction-witness-auth-lifted-by-sync
#                                          sync clears auth block        WitnessNoAuthLiftedBySync
#   background-compaction-witness-quit-mid-job
#                                          quit while job runs           WitnessNoQuitMidJob
#   background-compaction-witness-quit-during-backoff
#                                          quit during retry wait        WitnessNoQuitDuringBackoff
#   background-compaction-witness-between-turn-splice
#                                          idle finish drains & splices  WitnessNoBetweenTurnSplice
#   background-compaction-witness-uncertain-stops
#                                          uncertain save stops chat     WitnessNoUncertainStops
#   background-compaction-mutation-stale-splice
#                                          splices stale snapshot        NoStaleSplice
#   background-compaction-mutation-lost-turns
#                                          drops post-snapshot turns     NoLostPostSnapshotTurns
#   background-compaction-mutation-write-outside-splice
#                                          writes record outside splice  NoWriteOutsideSplice
#   background-compaction-mutation-stale-kept-turns
#                                          writes snapshot kept_turns    KeptTurnsParity
#   background-compaction-mutation-swap-on-save-fail
#                                          swaps prefix on save failure  SaveBeforeSwap
#   background-compaction-mutation-chat-continues-after-uncertain
#                                          starts turn while latched     NoContinueWhenSessionLatched
#   background-compaction-mutation-uncertain-quiet
#                                          omits main error on latch     UncertainShowsMainError
#   background-compaction-mutation-retry-ignores-backoff
#                                          retries before BackoffTick    NoRetryBeforeBackoff
#   background-compaction-mutation-retry-exceeds-cap
#                                          exceeds MaxStage              RetryStageBounded
#   background-compaction-mutation-auth-resets-on-turn
#                                          normal turn clears auth block NoRetryOnAuthWithoutReset
#   background-compaction-mutation-perm-resets-on-config
#                                          config clears perm block      NoRetryOnPermWithoutCompaction
#   background-compaction-mutation-quit-no-cancel-row
#                                          quit omits cancel row         QuitNeverWaitsAndLogsCancel
#   background-compaction-mutation-quit-drops-owner
#                                          quit drops leftJobs owner     QuitNeverWaitsAndLogsCancel
#   background-compaction-mutation-between-turn-writes-disk
#                                          idle finish writes disk       BetweenTurnNoDiskWrite
#   background-compaction-mutation-between-turn-drops-record
#                                          drain drops Ctrl+O record     BetweenTurnNoDiskWrite
#   background-compaction-mutation-usage-uses-current
#                                          usage uses current configVer  UsageUsesSnapshotConfig
#   background-compaction-mutation-cap-excludes-left-jobs
#                                          cap ignores leftJobs          ProcessCapRespected
#
# Usage: ./check.sh [config ...]
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ProviderCompaction provider-compaction - -deadlock
ProviderCompaction provider-compaction-deep - -deadlock
ProviderCompaction provider-compaction-today NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-fallback-keeps NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-switch-sends-block Readable -deadlock
ProviderCompaction provider-compaction-mutation-whole-forgets-task TaskKept -deadlock
ProviderCompaction provider-compaction-mutation-keeps-foreign-reasoning NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-effort - -deadlock
ProviderCompaction provider-compaction-effort-switch - -deadlock
ProviderCompaction provider-compaction-mutation-kept-redecide FinishedUpdatesStay -deadlock
ProviderCompaction provider-compaction-mutation-ignores-block RunsAsAsked -deadlock
ProviderCompaction provider-compaction-mutation-pick-keeps-decision RunsAsAsked -deadlock
ProviderCompaction provider-compaction-unbound - -deadlock
ProviderCompaction provider-compaction-mutation-summary-keeps-bound NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-mutation-resend-drops-more NoDroppedReasoning -deadlock
ProviderCompaction provider-compaction-refold - -deadlock
ProviderCompaction provider-compaction-mutation-refold-keeps-bound SentAfterRead -deadlock
ProviderCompaction provider-compaction-mutation-refold-misses-open-turn SentAfterRead -deadlock
ProviderCompaction provider-compaction-mutation-blocked-refold-sends SentAfterRead -deadlock
ProviderCompaction provider-compaction-refold-effort - -deadlock
ProviderCompaction provider-compaction-mutation-drop-keeps-kept NoDroppedReasoning -deadlock
CompactionCancel compaction-cancel - -deadlock
CompactionCancel compaction-cancel-today FinishedKept -deadlock
CompactionCancel compaction-cancel-mutation-saves-at-request PromptKept -deadlock
CompactionCancel compaction-cancel-mutation-drops-finished FinishedKept -deadlock
CompactionCancel compaction-cancel-mutation-build-checks-only NothingSentAfterCancel -deadlock
CompactionCancel compaction-cancel-save-fault - -deadlock
CompactionCancel compaction-cancel-save-fault-today FaultSaysReopen -deadlock
CompactionCancel compaction-cancel-mutation-fault-writes NoWriteAfterFault -deadlock
CompactionCancel compaction-cancel-mutation-fault-retry FaultSaysReopen -deadlock
CompactionCancel compaction-cancel-mutation-fault-again-retry FaultSaysReopen -deadlock
OpenTurnParts open-turn-parts-current-bounded BoundedLine -deadlock
OpenTurnParts open-turn-parts-current-holds - -deadlock
OpenTurnParts open-turn-parts-design-a - -deadlock
OpenTurnParts open-turn-parts-design-a-raised-start - -deadlock
OpenTurnParts open-turn-parts-design-b NewerSavedExact -deadlock
OpenTurnParts open-turn-parts-sticky-raise OlderReads -deadlock
OpenTurnParts open-turn-parts-mutation-a-reuse-name NoNameReuse -deadlock
OpenTurnParts open-turn-parts-mutation-a-line-first PartsCited -deadlock
OpenTurnParts open-turn-parts-mutation-a-chain-restart NewerSavedExact -deadlock
OpenTurnParts open-turn-parts-mutation-a-copy-trimmed-again NewerSavedExact -deadlock
OpenTurnParts open-turn-parts-mutation-a-prewrite-names-none NewerSavedExact -deadlock
OpenTurnParts open-turn-parts-mutation-resume-keeps-raise OlderReads -deadlock
OpenTurnParts open-turn-parts-older-fork-marker - -deadlock
OpenTurnParts open-turn-parts-older-fork-no-marker SavedTurnExactOrLabeled -deadlock
CompactionHold compaction-hold - -deadlock
CompactionHold compaction-hold-today NoCompactionLoop -deadlock
CompactionHold compaction-hold-mutation-holds-overflow ForcedRuns -deadlock
CompactionHold compaction-hold-mutation-holds-refold ForcedRuns -deadlock
CompactionHold compaction-hold-mutation-no-cap BoundedNoProgress -deadlock
CompactionHold compaction-hold-mutation-counts-every StopOnlyAtCap -deadlock
CompactionHold compaction-hold-witness-never-stops WitnessNeverStops -deadlock
CompactionHold compaction-hold-witness-no-overflow-while-held WitnessNoOverflowWhileHeld -deadlock
CompactionHold compaction-hold-mutation-before-compacted NoCompactionLoop -deadlock
BackgroundCompaction background-compaction - -deadlock
BackgroundCompaction background-compaction-witness-retry-succeeds WitnessNoRetrySucceeds -deadlock
BackgroundCompaction background-compaction-witness-retry-at-cap WitnessNoRetryAtCap -deadlock
BackgroundCompaction background-compaction-witness-auth-lifted-by-sync WitnessNoAuthLiftedBySync -deadlock
BackgroundCompaction background-compaction-witness-quit-mid-job WitnessNoQuitMidJob -deadlock
BackgroundCompaction background-compaction-witness-quit-during-backoff WitnessNoQuitDuringBackoff -deadlock
BackgroundCompaction background-compaction-witness-between-turn-splice WitnessNoBetweenTurnSplice -deadlock
BackgroundCompaction background-compaction-witness-uncertain-stops WitnessNoUncertainStops -deadlock
BackgroundCompaction background-compaction-mutation-stale-splice NoStaleSplice -deadlock
BackgroundCompaction background-compaction-mutation-lost-turns NoLostPostSnapshotTurns -deadlock
BackgroundCompaction background-compaction-mutation-write-outside-splice NoWriteOutsideSplice -deadlock
BackgroundCompaction background-compaction-mutation-stale-kept-turns KeptTurnsParity -deadlock
BackgroundCompaction background-compaction-mutation-swap-on-save-fail SaveBeforeSwap -deadlock
BackgroundCompaction background-compaction-mutation-chat-continues-after-uncertain NoContinueWhenSessionLatched -deadlock
BackgroundCompaction background-compaction-mutation-uncertain-quiet UncertainShowsMainError -deadlock
BackgroundCompaction background-compaction-mutation-retry-ignores-backoff NoRetryBeforeBackoff -deadlock
BackgroundCompaction background-compaction-mutation-retry-exceeds-cap RetryStageBounded -deadlock
BackgroundCompaction background-compaction-mutation-auth-resets-on-turn NoRetryOnAuthWithoutReset -deadlock
BackgroundCompaction background-compaction-mutation-perm-resets-on-config NoRetryOnPermWithoutCompaction -deadlock
BackgroundCompaction background-compaction-mutation-quit-no-cancel-row QuitNeverWaitsAndLogsCancel -deadlock
BackgroundCompaction background-compaction-mutation-quit-drops-owner QuitNeverWaitsAndLogsCancel -deadlock
BackgroundCompaction background-compaction-mutation-between-turn-writes-disk BetweenTurnNoDiskWrite -deadlock
BackgroundCompaction background-compaction-mutation-between-turn-drops-record BetweenTurnNoDiskWrite -deadlock
BackgroundCompaction background-compaction-mutation-usage-uses-current UsageUsesSnapshotConfig -deadlock
BackgroundCompaction background-compaction-mutation-cap-excludes-left-jobs ProcessCapRespected -deadlock
VERDICTS
