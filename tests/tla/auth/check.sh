#!/bin/sh
# Model-check fx processes that share one saved fx login, after a 401
# (SharedLoginRefresh.tla), and require each config's expected verdict.
#
# SharedLoginRefresh.cfg (three processes, with the Settles liveness
# property) and SharedLoginRefresh.stress.cfg (four processes, more
# environment events) are the design and must pass. Each mutant plants one
# defect, and the rule it names must catch it:
#
#   always-rotate        rotates on every 401, as fx did before    NoRedundantRotation
#   decide-outside-lock  compares with a login read before the lock NoRedundantRotation
#   adopt-expired        adopts a login past its refresh deadline  AdoptOnlyLive
#
# The witnesses show the model reaches what tests/e2e/auth-refresh.test.ts
# drives: two processes sharing one rotation, and one adopting a login
# another process saved.
#
# tests/tla/drivers/auth/ runs real fx along SharedLoginRefreshTrace.tla.
#
#
# Model-check a Grok or Codex subscription login (src/core/auth/) and an MCP
# login (src/mcp/auth/client.zig) with TLC and require each config's expected
# verdict: how fx reads the saved expiry, and skew for MCP, and who holds the
# refresh token while a refresh reply is checked and saved.
#
# refresh.cfg is the design and must pass. The refresh-today-*.cfg configs are
# fx before the fix, and the refresh-mutation-*.cfg configs each plant one
# defect. The rule each names must catch it:
#
#   today-late-clear        the rotated token left the reply only after the
#                           lifetime check, so a failed check freed it twice  NoDoubleFree
#   today-checked-deadline  a checked subtraction of the one-minute margin
#                           aborted fx on a saved expiry near i64's minimum   NoAbort
#   today-plain-skew        an MCP request added the saved skew to the clock
#                           with a checked +, which aborted fx on a skew
#                           near i64's maximum                                NoAbort
#   today-grok-clears       a Grok refresh that failed for any reason, a 503
#                           from user info after a rotation too, deleted the
#                           saved login                                       ClearOnlyWithCause
#   today-lifetime-after-take  a Grok refresh took the rotated token before
#                           it checked the lifetime, and its parser refused a
#                           lifetime of zero or less, so the kept login held
#                           the refresh token xAI had spent              RotatedTokenKept
#   today-failed-save-spent a Grok refresh whose replacement's save failed kept
#                           the spent refresh token, not the rotated one RotatedTokenKept
#   today-codex-clears      a Codex refresh that failed for any reason, an
#                           unusable lifetime after a rotation too, deleted
#                           the saved login                                   ClearOnlyWithCause
#   mutation-keep-refused   the plan keeps a login whose refresh brought
#                           another account's token                           ClearOnlyWithCause
#   mutation-old-token      a refresh that rotated the token saves the old one RotatedTokenSaved
#   mutation-drop-rotated   a kept login leaves out the rotated refresh
#                           token, which the issuer then refuses              RotatedTokenKept
#   mutation-wrap-skew      the sum wraps instead of stopping at the limit, so
#                           the largest skew reads a live login as not due    SendReadsExpiry
#
# SubscriptionRefreshTrace.tla checks runs of the built fx binary against the
# model; tests/tla/drivers/auth/driver.ts runs it.
#
#
# Model-check the count of kept sign-outs fx dropped before it could revoke
# them (KeptDropped.tla, src/core/auth/pending_revocation.zig), across fx
# processes that retry one record and die at any step, as a closed window's
# SIGHUP ends one. KeptDropped.cfg and KeptDropped.stress.cfg are the design,
# where the count stays in the record under a retry's hold until its caller
# says the person was told, and must pass. Each other config must be caught
# by the rule it names:
#
#   today           the retry moved the count out of the record first,
#                   so an fx that died before it told lost it        NeverLost
#   subtract        no hold: a told end subtracts what it read, so two
#                   retries at once take out a drop neither told     NeverLost
#   mutant-clear-all  a told end clears the whole count, also drops
#                   that came after the hold                         NeverLost
#   mutant-any-hold   a told end takes out a hold another retry took
#                   after this one's lease ended                     NeverLost
#   witness-retaken   the model reaches a retry that takes the hold of
#                   an fx that died                                  NoRetake
#
#
# Model-check several agents in several fx processes, each agent sending with
# the credential of its own route (LoginRoutes.tla, not landed: fx has no
# per-route vault yet). LoginRoutes-current.cfg is fx today, where a process
# holds one credential for every agent, and ExactBinding must catch it.
# Designs A (one vault per process, one refresh owner per credential) and B
# (each agent refreshes its own copy) must pass, also with every agent on one
# shared login; LoginRoutes-design-b-reads.cfg shows that B repeats store
# reads (NoRedundantRead). Each mutant plants one defect in design A, and the
# rule it names must catch it:
#
#   decide-outside-lock     reads the saved login before the lock     SignOutSticks
#   signout-keeps-memory    keeps the process's copy after a sign-out SignOutSticks
#   clear-on-offline        deletes the login when the issuer is down ClearOnlyWithCause
#   signout-stops-at-deleted  finds the saved login already deleted by
#                           another process and keeps its own copy    SignOutSticks
#
# The two simulate configs run random behaviors of design A, up to 40 steps
# each, with and without environment events. No driver walks it yet.
#
#
# Model-check fx processes that change one shared profile file of the
# credential store (StoreUpdate.tla, src/core/auth/store.zig) by reading it
# and replacing it, as token-pass.json saves and sign-outs do, while any of
# them is killed, by root and by the user with one home folder.
# StoreUpdate.cfg is the design, where each change holds the file's lock from
# its read to its rename and leaves a file it cannot read as it is, and must
# pass:
#
#   mutant-unlocked          changes without the lock, as fx did before,
#                            undo one another                     NoLostAnswer
#   mutant-overwrite-unread  a change writes over a file it cannot read
#                            as if it were empty                  KeptAtStart
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh SharedLoginRefresh SharedLoginRefresh-mutant-always-rotate
#   ./check.sh refresh refresh-today-late-clear
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

# Design A's run also counts how often TLC evaluates each part of
# LoginRoutes.tla (-coverage). A part it never evaluates is a branch that no
# behavior reaches, and fails the check unless a "\* coverage:" comment on its
# line, or right above the definition that holds it, says why. A log whose last
# coverage block has no count for LoginRoutes.tla fails too, since then no
# line was checked.
login_routes_unreached() {
    log="$tlc_work/LoginRoutes-design-a.log"
    [ -f "$log" ] || return 0
    # TLC prints its counts again at the end of a run; the last block is final.
    # Each count becomes "<line> <count>".
    counts="$(
        awk '/^The coverage statistics/ { seen = 1; block = "" } seen { block = block $0 "\n" } END { printf "%s", block }' "$log" |
            sed -n 's/^ *line \([0-9][0-9]*\), col [0-9]* to line [0-9]*, col [0-9]* of module LoginRoutes: \([0-9][0-9]*\)$/\1 \2/p'
    )"
    if [ -z "$counts" ]; then
        echo "FAIL  LoginRoutes-design-a: TLC printed no coverage statistics for LoginRoutes.tla (see $log)"
        return 1
    fi
    printf '%s\n' "$counts" |
        awk '$2 == 0 { print $1 }' |
        sort -un |
        awk '
            FNR == NR { spec[FNR] = $0; next }
            {
                if (spec[$1] ~ /\\\* coverage:/) next
                head = $1
                while (head > 1 && spec[head] !~ /^[A-Za-z][A-Za-z0-9_]*(\(.*\))? ==/) head--
                for (i = head - 1; i > 0 && spec[i] ~ /^\\\*/; i--)
                    if (spec[i] ~ /^\\\* coverage:/) next
                sub(/^ +/, "", spec[$1])
                printf "FAIL  LoginRoutes-design-a: no behavior reaches LoginRoutes.tla line %d: %s\n", $1, spec[$1]
                failed = 1
            }
            END { exit failed }
        ' LoginRoutes.tla -
}

status=0
tlc_verdicts "$@" <<'VERDICTS' || status=1
SharedLoginRefresh SharedLoginRefresh -
SharedLoginRefresh SharedLoginRefresh.stress -
SharedLoginRefresh SharedLoginRefresh-mutant-always-rotate NoRedundantRotation
SharedLoginRefresh SharedLoginRefresh-mutant-decide-outside-lock NoRedundantRotation
SharedLoginRefresh SharedLoginRefresh-mutant-adopt-expired AdoptOnlyLive
SharedLoginRefresh SharedLoginRefresh-witness-shared-rotation NoSharedRotation
SharedLoginRefresh SharedLoginRefresh-witness-adoption NoAdoption
SubscriptionRefresh refresh -
SubscriptionRefresh refresh-today-late-clear NoDoubleFree
SubscriptionRefresh refresh-today-checked-deadline NoAbort
SubscriptionRefresh refresh-today-plain-skew NoAbort
SubscriptionRefresh refresh-today-grok-clears ClearOnlyWithCause
SubscriptionRefresh refresh-today-lifetime-after-take RotatedTokenKept
SubscriptionRefresh refresh-today-failed-save-spent RotatedTokenKept
SubscriptionRefresh refresh-today-codex-clears ClearOnlyWithCause
SubscriptionRefresh refresh-mutation-keep-refused ClearOnlyWithCause
SubscriptionRefresh refresh-mutation-old-token RotatedTokenSaved
SubscriptionRefresh refresh-mutation-drop-rotated RotatedTokenKept
SubscriptionRefresh refresh-mutation-wrap-skew SendReadsExpiry
KeptDropped KeptDropped -
KeptDropped KeptDropped.stress -
KeptDropped KeptDropped-today NeverLost
KeptDropped KeptDropped-subtract NeverLost
KeptDropped KeptDropped-mutant-clear-all NeverLost
KeptDropped KeptDropped-mutant-any-hold NeverLost
KeptDropped KeptDropped-witness-retaken NoRetake
LoginRoutes LoginRoutes-current ExactBinding
LoginRoutes LoginRoutes-design-a - -coverage 600
LoginRoutes LoginRoutes-design-b -
LoginRoutes LoginRoutes-design-a-shared-login -
LoginRoutes LoginRoutes-design-b-shared-login -
LoginRoutes LoginRoutes-design-b-reads NoRedundantRead
LoginRoutes LoginRoutes-mutant-decide-outside-lock SignOutSticks
LoginRoutes LoginRoutes-mutant-signout-keeps-memory SignOutSticks
LoginRoutes LoginRoutes-mutant-clear-on-offline ClearOnlyWithCause
LoginRoutes LoginRoutes-mutant-signout-stops-at-deleted SignOutSticks
LoginRoutes LoginRoutes-simulate-ideal simulate -simulate num=20000 -depth 40 -seed 1
LoginRoutes LoginRoutes-simulate-nonideal simulate -simulate num=20000 -depth 40 -seed 1
StoreUpdate StoreUpdate -
StoreUpdate StoreUpdate-mutant-unlocked NoLostAnswer
StoreUpdate StoreUpdate-mutant-overwrite-unread KeptAtStart
VERDICTS
login_routes_unreached || status=1
exit "$status"
