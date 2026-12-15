#!/bin/sh
# Model-check the whole cancel and stop flow of one agent's turns, with failed
# saves (TurnCancel.tla; design/DESIGN.md has the facts and both designs).
#
# design-a is the design and must pass every rule. design-b, the hand-over of
# an open log turn that #5232 built, must break MarkOnlyCancelled: a later
# turn that continues an open log turn makes a mark of its cancel end the
# earlier turn too. simulate-ideal and simulate-nonideal walk design a at
# random, without and with failed writes. Each current-*.cfg is one old
# behavior that a deep review found, and must break the rule named for it:
#
#   #4562  flag-cleared-at-begin   a stop before the take is cleared by it   NoSendAfterStop
#          cancelled-when-done     Cancelled before the end is saved          ShownCancelKept
#          notice-survives-switch  Cancelled on the next session's screen     NoticeOnItsScreen
#   #4863  failed-end-counts       a failed end save counts as saved          ShownCancelKept
#          retake-after-begin      the stop reaches the turn after it began   NoSendAfterStop
#   #4922  counted                 a count latches the wrong turn             StopOnlyItsTurn
#          counted-skips           the work's own turn runs on                StopReachesItsTurn
#          unlabeled-mark          one synced flag for every turn             ShownCancelKept
#   #5089  untargeted-poll         the slot's wait cancels any turn           StopOnlyItsTurn
#          split-stop              check, unlock, then cancel                 StopOnlyItsTurn
#          stale-label             a continued log turn keeps its old name    SyncedMarkNamesItsTurn
#   #5232  continue-marked         a turn continues a marked log turn         UncancelledResumes
#          mark-before-own-write   the mark lands in the turn before's log    SyncedMarkNamesItsTurn
#          adopt-before-write      the name changes before the write lands    SyncedMarkNamesItsTurn
#   build  final-kept-at-reopen    a reopened turn stays final after a close  CancelledNeverResumes
#   #5620  notice-final-first      "Cancelled" on a later turn's rows         NoticeOffLaterRows
#          clear-final-after-write a reopened turn is final until it lands    ShownCancelKept
#          side-write-any-owner    a side write into another turn's log turn  MarkOnlyCancelled
#   #5962  no-turn-notice          a press of no turn keeps a notice of none  HeldNoticesSettle
#          one-closing-slot        a second earlier notice is lost            NoticeKept
#   #6052  notice-below            an earlier line notice writes below, and
#                                  its own line keeps saying Cancelling       NoticeLineSettles
#   fix    settle-released         a released line is rewritten in place      NoticeOnScreenLine
#          pin-held                a waiting notice's pin is never released   NoticePinBounded
#
# pin-bounded checks NoticePinBounded, a liveness rule, on two turns with the
# screen's tick fair: the pin of a waiting notice is released once the later
# turn that moved it below ended, also when its own turn never becomes final.
# current-pin-held must break it. Liveness on three turns runs out of memory.
#
# The #5232 rows build on design b, which they are bugs of. The build row is
# a case the build of design a found: a late commit of an earlier turn closes
# the next turn's log turn, which then writes a new one. The #5620 rows are
# what that PR's deep review found in fx after it merged, and the #5962
# rows what its own review found, and the #6052 row what its review found.
#
# The full-*.cfg rows are a disk that fills and stays full (design/SPACE.md).
# full-today, design a as fx builds it, must break FullDiskCancelKept: the
# refused write marks the session failed (D40), so the mark never lands.
# full-reserved, the log's reserve for the mark, must pass every rule. Each
# other full row is one way the reserve can go wrong, and must break it too:
#
#   space  poison-on-refusal       a write refused before it touched the file
#                                  still marks the session failed             FullDiskCancelKept
#          reserve-after-write     a write lands in the reserve first         FullDiskCancelKept
#   #5918  current-full-mark-takes-records
#                                  a live session's mark takes due records    FullDiskCancelKept

set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
TurnCancel design-a -
TurnCancel design-b MarkOnlyCancelled
TurnCancel simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
TurnCancel simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
TurnCancel current-flag-cleared-at-begin NoSendAfterStop
TurnCancel current-cancelled-when-done ShownCancelKept
TurnCancel current-notice-survives-switch NoticeOnItsScreen
TurnCancel current-failed-end-counts ShownCancelKept
TurnCancel current-retake-after-begin NoSendAfterStop
TurnCancel current-counted StopOnlyItsTurn
TurnCancel current-counted-skips StopReachesItsTurn
TurnCancel current-unlabeled-mark ShownCancelKept
TurnCancel current-untargeted-poll StopOnlyItsTurn
TurnCancel current-split-stop StopOnlyItsTurn
TurnCancel current-stale-label SyncedMarkNamesItsTurn
TurnCancel current-continue-marked UncancelledResumes
TurnCancel current-mark-before-own-write SyncedMarkNamesItsTurn
TurnCancel current-adopt-before-write SyncedMarkNamesItsTurn
TurnCancel current-final-kept-at-reopen CancelledNeverResumes
TurnCancel current-notice-final-first NoticeOffLaterRows
TurnCancel current-clear-final-after-write ShownCancelKept
TurnCancel current-side-write-any-owner MarkOnlyCancelled
TurnCancel current-no-turn-notice HeldNoticesSettle
TurnCancel current-one-closing-slot NoticeKept
TurnCancel current-notice-below NoticeLineSettles
TurnCancel current-settle-released NoticeOnScreenLine
TurnCancel pin-bounded -
TurnCancel current-pin-held temporal
TurnCancel full-today FullDiskCancelKept
TurnCancel full-reserved -
TurnCancel full-poison-on-refusal FullDiskCancelKept
TurnCancel full-reserve-after-write FullDiskCancelKept
TurnCancel current-full-mark-takes-records FullDiskCancelKept
VERDICTS
