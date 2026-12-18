#!/bin/sh
# Model-check reading a macOS clipboard image for /paste and Ctrl+V
# (ClipboardRead.tla; src/core/images/clipboard_read.zig and its wiring)
# with TLC and require each config's expected verdict.
#
# clipboard-read.cfg is the design and must pass. clipboard-read-blocking.cfg
# and clipboard-read-blocking-keys.cfg are fx before I414, where the input
# loop ran osascript itself, and clipboard-read-blocking-text.cfg is fx before
# N904, where it read a search's clipboard text itself. Each
# clipboard-read-mutation-*.cfg plants one defect, and the rule it names must
# catch it:
#
#   no-guard         a second paste starts a second osascript          OneChild
#   no-timeout       nothing stops an osascript that never exits       ReadEnds
#   no-cancel        shutdown waits out the deadline                   ShutdownNeverWaitsForDeadline
#   screen-agent     the image goes to the agent on screen             ImageToRequester
#   drop-hidden      the image is dropped when its agent is hidden     DropOnlyWhenClosed
#   no-forget        a new agent at a closed one's address takes it    ImageToRequester
#   no-forget-first  the image goes into the closed first instance     NothingIntoClosed
#   no-borrow-check  the image goes into the picker's composer         PickerComposerUntouched
#   no-handoff-check a hidden agent's screen swaps in during a handoff NoSwapDuringHandoff
#   silent-drop      shutdown frees a read without logging it          EveryReadSettles
#   text-to-screen   Ctrl+V's text goes to the agent on screen         ImageToRequester
#   paste-reads-text /paste pastes clipboard text with no image        PasteStaysImageOnly
#   no-key-check     a read lands while a key field takes keys         KeyFieldUntouched
#   search-to-composer a search's text goes into the composer         SearchTextStaysInSearch
#   inline-only      a read lands over the staged key field            KeyFieldUntouched
#   no-open-mark     a read lands that a key field opened during,      NoWriteAfterKeyFieldOpened
#                    once the field closed or while a turn hides it
#   hidden-drops     the person's own read is dropped while a turn     DropOnlyWhenClosed
#                    hides a staged key field
#   no-press-check   Ctrl+V while a key saves reads the clipboard      NoTextReadUnderKeyEntry
#                    text once the save ends
#   no-task-check    the text read's task skips its own check, so a    NoTextReadAfterSecretEntryOpened
#                    secret entry that opens after the loop's check
#                    does not stop the read
#   no-task-check-image the same, with no menu search, so the read is NoTextReadAfterSecretEntryOpened
#                    the one Ctrl+V's image read goes on with
#   await-text       shutdown awaits a text read, which does not see   ShutdownNeverWaitsForDeadline
#                    the cancel flag, and waits out its deadline
#
# The trace-*.cfg configs check TraceClipboardRead, the checker the driver
# uses, on the sample runs in ClipboardTraces.tla: four runs of the design
# are accepted, two runs of fx before this change and a /paste that pastes
# clipboard text are rejected with a deadlock.
# tests/tla/drivers/clipboard_read/driver.ts checks runs of the built fx the
# same way.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh clipboard-read clipboard-read-mutation-no-guard
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."
. ../lib/tlc.sh
tlc_verdicts "$@" <<'VERDICTS'
ClipboardRead clipboard-read -
ClipboardRead clipboard-read-blocking LoopNeverWaits
ClipboardRead clipboard-read-blocking-keys temporal
ClipboardRead clipboard-read-blocking-text LoopNeverWaits
ClipboardRead clipboard-read-mutation-no-guard OneChild
ClipboardRead clipboard-read-mutation-no-timeout temporal
ClipboardRead clipboard-read-mutation-no-cancel ShutdownNeverWaitsForDeadline
ClipboardRead clipboard-read-mutation-screen-agent ImageToRequester
ClipboardRead clipboard-read-mutation-drop-hidden DropOnlyWhenClosed
ClipboardRead clipboard-read-mutation-no-forget ImageToRequester
ClipboardRead clipboard-read-mutation-no-forget-first NothingIntoClosed
ClipboardRead clipboard-read-mutation-no-borrow-check PickerComposerUntouched
ClipboardRead clipboard-read-mutation-no-handoff-check NoSwapDuringHandoff
ClipboardRead clipboard-read-mutation-silent-drop EveryReadSettles
ClipboardRead clipboard-read-mutation-text-to-screen ImageToRequester
ClipboardRead clipboard-read-mutation-paste-reads-text PasteStaysImageOnly
ClipboardRead clipboard-read-mutation-no-key-check KeyFieldUntouched
ClipboardRead clipboard-read-mutation-search-to-composer SearchTextStaysInSearch
ClipboardRead clipboard-read-mutation-inline-only KeyFieldUntouched
ClipboardRead clipboard-read-mutation-no-open-mark NoWriteAfterKeyFieldOpened
ClipboardRead clipboard-read-mutation-hidden-drops DropOnlyWhenClosed
ClipboardRead clipboard-read-mutation-no-press-check NoTextReadUnderKeyEntry
ClipboardRead clipboard-read-mutation-no-task-check NoTextReadAfterSecretEntryOpened
ClipboardRead clipboard-read-mutation-no-task-check-image NoTextReadAfterSecretEntryOpened
ClipboardRead clipboard-read-mutation-await-text ShutdownNeverWaitsForDeadline
TraceClipboardRead trace-image -
TraceClipboardRead trace-timeout -
TraceClipboardRead trace-quit -
TraceClipboardRead trace-no-image -
TraceClipboardRead trace-paste-text deadlock
TraceClipboardRead trace-silent-paste deadlock
TraceClipboardRead trace-stalled deadlock
VERDICTS
