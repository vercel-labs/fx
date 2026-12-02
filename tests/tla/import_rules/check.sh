#!/bin/sh
# Model-check fx's import rules (ImportRules.tla) with TLC and require each
# config's expected verdict, then check the real tree against them.
#
# import-rules.cfg is the design: the guard runs on every pull request, and
# NoNewCrossing, NoStaleLine, FrontDoorOnly, and BaselineShrinks hold over two
# pull requests; import-rules-deep.cfg checks three and runs only without --ci.
# import-rules-today.cfg is fx before the guard, where a pull request can add
# a crossing (NoNewCrossing). import-rules-cutting.cfg adds no imports and
# takes cuts fairly, and the baseline must empty (CutsFinish).
#
# ../drivers/import_rules/check-spec.ts plants each bug below in a copy of
# the model, and the rule it names must catch it:
#
#   direct-only       the guard checks only edges from the roots      NoNewCrossing
#   walk-through-cli  the guard's walk goes on through CLI files      NoStaleLine
#   keep-stale        the guard ignores stale lines                   NoStaleLine
#   line-added        a pull request may also add a baseline line     BaselineShrinks
#   any-door          any file at a module's top level is its door    FrontDoorOnly
#   move-keeps-side   a file moved to the CLI side stays engine       NoNewCrossing
#
# ../drivers/import_rules/driver.ts checks the import graphs of a base commit
# and the working tree against the rules (ImportRulesTrace.tla).
#
# With no argument, check.sh runs the configs, the driver, and the planted
# bugs. With --ci it runs the configs and the driver, as CI does. --base <ref>,
# after --ci when both are given, picks the driver's base commit; without it
# the base is the merge base with origin/main. The baseline is empty, so a base
# that still has a crossing is rejected. Name configs to check only those.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes, Bun, and
# Python 3.
#
# Usage:
#   ./check.sh
#   ./check.sh import-rules-today
#   ./check.sh --base HEAD^1
#   ./check.sh --ci --base HEAD^1
set -eu

ci=false
base=""
if [ "${1:-}" = "--ci" ]; then
    ci=true
    shift
fi
if [ "${1:-}" = "--base" ]; then
    base="${2:?--base needs a commit}"
    shift 2
fi

whole=false
if [ "$#" -eq 0 ]; then
    whole=true
    if [ "$ci" = true ]; then
        set -- import-rules import-rules-today import-rules-cutting
    fi
fi

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

status=0
tlc_verdicts "$@" <<'VERDICTS' || status=1
MCImportRules import-rules -
MCImportRules import-rules-deep -
MCImportRules import-rules-today NoNewCrossing
MCImportRules import-rules-cutting -
VERDICTS

if [ "$whole" = true ]; then
    echo "driver"
    if [ -n "$base" ]; then
        bun ../drivers/import_rules/driver.ts --base "$base" || status=1
    else
        bun ../drivers/import_rules/driver.ts || status=1
    fi
    if [ "$ci" = false ]; then
        echo "planted bugs"
        bun ../drivers/import_rules/check-spec.ts || status=1
    fi
fi
exit "$status"
