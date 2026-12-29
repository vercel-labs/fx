#!/bin/sh
# Model-check the thinking row's clocks with TLC and require each config's
# expected verdict.
#
# TurnClock.tla: turn-clock.cfg and turn-clock-deep.cfg are the design and
# must pass. The other configs must each break the rule they name:
#
#   turn-clock-today                   fx before: compaction time is added to the turn   CompactionTimeExcluded
#   compaction-clock-today             fx before: automatic compaction shows the turn's clock  CompactionCountsFromZero
#   turn-clock-mutation-no-shift       the clock is not moved past a finished wait        TurnClockCountsWork
#   turn-clock-mutation-visible-holds  failed feedback on screen holds the clock          RunsWhenNothingWaits
#   turn-clock-mutation-stage-restart  each compaction step restarts its clock            CompactionCountsFromZero
#   turn-clock-mutation-falls          a lower count replaces a higher one                CountNeverFalls
#   turn-clock-mutation-no-cap         the count reaches 100% before saving               FullOnlyWhenSaving
#   turn-clock-mutation-stale-applies  a late count for an older compaction counts        CountIsThisCompactions
#   turn-clock-mutation-keeps-old      a new compaction starts from the last one's count  CountIsThisCompactions
#
# TurnRow.tla, the row from Enter until the turn ends: turn-row.cfg and
# turn-row-ideal.cfg are fx and must pass, and so does turn-row-design-b.cfg,
# the alternative design compared (one turn clock on the agent), and
# turn-row-today-holds.cfg, what fx before already kept. The others must each
# break the rule they name:
#
#   turn-row-today-bare                     fx before: a bare Working in a wait's grace      FirstFrameHasClock
#   turn-row-today-words                    fx before: each setup wait has its own words     WorkingWhileSetup
#   turn-row-today-reset                    fx before: each wait and the begin restart       NeverBack
#   turn-row-today-notice                   fx before: a notice for a routine MCP fallback   QuietFallback
#   turn-row-today-switch                   fx before: no row for a switch with no prompt    SwitchShowsWorking
#   turn-row-mutation-keep-grace            the row keeps the grace's bare word              FirstFrameHasClock
#   turn-row-mutation-words                 the row names the setup wait                     WorkingWhileSetup
#   turn-row-mutation-no-copy               the begin does not take the prompt's clock       ClockCountsFromEnter
#   turn-row-mutation-no-signin-pause       the person's sign-in counts                      ClockCountsFromEnter
#   turn-row-mutation-pause-on-hook         fx's own hook check holds the clock              ClockCountsFromEnter
#   turn-row-mutation-switch-bleeds         a prompt's clock starts at a switch's start      ClockCountsFromEnter
#   turn-row-mutation-deadline-from-enter   a setup limit counts from Enter                  DeadlineUnchanged
#   turn-row-mutation-b-restart-on-begin    design b restarts the clock at the begin         ClockCountsFromEnter
#   turn-row-mutation-b-origin-oldest-wait  design b starts at the start-up read             ClockCountsFromEnter
#   turn-row-mutation-working-while-retry   the row stays Working during a refresh retry     WorkingWhileSetup
#   turn-row-mutation-retry-on-other-wait   a retry row shows for another setup wait         RetryOnlyOnRefresh
#   turn-row-mutation-retry-before-refresh  a retry row shows before the refresh starts      RetryOnlyOnRefresh
#   turn-row-mutation-pause-on-retry        a refresh retry holds the clock                  ClockCountsFromEnter
#
# Then run the drivers, which walk src/core/output/turn_clock.zig along the
# models' graphs: bun tests/tla/drivers/turn_clock/driver.ts --self-check
# (TurnClock.tla) and bun tests/tla/drivers/turn_clock/turn_row.ts
# --self-check (TurnRow.tla).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh turn-clock turn-clock-today
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
TurnClock turn-clock -
TurnClock turn-clock-deep -
TurnClock turn-clock-today CompactionTimeExcluded
TurnClock compaction-clock-today CompactionCountsFromZero
TurnClock turn-clock-mutation-no-shift TurnClockCountsWork
TurnClock turn-clock-mutation-visible-holds RunsWhenNothingWaits
TurnClock turn-clock-mutation-stage-restart CompactionCountsFromZero
TurnClock turn-clock-mutation-falls CountNeverFalls
TurnClock turn-clock-mutation-no-cap FullOnlyWhenSaving
TurnClock turn-clock-mutation-stale-applies CountIsThisCompactions
TurnClock turn-clock-mutation-keeps-old CountIsThisCompactions
TurnRow turn-row -
TurnRow turn-row-ideal -
TurnRow turn-row-design-b -
TurnRow turn-row-today-holds -
TurnRow turn-row-today-bare FirstFrameHasClock
TurnRow turn-row-today-words WorkingWhileSetup
TurnRow turn-row-today-reset NeverBack
TurnRow turn-row-today-notice QuietFallback
TurnRow turn-row-today-switch SwitchShowsWorking
TurnRow turn-row-mutation-keep-grace FirstFrameHasClock
TurnRow turn-row-mutation-words WorkingWhileSetup
TurnRow turn-row-mutation-no-copy ClockCountsFromEnter
TurnRow turn-row-mutation-no-signin-pause ClockCountsFromEnter
TurnRow turn-row-mutation-pause-on-hook ClockCountsFromEnter
TurnRow turn-row-mutation-switch-bleeds ClockCountsFromEnter
TurnRow turn-row-mutation-deadline-from-enter DeadlineUnchanged
TurnRow turn-row-mutation-b-restart-on-begin ClockCountsFromEnter
TurnRow turn-row-mutation-b-origin-oldest-wait ClockCountsFromEnter
TurnRow turn-row-mutation-working-while-retry WorkingWhileSetup
TurnRow turn-row-mutation-retry-on-other-wait RetryOnlyOnRefresh
TurnRow turn-row-mutation-retry-before-refresh RetryOnlyOnRefresh
TurnRow turn-row-mutation-pause-on-retry ClockCountsFromEnter
VERDICTS
