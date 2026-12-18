#!/bin/sh
# Model-check the /usage models with TLC and require each config's expected
# verdict.
#
# LeanUsage (src/usage/policy.zig, view.zig): two processes and two identities
# sharing one usage cache, with the refresh timer, the 60-second floor, failure
# backoff, and the UTC day rollover. LeanUsageSmall and LeanUsageDrive must
# pass. The full LeanUsage config explores many more states; run it by name:
#   ./check.sh LeanUsage
#
# UsageModel: the refresh and shared-cache model in ideal conditions (Ideal)
# and with failures, crashes, an unreadable cache, and clock correction
# (Hostile, HostileSwitch). Each must pass.
#
# ConnectedAccounts (src/usage/accounts.zig): every connected account read at
# once, each with its own fetch, floor, timer and cache entry, and configured
# connections listed without a fetch. accounts-design (two accounts, one
# process) and accounts-two-procs (one account, two processes sharing the
# cache) must pass. accounts-current is today's /usage, which reads only the
# active provider, and accounts-design-b reads one account at a time; each
# must break the rule it names. Each accounts-mutant-* removes one guard of
# the design, and the rule it names must catch it:
#
#   manual-overlap       Ctrl+R starts a second fetch     OneFetchPerAccount
#   probe-configured     a configured connection fetched  ConfiguredNeverFetched
#   startup-fetch        a fetch before the first open    NoFetchBeforeOpen
#   timer-skips-floor    the timer ignores a failure      FloorOrManual
#   store-under-current  a reply cached under the new     CacheOwned
#                        sign-in after a switch
#   keep-entry-on-switch a switch keeps the old report    StampOwnIdentity
#   install-any          a late reply shown after switch  StampOwnIdentity
#
# The accounts-simulate-* configs walk larger random behaviors without and
# with failures, sign-outs and switches.
#
# TokenPassUsage: the Token Pass block of /usage, the credits reply beside
# the usage report for one AI Gateway sign-in. tokenpass-design-a (one more
# part of the AI Gateway fetch, asked first; fx builds it) and
# tokenpass-design-b (its own fetch and floor) must pass. tokenpass-current
# is /usage before the block, and must break RefreshAsksTokenPass. Each
# tokenpass-mutant-* removes one guard of design a, and the rule it names
# must catch it:
#
#   report-first         credits asked only after a report  CreditsSurviveReportRefusal
#   null-window          a null window drawn as 0%           WindowOnlyWhenSent
#   fail-clears          a failed request hides the answer   KeepLastAnswer
#   fail-hides-report    a credits failure marks the report  ReportSurvivesCreditsFailure
#   install-any          an answer shown after a switch      StampOwnIdentity
#   startup-fetch        a request before /usage opens       NoFetchBeforeOpen
#
# bun ../drivers/usage/tokenpass/walk.ts --self-check walks the real reader
# along design a and must reject today's code and six planted bugs.
#
# The planted bugs and the runs against real fx TUIs are in ../drivers/usage/:
#   bun ../drivers/usage/model/model.ts           # base configs and planted bugs
#   bun test ../drivers/usage/model/              # replay TLC behaviors in tmux
#   bun ../drivers/usage/lean/drive.ts --traces 4
#   bun ../drivers/usage/accounts/walk.ts --self-check   # ConnectedAccounts
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

if [ "$#" -eq 0 ]; then
    set -- LeanUsageSmall LeanUsageDrive Ideal Hostile HostileSwitch \
        accounts-design accounts-two-procs accounts-current accounts-design-b \
        accounts-mutant-manual-overlap accounts-mutant-probe-configured \
        accounts-mutant-startup-fetch accounts-mutant-timer-skips-floor \
        accounts-mutant-store-under-current accounts-mutant-keep-entry-on-switch \
        accounts-mutant-install-any accounts-simulate-ideal accounts-simulate-nonideal \
        tokenpass-design-a tokenpass-design-b tokenpass-current \
        tokenpass-mutant-report-first tokenpass-mutant-null-window \
        tokenpass-mutant-fail-clears tokenpass-mutant-fail-hides-report \
        tokenpass-mutant-install-any tokenpass-mutant-startup-fetch \
        tokenpass-simulate-ideal tokenpass-simulate-nonideal
fi
tlc_verdicts "$@" <<'EOF'
LeanUsage LeanUsageSmall -
LeanUsage LeanUsage -
LeanUsageDrive LeanUsageDrive - -deadlock
UsageModel Ideal -
UsageModel Hostile -
UsageModel HostileSwitch -
ConnectedAccounts accounts-design -
ConnectedAccounts accounts-two-procs -
ConnectedAccounts accounts-current AllConnectedShown
ConnectedAccounts accounts-design-b RefreshReachesEveryIdle
ConnectedAccounts accounts-mutant-manual-overlap OneFetchPerAccount
ConnectedAccounts accounts-mutant-probe-configured ConfiguredNeverFetched
ConnectedAccounts accounts-mutant-startup-fetch NoFetchBeforeOpen
ConnectedAccounts accounts-mutant-timer-skips-floor FloorOrManual
ConnectedAccounts accounts-mutant-store-under-current CacheOwned
ConnectedAccounts accounts-mutant-keep-entry-on-switch StampOwnIdentity
ConnectedAccounts accounts-mutant-install-any StampOwnIdentity
ConnectedAccounts accounts-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
ConnectedAccounts accounts-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
TokenPassUsage tokenpass-design-a -
TokenPassUsage tokenpass-design-b -
TokenPassUsage tokenpass-current RefreshAsksTokenPass
TokenPassUsage tokenpass-mutant-report-first CreditsSurviveReportRefusal
TokenPassUsage tokenpass-mutant-null-window WindowOnlyWhenSent
TokenPassUsage tokenpass-mutant-fail-clears KeepLastAnswer
TokenPassUsage tokenpass-mutant-fail-hides-report ReportSurvivesCreditsFailure
TokenPassUsage tokenpass-mutant-install-any StampOwnIdentity
TokenPassUsage tokenpass-mutant-startup-fetch NoFetchBeforeOpen
TokenPassUsage tokenpass-simulate-ideal simulate -simulate num=20000 -depth 20 -seed 1
TokenPassUsage tokenpass-simulate-nonideal simulate -simulate num=20000 -depth 20 -seed 1
EOF
