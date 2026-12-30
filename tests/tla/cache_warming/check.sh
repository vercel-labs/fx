#!/bin/sh
# Model-check Claude cache warming with TLC and require each config's
# expected verdict.
#
# cache-warming.cfg and cache-warming-deep.cfg are the design and must pass.
# Each cache-warming-mutation-*.cfg plants one defect, and the rule it names
# must catch it:
#
#   ping-at-ttl         pings when the entry expires, not before       NoWritingPing
#   no-cap              keeps pinging past the cap                      PingsBounded
#   no-cap-action       the same, seen at the ping                      PingWithinCap
#   no-late-check       pings after a sleep outlived the entry          NoWritingPing
#   stale-finish        a stale ping's answer stops a newer arm         NoStaleStop
#   ping-while-sending  pings while a real request is out               NoPingWhileSending
#   no-shutdown-cancel  a ping survives shutdown                        NoPingAfterShutdown
#   short-ping-deadline fx gives up on a slow ping that reads the entry  NoDeadlineOnLivePing
#   resend-stale        resends a refused ping after the session moved on NoStaleResend
#   resend-late         resends a refused ping past the late cutoff     NoWritingPing
#   rearm-after-reset   arms a send that started before Reset or Cancel NoStaleArm
#   no-cancel-inflight  Cancel leaves an in-flight ping uncanceled      NoUncanceledInflight
#   free-while-sending  Cancel frees the warmer while a send is active  NoUseAfterFree
#   keep-every-copy     Complete leaks a body copy on each arm          BoundedWarmerBodies
#   free-sending-body   detaching armed frees a body being sent         NoBodyUAF
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh cache-warming cache-warming-mutation-no-cap
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
CacheWarming cache-warming -
CacheWarming cache-warming-deep -
CacheWarming cache-warming-mutation-ping-at-ttl NoWritingPing
CacheWarming cache-warming-mutation-no-cap PingsBounded
CacheWarming cache-warming-mutation-no-cap-action PingWithinCap
CacheWarming cache-warming-mutation-no-late-check NoWritingPing
CacheWarming cache-warming-mutation-stale-finish NoStaleStop
CacheWarming cache-warming-mutation-ping-while-sending NoPingWhileSending
CacheWarming cache-warming-mutation-no-shutdown-cancel NoPingAfterShutdown
CacheWarming cache-warming-mutation-short-ping-deadline NoDeadlineOnLivePing
CacheWarming cache-warming-mutation-resend-stale NoStaleResend
CacheWarming cache-warming-mutation-resend-late NoWritingPing
CacheWarming cache-warming-mutation-rearm-after-reset NoStaleArm
CacheWarming cache-warming-mutation-no-cancel-inflight NoUncanceledInflight
CacheWarming cache-warming-mutation-free-while-sending NoUseAfterFree
CacheWarming cache-warming-mutation-keep-every-copy BoundedWarmerBodies
CacheWarming cache-warming-mutation-free-sending-body NoBodyUAF
VERDICTS
