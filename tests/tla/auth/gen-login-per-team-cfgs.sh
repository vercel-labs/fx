#!/bin/sh
# Writes the LoginPerTeam-*.cfg configs for LoginPerTeamMC.tla. Run it after
# changing a config's constants here, and check the result in.
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."

# cfg <name> <Design> <start> <accounts> <own ids> <MaxEnv> <MaxGen> <WithLimit> <WithLegacy> <PickScope> <RenewScope> <flag=TRUE ...> -- <INVARIANTS...> [-- <PROPERTIES...>]
#
# <accounts> is MCAcctOne (both teams on one account) or MCAcctTwo (a team
# each); <own ids> is "none" or "two" (o1 and o2, for a moved or copied old
# record, or a copied token). <PickScope> is chat or window, <RenewScope> key or chat. The
# flags are Hold, WithAccountCheck (an old fx that signs in to any account and
# switches teams, and chats that check the account), StartOnOld (new fx starts
# on the old record in place), and the planted bugs.
cfg() {
    name=$1 design=$2 start=$3 acct=$4 own=$5 env=$6 gen=$7 limit=$8 legacy=$9
    pick=${10} renew=${11}
    shift 11
    case "$own" in none) ownids="{}" ;; two) ownids="{o1, o2}" ;; *) echo "bad own ids: $own" >&2; exit 2 ;; esac
    mutants=""
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do mutants="$mutants $1"; shift; done
    shift
    invs=""
    while [ "$#" -gt 0 ] && [ "$1" != "--" ]; do invs="$invs $1"; shift; done
    props=""
    if [ "$#" -gt 0 ]; then shift; props="$*"; fi
    {
        echo "SPECIFICATION Spec"
        echo "CONSTANTS"
        for v in c1 c2 c3 p1 p2 kA kB aX aY o1 o2; do echo "    $v = $v"; done
        echo "    Procs = {p1, p2}"
        echo "    Chats = {c1, c2, c3}"
        echo "    Keys = {kA, kB}"
        echo "    Accounts = {aX, aY}"
        echo "    OwnIds = $ownids"
        echo "    ProcOf <- MCProcOf"
        echo "    StartKey <- $start"
        echo "    AcctOf <- $acct"
        echo "    Design = \"$design\""
        echo "    MaxEnv = $env"
        echo "    MaxGen = $gen"
        echo "    WithLimit = $limit"
        echo "    WithLegacy = $legacy"
        echo "    PickScope = \"$pick\""
        echo "    RenewScope = \"$renew\""
        for m in Hold WithAccountCheck StartOnOld ReplaceWholeStore KeyLockSharedItem StaleIndex WatchOneKey CopyLegacy \
                 MoveLegacy KeyedInOldItem UnreadableIsEnded SwitchAllEveryChat TeamPickCopies SignInWritesOther \
                 LegacyFallbackAnyKey ResumeMovesProcess RenewMovesOther PickMovesWindow \
                 EndedReachesOther RenewNoReread PickRewritesLegacy SkipAccountCheck TrustMissingAccount \
                 MismatchDropsRecord SendRecordTeam PickSkipsLearn ProcessAccountFirst \
                 LearnFromRecordToken AdoptOnNoAnswer TrustProcessCheck MarkRecordFromTurn \
                 KeepUnboundTurnToken KeepWhenProcessDiffers \
                 WithSignInGate DigestAfterWrite KeepPickerInactive; do
            case " $mutants " in *" $m "*) v=TRUE ;; *) v=FALSE ;; esac
            echo "    $m = $v"
        done
        echo "INVARIANTS"
        echo "    TypeOK"
        for i in $invs; do echo "    $i"; done
        if [ -n "$props" ]; then
            echo "PROPERTIES"
            for p in $props; do echo "    $p"; done
        fi
    } >"LoginPerTeam-$name.cfg"
}

ALL="NoStuckChat NoSilentMove OneLinePerProblem NoLostLogin NoSpentRefresh NoFalseEnded"
ALLB="$ALL NoHeldChat EndedOnlyOwnKey"
LIVE="SignInReachesAll LimitEnds"

# Today's code: each config must break the rule it names. current-* is fx
# before the keyed store; current-hold is fx at 2d74228a (one process key, a
# resumed chat held off it).
cfg current-stuck current MCStartAll MCAcctOne none 3 1 FALSE FALSE chat key -- NoStuckChat
cfg current-lost current MCStartAll MCAcctOne none 3 1 FALSE FALSE chat key -- NoLostLogin
cfg current-move current MCStartAll MCAcctOne none 3 1 FALSE FALSE chat key -- NoSilentMove
cfg current-lines current MCStartAll MCAcctOne none 3 1 FALSE FALSE chat key -- OneLinePerProblem
cfg current-hold B MCStartProc MCAcctTwo none 3 1 FALSE FALSE window key Hold -- NoHeldChat

# The designs: every rule holds. In design B each chat has its own key, and
# p1 starts with a chat on each key (MCStartMixed). design-b-chat is fx's
# design (PickScope "chat", RenewScope "key") with a team on each account, so
# a sign-in of one account must leave the other's alone; the compared designs:
# design-b-window moves a window's chats together at a pick, design-b-chat-
# renew-chat has both teams on one credential, each chat renewing its own
# copy (invariants only: the renewal's scope changes no liveness rule, which
# the others check, and liveness would take it from 30 s to 5 min); design-b-limit has both teams on one account, with team picks and a
# limit per team; design-b-legacy has an old fx beside, whose record a new fx
# reads and renews in place, names by reference in the entries of a team
# pick, and removes only at a person's sign-out (OldLoginKept).
cfg design-a A MCStartMixed MCAcctOne none 3 1 FALSE FALSE chat key -- $ALL -- $LIVE
cfg design-a-limit A MCStartMixed MCAcctOne none 3 1 TRUE FALSE chat key -- $ALL -- $LIVE
cfg design-a-legacy A MCStartMixed MCAcctOne none 3 1 FALSE TRUE chat key -- $ALL -- $LIVE
cfg design-b-chat B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key -- $ALLB -- $LIVE
cfg design-b-window B MCStartMixed MCAcctOne none 3 1 FALSE FALSE window key -- $ALLB -- $LIVE
cfg design-b-chat-renew-chat B MCStartMixed MCAcctOne none 3 1 FALSE FALSE chat chat -- $ALLB
cfg design-b-limit B MCStartMixed MCAcctOne none 3 1 TRUE FALSE chat key -- $ALLB -- $LIVE
cfg design-b-legacy B MCStartMixed MCAcctOne two 3 1 FALSE TRUE chat key -- $ALLB -- $LIVE OldLoginKept
# A refused renewal on "L" needs four events (old sign-in, store sign-out,
# pick, refusal); invariants only, as liveness would take it past 4 min.
cfg design-b-legacy-refusal B MCStartMixed MCAcctOne two 4 1 FALSE TRUE chat key -- $ALLB -- OldLoginKept
# design-b-legacy-account starts on the old record in place (c1 and c3, one
# in each process), beside an old fx that signs in again to either account,
# switches the record's team, and renews it, each write dropping the account
# a new fx checked; chats check the account before they send
# (NoSilentAccountSwitch). Invariants only, as design-b-legacy checks the
# liveness rules. A chat on an entry whose account and its process's are
# both known and differ pauses. Two events here; three pass too (65 million
# states, 46 min on 8 CPUs).
#
# The per-chat case, which three events reach: with a key per chat, a
# process learns another account on the record for one chat while another
# of its chats is on an entry picked for the first account. When the
# process's account outranks the entry's (planted bug ProcessAccountFirst,
# as fx first did), that chat sends the other account's tokens; three
# events, as two do not reach it, and TLC finds it in under 2 min.
cfg design-b-legacy-account B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld -- $ALLB NoSilentAccountSwitch -- OldLoginKept
# Witnesses: the model reaches a paused chat, and a send under the chat's own
# team after an older fx moved the record to another team of the account.
cfg witness-b-account-pause B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld -- NoAccountPause
cfg witness-b-kept-team B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld -- NoKeptTeamSend
# A turn's model pick keeps the turn's token, bound to the process's
# account; another stops the turn, as it cannot name the turn's account.
cfg witness-b-kept-turn-token B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld -- NoKeptTurnToken
cfg witness-b-turn-stop B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld -- NoTurnStop

# Planted bugs: each must break the rule it names.
cfg mutant-a-replace-store A MCStartMixed MCAcctOne none 3 1 FALSE FALSE chat key ReplaceWholeStore -- NoLostLogin
cfg mutant-a-key-lock A MCStartMixed MCAcctOne none 3 1 FALSE FALSE chat key KeyLockSharedItem -- NoLostLogin
cfg mutant-a-keyed-in-old-item A MCStartMixed MCAcctOne none 3 1 FALSE TRUE chat key KeyedInOldItem -- NoLostLogin
cfg mutant-b-stale-index B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key StaleIndex -- NoLostLogin
cfg mutant-b-watch-one-key B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key WatchOneKey -- NoStuckChat
cfg mutant-b-watch-one-key-live B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key WatchOneKey -- -- SignInReachesAll
cfg mutant-b-copy-legacy B MCStartMixed MCAcctOne two 3 1 FALSE TRUE chat key CopyLegacy -- NoSpentRefresh
cfg mutant-b-move-legacy B MCStartMixed MCAcctOne two 3 1 FALSE TRUE chat key MoveLegacy -- -- OldLoginKept
cfg mutant-b-pick-rewrites-legacy B MCStartMixed MCAcctOne none 3 1 FALSE TRUE chat key PickRewritesLegacy -- NoLostLogin
cfg mutant-b-unreadable-ended B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key UnreadableIsEnded -- NoFalseEnded
cfg mutant-b-switch-all-every-chat B MCStartMixed MCAcctOne none 3 1 TRUE FALSE chat key SwitchAllEveryChat -- NoSilentMove
cfg mutant-b-team-pick-copies-token B MCStartMixed MCAcctOne two 3 1 FALSE FALSE chat key TeamPickCopies -- NoSpentRefresh
cfg mutant-b-sign-in-writes-other-account B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key SignInWritesOther -- NoLostLogin
cfg mutant-b-legacy-fallback-any-key B MCStartMixed MCAcctOne two 3 1 FALSE TRUE chat key LegacyFallbackAnyKey -- NoSilentMove
cfg mutant-b-resume-moves-process B MCStartProc MCAcctTwo none 3 1 FALSE FALSE chat key ResumeMovesProcess -- NoSilentMove
cfg mutant-b-renewal-moves-other-chat B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key RenewMovesOther -- NoSilentMove
cfg mutant-b-pick-moves-window B MCStartProc MCAcctOne none 3 1 FALSE FALSE chat key PickMovesWindow -- NoSilentMove
cfg mutant-b-ended-reaches-other-key B MCStartMixed MCAcctTwo none 3 1 FALSE FALSE chat key EndedReachesOther -- EndedOnlyOwnKey
cfg mutant-b-chat-renew-no-reread B MCStartMixed MCAcctOne none 3 1 FALSE FALSE chat chat RenewNoReread -- NoSpentRefresh
# The account check of a chat on the old record (WithAccountCheck).
cfg mutant-b-skip-account-check B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld SkipAccountCheck -- NoSilentAccountSwitch
cfg mutant-b-trust-missing-account B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld TrustMissingAccount -- NoSilentAccountSwitch
cfg mutant-b-mismatch-drops-record B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld MismatchDropsRecord -- -- OldLoginKept
cfg mutant-b-send-record-team B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld SendRecordTeam -- NoSilentMove
cfg mutant-b-pick-skips-learn B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld PickSkipsLearn -- NoSilentAccountSwitch
cfg mutant-b-process-account-first B MCStartMixed MCAcctOne none 3 1 FALSE TRUE chat key WithAccountCheck StartOnOld ProcessAccountFirst -- NoSilentAccountSwitch
# A turn's model pick after a 404 (TurnPick).
cfg mutant-b-learn-from-record-token B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld LearnFromRecordToken -- NoSilentAccountSwitch
cfg mutant-b-adopt-on-no-answer B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld AdoptOnNoAnswer -- NoSilentAccountSwitch
cfg mutant-b-trust-process-check B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld TrustProcessCheck -- NoSilentAccountSwitch
cfg mutant-b-mark-record-from-turn B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld MarkRecordFromTurn -- NoSilentAccountSwitch
cfg mutant-b-keep-unbound-turn-token B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld KeepUnboundTurnToken -- NoSilentAccountSwitch
cfg mutant-b-keep-when-process-differs B MCStartMixed MCAcctOne none 2 1 FALSE TRUE chat key WithAccountCheck StartOnOld KeepWhenProcessDiffers -- NoSilentAccountSwitch
# Per-process sign-in save gate digest and team picker activation (WithSignInGate).
cfg design-b-sign-in-gate B MCStartProc MCAcctOne none 2 0 FALSE FALSE chat key WithSignInGate -- $ALLB NoEarlyOwnResend GateTeamPickerVisible
cfg mutant-b-digest-after-write B MCStartProc MCAcctOne none 2 0 FALSE FALSE chat key WithSignInGate DigestAfterWrite -- NoEarlyOwnResend
cfg mutant-b-picker-inactive B MCStartProc MCAcctOne none 2 0 FALSE FALSE chat key WithSignInGate KeepPickerInactive -- GateTeamPickerVisible

# Random runs, longer and with more events than the exhaustive configs.
cfg simulate-ideal B MCStartMixed MCAcctOne two 4 2 TRUE TRUE chat key WithAccountCheck StartOnOld -- $ALLB NoSilentAccountSwitch
cfg simulate-nonideal B MCStartMixed MCAcctTwo two 8 3 TRUE TRUE window chat WithAccountCheck -- $ALLB NoSilentAccountSwitch
