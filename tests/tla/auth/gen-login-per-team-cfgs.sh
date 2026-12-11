#!/bin/sh
# Writes the LoginPerTeam-*.cfg configs for LoginPerTeamMC.tla. Run it after
# changing a config's constants here, and check the result in.
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."

# cfg <name> <Design> <start> <accounts> <own ids> <MaxEnv> <MaxGen> <WithLimit> <WithLegacy> <mutant=TRUE ...> -- <INVARIANTS...> [-- <PROPERTIES...>]
#
# <accounts> is MCAcctOne (both teams on one account) or MCAcctTwo (a team
# each); <own ids> is "none" or "two" (o1 and o2, for a moved old record or a
# copied token).
cfg() {
    name=$1 design=$2 start=$3 acct=$4 own=$5 env=$6 gen=$7 limit=$8 legacy=$9
    shift 9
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
        for m in ReplaceWholeStore KeyLockSharedItem StaleIndex WatchOneKey CopyLegacy \
                 KeyedInOldItem UnreadableIsEnded SwitchAllEveryChat TeamPickCopies SignInWritesOther \
                 LegacyFallbackAnyKey ResumeMovesProcess; do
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
LIVE="SignInReachesAll LimitEnds"

# Today's code: each config must break the rule it names.
cfg current-stuck current MCStartAll MCAcctOne none 3 1 FALSE FALSE -- NoStuckChat
cfg current-lost current MCStartAll MCAcctOne none 3 1 FALSE FALSE -- NoLostLogin
cfg current-move current MCStartAll MCAcctOne none 3 1 FALSE FALSE -- NoSilentMove
cfg current-lines current MCStartAll MCAcctOne none 3 1 FALSE FALSE -- OneLinePerProblem

# The designs: every rule holds. In design B each process starts on one key
# (MCStartProc); a chat on another key comes from a resume. design-b has a
# team on each account, so a
# sign-in of one account must leave the other's alone; design-b-limit has
# both teams on one account, so they share one credential, with team picks
# and a limit per team; design-b-legacy moves old records into credentials of
# their own.
cfg design-a A MCStartMixed MCAcctOne none 3 1 FALSE FALSE -- $ALL -- $LIVE
cfg design-a-limit A MCStartMixed MCAcctOne none 3 1 TRUE FALSE -- $ALL -- $LIVE
cfg design-a-legacy A MCStartMixed MCAcctOne none 3 1 FALSE TRUE -- $ALL -- $LIVE
cfg design-b B MCStartProc MCAcctTwo none 3 1 FALSE FALSE -- $ALL -- $LIVE
cfg design-b-limit B MCStartProc MCAcctOne none 3 1 TRUE FALSE -- $ALL -- $LIVE
cfg design-b-legacy B MCStartProc MCAcctOne two 3 1 FALSE TRUE -- $ALL -- $LIVE

# Planted bugs: each must break the rule it names. The watch-one-key bugs need
# two keys among the chats one process lets send, which in design B only a
# per-chat switch gives (WithLimit, still design).
cfg mutant-a-replace-store A MCStartMixed MCAcctOne none 3 1 FALSE FALSE ReplaceWholeStore -- NoLostLogin
cfg mutant-a-key-lock A MCStartMixed MCAcctOne none 3 1 FALSE FALSE KeyLockSharedItem -- NoLostLogin
cfg mutant-a-keyed-in-old-item A MCStartMixed MCAcctOne none 3 1 FALSE TRUE KeyedInOldItem -- NoLostLogin
cfg mutant-b-stale-index B MCStartProc MCAcctTwo none 3 1 FALSE FALSE StaleIndex -- NoLostLogin
cfg mutant-b-watch-one-key B MCStartProc MCAcctTwo none 3 1 TRUE FALSE WatchOneKey -- NoStuckChat
cfg mutant-b-watch-one-key-live B MCStartProc MCAcctTwo none 4 1 TRUE FALSE WatchOneKey -- -- SignInReachesAll
cfg mutant-b-copy-legacy B MCStartProc MCAcctOne two 3 1 FALSE TRUE CopyLegacy -- NoSpentRefresh
cfg mutant-b-unreadable-ended B MCStartProc MCAcctTwo none 3 1 FALSE FALSE UnreadableIsEnded -- NoFalseEnded
cfg mutant-b-switch-all-every-chat B MCStartProc MCAcctOne none 3 1 TRUE FALSE SwitchAllEveryChat -- NoSilentMove
cfg mutant-b-team-pick-copies-token B MCStartProc MCAcctOne two 3 1 FALSE FALSE TeamPickCopies -- NoSpentRefresh
cfg mutant-b-sign-in-writes-other-account B MCStartProc MCAcctTwo none 3 1 FALSE FALSE SignInWritesOther -- NoLostLogin
cfg mutant-b-legacy-fallback-any-key B MCStartProc MCAcctOne two 3 1 FALSE TRUE LegacyFallbackAnyKey -- NoSilentMove
cfg mutant-b-resume-moves-process B MCStartProc MCAcctTwo none 3 1 FALSE FALSE ResumeMovesProcess -- NoSilentMove

# Random runs, longer and with more events than the exhaustive configs.
cfg simulate-ideal B MCStartProc MCAcctOne two 4 2 TRUE TRUE -- $ALL
cfg simulate-nonideal B MCStartProc MCAcctTwo two 8 3 TRUE TRUE -- $ALL
