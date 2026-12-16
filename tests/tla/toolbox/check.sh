#!/bin/sh
# Model-check the toolbox with TLC and require each config's expected verdict.
#
# toolbox.cfg is the design and must pass. Each toolbox-mutation-*.cfg plants
# one defect, and the rule it names must catch it:
#
#   append-tool        an opened or called tool is added to the tools       ToolsFixed
#   live-menu          the menu follows the catalog's availability          MenuFixed
#   menu-from-live     a resume rebuilds the menu from what is up now       MenuFixed
#   compact-resets-menu  compaction rebuilds the menu from what is up now   MenuFixed
#   compact-forgets-notes  after a compaction, the notes it folded away     Informed
#                        still count as told
#   skip-admission     a run goes ahead when permission was denied          RunNeedsAdmission
#   rerun-after-crash  a resume runs an interrupted call again              AtMostOnce
#   run-needs-open     a run fails unless its entry was opened first        RunWorksWhenAllowed
#   hook-overrides-deny a hook's allow runs a call a configured deny covers ConfiguredDenyWins
#   names-only-hash    fx before descriptions were noted: a changed         DescribedNow
#                        description is never told
#   compact-keeps-desc-note  after a compaction, the description note it    DescribedNow
#                        folded away still counts as told
#   resume-forgets-desc-note  a resume notes the words a saved turn's      DescNotedOnce
#                        description note already told
#   desc-rewrites-menu a turn renders the menu with the description it read MenuFixed
#   compact-forgets-kept-note  after a compaction kept the turn's           DescNotedOnce
#                        description note, the next turn notes it again
#   resume-drops-kept-note  a resume drops a description note the       DescNotedOnce
#                        compaction kept, and notes it again
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh toolbox toolbox-mutation-append-tool
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
Toolbox toolbox -
Toolbox toolbox-mutation-append-tool ToolsFixed
Toolbox toolbox-mutation-live-menu MenuFixed
Toolbox toolbox-mutation-menu-from-live MenuFixed
Toolbox toolbox-mutation-compact-resets-menu MenuFixed
Toolbox toolbox-mutation-compact-forgets-notes Informed
Toolbox toolbox-mutation-skip-admission RunNeedsAdmission
Toolbox toolbox-mutation-rerun-after-crash AtMostOnce
Toolbox toolbox-mutation-run-needs-open RunWorksWhenAllowed
Toolbox toolbox-mutation-hook-overrides-deny ConfiguredDenyWins
Toolbox toolbox-mutation-names-only-hash DescribedNow
Toolbox toolbox-mutation-compact-keeps-desc-note DescribedNow
Toolbox toolbox-mutation-resume-forgets-desc-note DescNotedOnce
Toolbox toolbox-mutation-desc-rewrites-menu MenuFixed
Toolbox toolbox-mutation-compact-forgets-kept-note DescNotedOnce
Toolbox toolbox-mutation-resume-drops-kept-note DescNotedOnce
VERDICTS
