#!/bin/sh
# Model-check ResizeLifecycle, the terminal resize lifecycle of
# src/ui/resize_runtime.zig and the screen paint a busy terminal cut
# (src/ui/transcript/runtime.zig screen_paint_cut), and require each
# config's expected verdict.
#
# current-*.cfg is the code on main: current-stuck and current-cut show the
# two faults the review of #4694 found, and current-holds the properties it
# keeps. design-a drops the kept paint when fx reads a new size, and holds
# only while every signal is read on its own; design-a-coalesced shows the
# bounce it misses. design-b drops it when a resize signal arrives and must
# pass. design-b-burst checks, under fairness, that once a burst of signals
# stops the lifecycle settles and the approval paint is whole; current-burst
# shows today's code can stay unsettled. current-drift lets the terminal
# change size with no signal while a read of the size is due, and shows that
# design-b then resumes past bytes of the old size; design-c, which also drops
# the kept paint at every read that finds a new or unreadable size
# (readTerminalLayout), must pass, and design-c-burst checks it settles after
# a burst. design-c-burst also checks that, once the signals stop, a committed
# reset has repainted the screen since the terminal last had another size,
# even a bounce fx read once at its own size (RepaintsAfterBurst);
# current-bounce shows the code before that fix leaves the screen as the
# terminal moved it. Each mutant-*.cfg plants one bug: the stale copy of the
# queued-reset fact (#4694), the paint kept across a size change (#4694), the
# owed flag read as the queued fact (#4665), a second reset for a queued one
# (before #4694), the settle's read keeping the paint (mutant-settle-keeps-cut,
# in design-c), and no replay for the read that recovers from an unreadable
# size at fx's own size (mutant-recovery-skips-replay). design-c-resume and
# design-c-resume-burst add Ctrl+Z, after which fx reads a size that changed
# while it was stopped, with no signal, and must pass; the code before
# FXC-3729 kept the dimensions flag as it was, so it committed a frame at a
# size it read as one it cannot draw (mutant-resume-paints-at-bad) and held
# frames for good at a size that fits again (mutant-resume-stays-held).
# SIM_RUNS sets the random runs (default 20000).
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

sim="-simulate num=${SIM_RUNS:-20000} -depth 20 -seed 1"
tlc_verdicts "$@" <<END
ResizeLifecycle current-stuck NoStuck
ResizeLifecycle current-cut CutValid
ResizeLifecycle current-holds -
ResizeLifecycle design-a -
ResizeLifecycle design-a-coalesced CutValid
ResizeLifecycle design-b -
ResizeLifecycle design-b-burst -
ResizeLifecycle current-burst temporal
ResizeLifecycle current-drift CutValid
ResizeLifecycle design-c -
ResizeLifecycle design-c-burst -
ResizeLifecycle current-bounce temporal
ResizeLifecycle mutant-stale-copy NoStuck
ResizeLifecycle mutant-keep-cut CutValid
ResizeLifecycle mutant-two-flags NoLightOverReset
ResizeLifecycle mutant-double-reset OneReset
ResizeLifecycle mutant-settle-keeps-cut CutValid
ResizeLifecycle mutant-recovery-skips-replay temporal
ResizeLifecycle design-c-resume -
ResizeLifecycle design-c-resume-burst -
ResizeLifecycle mutant-resume-paints-at-bad NoFrameAtBad
ResizeLifecycle mutant-resume-stays-held NoStuck
ResizeLifecycle simulate-ideal simulate $sim
ResizeLifecycle simulate-nonideal simulate $sim
END
