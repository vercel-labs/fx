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
# Model-check logins kept side by side per login key (LoginPerTeam.tla, run
# through LoginPerTeamMC.tla; gen-login-per-team-cfgs.sh writes the configs),
# with two fx processes, three chats, two keys. Design B is the landed
# store: entries per key and an index under one lock, and the tokens once per
# account in a credential under its own lock, with a login key per chat. The
# current-* configs are fx before it, one record for every team, and
# current-hold is fx at 2d74228a, one key per process with a resumed chat
# held off it (NoHeldChat); each must break the rule it names. design-a (one
# item with every login, not built) and the design-b-* configs must pass:
# design-b-chat is fx's design (a pick moves its own chat, one renewal per
# key; a team on each account), with design-b-limit (both teams on one
# account, with team picks and limits), design-b-legacy (an old fx), and
# design-b-legacy-refusal (the same with four events, so a refused renewal on
# the old record runs; on main only), design-b-legacy-account (new fx starts
# on the old record in place beside an old fx that signs in again to either
# account and switches teams; chats check the account before they send,
# NoSilentAccountSwitch), whose witnesses witness-b-account-pause and
# witness-b-kept-team must fail (a chat is paused; a chat sends under its own
# team after the record moved);
# design-b-window (a pick moves its window) and design-b-chat-renew-chat
# (each chat renews its own copy) are the compared designs. Each mutant plants
# one defect:
#
#   a-replace-store       a sign-in writes only its own entry as the item    NoLostLogin
#   a-key-lock            a lock per key around the one shared item          NoLostLogin
#   a-keyed-in-old-item   the keyed store reuses the old record's name       NoLostLogin
#   b-stale-index         the index is written from a copy read before the
#                         index lock                                         NoLostLogin
#   b-watch-one-key       a process watches only its first chat's key        NoStuckChat
#   b-watch-one-key-live  the same, as the liveness rule sees it             SignInReachesAll
#   b-copy-legacy         migration copies the old record and keeps it       NoSpentRefresh
#   b-move-legacy         a new fx moves the old record into the store, so
#                         an old fx that still runs reads "signed out"       OldLoginKept
#   b-pick-rewrites-legacy  a team pick in a chat on the old record rewrites
#                         the record's team, so the record's other chats
#                         lose their login                                   NoLostLogin
#   b-unreadable-ended    a Keychain timeout marks the login ended           NoFalseEnded
#   b-switch-all-every-chat  switch-all also moves chats that do not wait    NoSilentMove
#   b-team-pick-copies-token  a team pick copies the token into a credential
#                         of its own, so two teams redeem it                 NoSpentRefresh
#   b-sign-in-writes-other-account  a sign-in of account Y writes account X's
#                         credential                                         NoLostLogin
#   b-legacy-fallback-any-key  the old record read in place, while the store
#                         cannot open, serves a chat on another key          NoSilentMove
#   b-resume-moves-process  a resume moves every chat of its process       NoSilentMove
#   b-renewal-moves-other-chat  a renewal's login goes to every chat of the
#                         process (the shared app.auth selection)            NoSilentMove
#   b-pick-moves-window   a pick for one chat moves the window's other chats NoSilentMove
#   b-ended-reaches-other-key  a refusal of one key shows "login ended" in
#                         the process's chats on another key                 EndedOnlyOwnKey
#   b-chat-renew-no-reread  a chat renews its own copy without re-reading
#                         the credential under its lock                      NoSpentRefresh
#   b-skip-account-check  a chat sends with whatever the old record holds    NoSilentAccountSwitch
#   b-trust-missing-account  a record with no checked account counts as the
#                         chat's account                                     NoSilentAccountSwitch
#   b-mismatch-drops-record  a check that finds another account drops the
#                         old record, so old fx is signed out                OldLoginKept
#   b-send-record-team    a chat sends under the record's team after an old
#                         fx moved it                                        NoSilentMove
#   b-pick-skips-learn    a team pick on the old record files its entries
#                         without the account it could learn, so a chat on
#                         them follows an old fx's sign-in to another
#                         account                                            NoSilentAccountSwitch
#   b-process-account-first  the process's account outranks a differing entry
#                         account, so with a key per chat a chat on an entry
#                         picked for one account sends another's tokens
#                         (three events)                                     NoSilentAccountSwitch
#   b-learn-from-record-token  a turn's model pick notes the record token's
#                         account in the process, not the turn's, so the
#                         chat's next send follows another account           NoSilentAccountSwitch
#   b-adopt-on-no-answer  a turn's model pick takes the new token when
#                         userinfo does not name both accounts               NoSilentAccountSwitch
#   b-trust-process-check  a turn's model pick takes a token the read matched
#                         with the process's account, which can be another
#                         than the turn's (the removed account_checked)      NoSilentAccountSwitch
#   b-keep-unbound-turn-token  a turn's model pick keeps the turn's token when
#                         it cannot name its account, so a later 401 renewal
#                         takes the saved login of another account
#                         (vercel-labs/fx security finding 286)              NoSilentAccountSwitch
#   b-keep-when-process-differs  a turn's model pick keeps the turn's token
#                         when the process's account is another, so a later
#                         401 renewal takes that account's login             NoSilentAccountSwitch
#   b-mark-record-from-turn  a turn's model pick saves the turn token's
#                         account as the record's fx_account                 NoSilentAccountSwitch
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
# Model-check refresh persistence against an optimistic-revision host OAuth
# store (HostSessionRefresh.tla, src/core/auth/oauth_session.zig HostMutation
# and src/core/auth/credentials.zig). HostSessionRefresh.cfg is the design and
# must pass; current and each mutant must break the invariant it names.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# With --ci <set> it checks the LoginPerTeam configs CI checks: "pr" is the
# login store's configs (design-b-legacy, design-b-legacy-account,
# design-b-limit, and the current-*
# configs but current-hold) and its planted bugs, on each pull request;
# "main-1", "main-2", and "main-3" together are every LoginPerTeam config, on
# each push to main. The other auth configs stay local.
#
# Usage:
#   ./check.sh
#   ./check.sh --ci pr
#   ./check.sh SharedLoginRefresh SharedLoginRefresh-mutant-always-rotate
#   ./check.sh refresh refresh-today-late-clear
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

LPT=LoginPerTeam
LPT_MUTANTS="$LPT-mutant-a-replace-store $LPT-mutant-a-key-lock $LPT-mutant-a-keyed-in-old-item
$LPT-mutant-b-stale-index $LPT-mutant-b-watch-one-key $LPT-mutant-b-watch-one-key-live
$LPT-mutant-b-copy-legacy $LPT-mutant-b-move-legacy $LPT-mutant-b-pick-rewrites-legacy $LPT-mutant-b-unreadable-ended
$LPT-mutant-b-switch-all-every-chat $LPT-mutant-b-team-pick-copies-token $LPT-mutant-b-sign-in-writes-other-account
$LPT-mutant-b-legacy-fallback-any-key $LPT-mutant-b-resume-moves-process
$LPT-mutant-b-renewal-moves-other-chat $LPT-mutant-b-pick-moves-window
$LPT-mutant-b-ended-reaches-other-key $LPT-mutant-b-chat-renew-no-reread
$LPT-mutant-b-skip-account-check $LPT-mutant-b-trust-missing-account
$LPT-mutant-b-mismatch-drops-record $LPT-mutant-b-send-record-team $LPT-mutant-b-pick-skips-learn
$LPT-mutant-b-process-account-first $LPT-mutant-b-learn-from-record-token $LPT-mutant-b-adopt-on-no-answer
$LPT-mutant-b-trust-process-check $LPT-mutant-b-mark-record-from-turn
$LPT-mutant-b-keep-unbound-turn-token $LPT-mutant-b-keep-when-process-differs
$LPT-design-b-sign-in-gate $LPT-mutant-b-digest-after-write $LPT-mutant-b-picker-inactive"
LPT_COMPARED="$LPT-design-b-window $LPT-design-b-chat-renew-chat"
# A refused renewal on "L" needs four events, so it has its own config.
LPT_REFUSAL="$LPT-design-b-legacy-refusal"
# The witnesses of the account check of chats on the old record. Its design
# config, design-b-legacy-account, runs in main-1: main-3 is a long part, and
# main-2's design-a-legacy alone takes from 14 to 26 minutes.
LPT_ACCOUNT_WITNESSES="$LPT-witness-b-account-pause $LPT-witness-b-kept-team
$LPT-witness-b-kept-turn-token $LPT-witness-b-turn-stop"
# The planted bugs of the login store itself, which one login key per fx
# process already has to catch. The others need a key per chat or a resume.
# process-account-first runs in its own PR part because it takes about 4.5 min
# while the other store mutants finish in seconds.
LPT_STORE_MUTANTS_FAST="$LPT-mutant-a-replace-store $LPT-mutant-a-key-lock $LPT-mutant-a-keyed-in-old-item
$LPT-mutant-b-stale-index $LPT-mutant-b-sign-in-writes-other-account $LPT-mutant-b-copy-legacy
$LPT-mutant-b-move-legacy $LPT-mutant-b-pick-rewrites-legacy $LPT-mutant-b-legacy-fallback-any-key
$LPT-mutant-b-unreadable-ended $LPT-mutant-b-team-pick-copies-token $LPT-mutant-b-switch-all-every-chat
$LPT-mutant-b-skip-account-check $LPT-mutant-b-trust-missing-account
$LPT-mutant-b-mismatch-drops-record $LPT-mutant-b-send-record-team $LPT-mutant-b-pick-skips-learn
$LPT-mutant-b-learn-from-record-token $LPT-mutant-b-adopt-on-no-answer
$LPT-mutant-b-trust-process-check $LPT-mutant-b-mark-record-from-turn
$LPT-mutant-b-keep-unbound-turn-token $LPT-mutant-b-keep-when-process-differs
$LPT-design-b-sign-in-gate $LPT-mutant-b-digest-after-write $LPT-mutant-b-picker-inactive"
LPT_PR_1="$LPT-design-b-legacy-account"
LPT_PR_2="$LPT-design-b-limit"
LPT_PR_3="$LPT-mutant-b-process-account-first"
LPT_PR_4="$LPT-design-b-legacy $LPT-current-stuck $LPT-current-lost $LPT-current-move $LPT-current-lines $LPT_STORE_MUTANTS_FAST"
if [ "${1:-}" = "--ci" ]; then
    case "${2:-}" in
    pr) configs="$LPT_PR_1 $LPT_PR_2 $LPT_PR_3 $LPT_PR_4" ;;
    pr-1) configs="$LPT_PR_1" ;;
    pr-2) configs="$LPT_PR_2" ;;
    pr-3) configs="$LPT_PR_3" ;;
    pr-4) configs="$LPT_PR_4" ;;
    main-1) configs="$LPT-design-b-legacy $LPT-current-stuck $LPT-current-lost $LPT-current-move
$LPT-current-lines $LPT-current-hold $LPT-simulate-ideal $LPT-simulate-nonideal $LPT-design-a-limit
$LPT-design-b-legacy-account" ;;
    main-2) configs="$LPT-design-a-legacy $LPT-design-b-limit" ;;
    main-3) configs="$LPT-design-a $LPT-design-b-chat $LPT_COMPARED $LPT_REFUSAL $LPT_ACCOUNT_WITNESSES $LPT_MUTANTS" ;;
    *)
        echo "usage: ./check.sh --ci pr|pr-1|pr-2|pr-3|pr-4|main-1|main-2|main-3" >&2
        exit 2
        ;;
    esac
    # $configs is split on purpose: it holds the config names.
    # shellcheck disable=SC2086
    set -- $configs
fi

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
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
LoginPerTeamMC LoginPerTeam-current-stuck NoStuckChat
LoginPerTeamMC LoginPerTeam-current-lost NoLostLogin
LoginPerTeamMC LoginPerTeam-current-move NoSilentMove
LoginPerTeamMC LoginPerTeam-current-lines OneLinePerProblem
LoginPerTeamMC LoginPerTeam-current-hold NoHeldChat
LoginPerTeamMC LoginPerTeam-design-a -
LoginPerTeamMC LoginPerTeam-design-a-limit -
LoginPerTeamMC LoginPerTeam-design-a-legacy -
LoginPerTeamMC LoginPerTeam-design-b-chat -
LoginPerTeamMC LoginPerTeam-design-b-window -
LoginPerTeamMC LoginPerTeam-design-b-chat-renew-chat -
LoginPerTeamMC LoginPerTeam-design-b-limit -
LoginPerTeamMC LoginPerTeam-design-b-legacy -
LoginPerTeamMC LoginPerTeam-design-b-legacy-refusal -
LoginPerTeamMC LoginPerTeam-design-b-legacy-account -
LoginPerTeamMC LoginPerTeam-witness-b-account-pause NoAccountPause
LoginPerTeamMC LoginPerTeam-witness-b-kept-team NoKeptTeamSend
LoginPerTeamMC LoginPerTeam-witness-b-kept-turn-token NoKeptTurnToken
LoginPerTeamMC LoginPerTeam-witness-b-turn-stop NoTurnStop
LoginPerTeamMC LoginPerTeam-mutant-a-replace-store NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-a-key-lock NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-a-keyed-in-old-item NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-b-stale-index NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-b-watch-one-key NoStuckChat
LoginPerTeamMC LoginPerTeam-mutant-b-watch-one-key-live temporal
LoginPerTeamMC LoginPerTeam-mutant-b-copy-legacy NoSpentRefresh
LoginPerTeamMC LoginPerTeam-mutant-b-move-legacy OldLoginKept
LoginPerTeamMC LoginPerTeam-mutant-b-pick-rewrites-legacy NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-b-unreadable-ended NoFalseEnded
LoginPerTeamMC LoginPerTeam-mutant-b-switch-all-every-chat NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-team-pick-copies-token NoSpentRefresh
LoginPerTeamMC LoginPerTeam-mutant-b-sign-in-writes-other-account NoLostLogin
LoginPerTeamMC LoginPerTeam-mutant-b-legacy-fallback-any-key NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-resume-moves-process NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-renewal-moves-other-chat NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-pick-moves-window NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-ended-reaches-other-key EndedOnlyOwnKey
LoginPerTeamMC LoginPerTeam-mutant-b-chat-renew-no-reread NoSpentRefresh
LoginPerTeamMC LoginPerTeam-mutant-b-skip-account-check NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-trust-missing-account NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-mismatch-drops-record OldLoginKept
LoginPerTeamMC LoginPerTeam-mutant-b-send-record-team NoSilentMove
LoginPerTeamMC LoginPerTeam-mutant-b-pick-skips-learn NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-process-account-first NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-learn-from-record-token NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-adopt-on-no-answer NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-trust-process-check NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-mark-record-from-turn NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-keep-unbound-turn-token NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-mutant-b-keep-when-process-differs NoSilentAccountSwitch
LoginPerTeamMC LoginPerTeam-design-b-sign-in-gate -
LoginPerTeamMC LoginPerTeam-mutant-b-digest-after-write NoEarlyOwnResend
LoginPerTeamMC LoginPerTeam-mutant-b-picker-inactive GateTeamPickerVisible
LoginPerTeamMC LoginPerTeam-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
LoginPerTeamMC LoginPerTeam-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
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
HostSessionRefresh HostSessionRefresh -
HostSessionRefresh HostSessionRefresh-current NoLostTokenOnSingleRace
HostSessionRefresh HostSessionRefresh-mutant-clobber-team TeamPreserved
HostSessionRefresh HostSessionRefresh-mutant-skip-owner NoOverwriteForeign
HostSessionRefresh HostSessionRefresh-mutant-overwrite-rot NoOverwriteOtherRot
HostSessionRefresh HostSessionRefresh-mutant-adopt-first NoLostTokenOnSingleRace
HostSessionRefresh HostSessionRefresh-mutant-resurrect NoResurrection
HostSessionRefresh HostSessionRefresh-mutant-unbounded BoundedSaves
VERDICTS
login_routes_unreached || status=1
exit "$status"
