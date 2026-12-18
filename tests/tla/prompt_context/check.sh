#!/bin/sh
# Model-check PromptCache with TLC and require each config's expected verdict.
#
# PromptCache: how fx lays out a model request
# (src/core/agent/runtime/prompt_context.zig, orchestrator.zig
# appendStablePromptContext) and how an explicit-caching provider reuses it
# through AI Gateway with caching "auto". proposed.cfg is fx: the two stable
# markers and workspace-relative paths in the toolbox menu and project rules;
# it and current-holds.cfg must pass. Each current-*.cfg shows a reuse fx missed
# before the markers. gap-history.cfg shows reuse the markers cannot give: the
# turn context sits ahead of the history. Each mutant-*.cfg plants a known-bad
# design that its property must catch; mutant-absolute-paths.cfg is the
# absolute paths fx sent before, which no worktree of the same repository reuses.
#
# p6-remind.cfg and p6-openai-remind.cfg add the reminder a later turn puts on a
# tool result that reaches a folder again; p6-mutant-remind-old-result.cfg puts it
# on the result that carried the rules instead, which PreviousFullyReused catches.
#
# p6-resume.cfg and p6-openai-resume.cfg add the notice a resumed turn carries when
# fx restarted with shell handles in the history; p6-mutant-stale-in-instructions.cfg
# puts it in the instructions, as fx did, which MidSessionKeepsHistory catches.
# p6-overlay.cfg and p6-openai-overlay.cfg add outside changes: the turn context and
# runtime block stay as the session started and a change rides on the message where fx
# noticed it. p6-mutant-overlay-rebuilt.cfg follows the current values on every request,
# as fx did, and p6-mutant-overlay-not-saved.cfg recaptures them when fx restarts;
# MidSessionKeepsHistory catches both. p6-mutant-skill-swapped.cfg swaps a named
# skill's text for a short note on the next turn, as fx did, which
# MidSessionKeepsHistory catches. p6-implicit-context.cfg checks that
# with a change carried on a message, even a family fx sends no markers to
# reads the stable instructions after it, which openai-current-context.cfg
# shows fx did not before.
#
# p6-openai-effort.cfg adds a turn that asks for another reasoning effort on
# GPT-6: the request keeps the session's first effort and an update block rides
# right before that turn's message (D106). p6-mutant-effort-follows-current.cfg
# lets the request's own effort follow the turn, as fx did, which
# MidSessionKeepsHistory catches.
# p6-summary.cfg and p6-openai-summary.cfg add fx's own summary inside a turn: a
# turn that sent an earlier turn's turn context captures the current one there,
# so the next turn sends the same bytes. p6-mutant-summary-stale.cfg keeps the
# earlier copy and saves none, as fx did, which MidSessionKeepsHistory catches.
# p6-openai-effort-summary.cfg turns on both: fx's summary restarts the request's
# effort at the running turn's (D106), and only the request right after a
# summary that changed it may miss the stable prefix. The two mutants above run
# again with both events on (p6-mutant-effort-follows-current-summary.cfg,
# p6-mutant-summary-stale-effort.cfg), and p6-mutant-anchor-restarts-at-effort.cfg
# restarts the effort at an effort turn too, which that exception must not hide.
#
# p6-attach.cfg and p6-openai-attach.cfg add a user turn that attaches a file from a
# folder with its own AGENTS.md, as an ACP client does: its rules ride on that turn's
# own message. p6-mutant-attach-in-instructions.cfg puts them in the instructions for
# that turn, as fx did, which MidSessionKeepsHistory catches.
#
# p6-edit.cfg and p6-openai-edit.cfg add a user turn after the person edited a rule
# file the instructions hold: the change rides on that turn's own message.
# p6-mutant-edit-in-instructions.cfg gathers the rules into the instructions again,
# as fx did, which MidSessionKeepsHistory catches.
# p6-edit-summary.cfg and p6-openai-edit-summary.cfg combine edit, closed_edit,
# deliver, remind and fx's own summary. A summary puts the edited rules in the
# stable prefix (reading PosProfile there and reusing the new prefix on the next
# turn), and scoped rules removed by summary reset delivery and reminder state so
# revisiting delivers them again instead of sending a reminder for removed rules.
# p6-mutant-summary-stale-edit.cfg keeps the stale project rule at summary
# (caught by CurrentProjectRuleAfterSummary), p6-mutant-summary-stale-edit-next-turn.cfg
# catches the late next-turn refresh breaking post-summary cache (MidSessionKeepsHistory),
# and p6-mutant-summary-keeps-scoped.cfg leaves scoped delivery/reminder state set
# after summary removes the rules (caught by ScopedRulesConsistent).
# p6-resummary-edit.cfg and p6-openai-resummary-edit.cfg add a second summary in
# the same turn and a later edit of the rule file: the instructions keep the
# rules the first summary gathered and the later edit rides on its turn's
# message. p6-mutant-resummary-drops-rules.cfg drops the kept rules at the second
# summary, as fx did, so the next turn gathers them again into the instructions,
# which MidSessionKeepsHistory catches.
#
# p6-closed-edit.cfg and p6-openai-closed-edit.cfg add the first turn after fx
# restarted when such a file changed while fx was closed: the session saved the
# rules it sent, so the change rides on that turn's message too. Both also check
# EditReachesModel, as p6-edit.cfg and p6-openai-edit.cfg do.
# p6-current-closed-edit.cfg gathers the rules again in the new process, as fx
# did, which MidSessionKeepsHistory catches, and
# p6-mutant-closed-edit-not-noted.cfg keeps the instructions but not the copies,
# so the edit never reaches the model, which EditReachesModel catches.
#
# The openai-*.cfg configs check the same designs under OpenAI GPT-5.6 and later
# rules (Family = "openai"). openai-mutant-explicit-only.cfg is the agent request
# in explicit-only cache mode, which drops in-session reuse.
#
# Run the real binary and have TLC replay its requests:
#   bun test ../drivers/prompt_context/
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=../lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'EOT'
MCPromptCache proposed - -deadlock
MCPromptCache current-holds - -deadlock
MCPromptCache current-cross-repo CrossRepoReuse -deadlock
MCPromptCache current-same-worktree SameWorktreeReuse -deadlock
MCPromptCache current-context ContextChangeKeepsStable -deadlock
MCPromptCache gap-history ContextChangeKeepsHistory -deadlock
MCPromptCache mutant-every-system Budget -deadlock
MCPromptCache mutant-fence-after-context SameWorktreeReuse -deadlock
MCPromptCache mutant-no-auto SessionReuse -deadlock
MCPromptCache mutant-absolute-paths WorktreeReuse -deadlock
MCPromptCache openai-proposed - -deadlock
MCPromptCache openai-current-holds - -deadlock
MCPromptCache openai-current-cross-repo CrossRepoReuse -deadlock
MCPromptCache openai-current-same-worktree SameWorktreeReuse -deadlock
MCPromptCache openai-current-context ContextChangeKeepsStable -deadlock
MCPromptCache openai-mutant-every-system Budget -deadlock
MCPromptCache openai-mutant-fence-after-context SameWorktreeReuse -deadlock
MCPromptCache openai-mutant-explicit-only SessionReuse -deadlock
MCPromptCache p6-proposed - -deadlock
MCPromptCache p6-proposed-sessions - -deadlock
MCPromptCache p6-openai-proposed - -deadlock
MCPromptCache p6-openai-proposed-sessions - -deadlock
MCPromptCache p6-current-switch MidSessionKeepsHistory -deadlock
MCPromptCache p6-current-deliver MidSessionKeepsHistory -deadlock
MCPromptCache p6-current-skill MidSessionKeepsHistory -deadlock
MCPromptCache p6-openai-current-deliver MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-note-not-saved MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-contract-late ContextChangeKeepsStable -deadlock
MCPromptCache p6-note-claude MidSessionKeepsHistory -deadlock
MCPromptCache p6-note-openai PreviousFullyReused -deadlock
MCPromptCache p6-implicit-proposed - -deadlock
MCPromptCache p6-implicit-context - -deadlock
MCPromptCache p6-implicit-current-deliver MidSessionKeepsHistory -deadlock
MCPromptCache p6-remind - -deadlock
MCPromptCache p6-openai-remind - -deadlock
MCPromptCache p6-mutant-remind-old-result PreviousFullyReused -deadlock
MCPromptCache p6-resume - -deadlock
MCPromptCache p6-openai-resume - -deadlock
MCPromptCache p6-mutant-stale-in-instructions MidSessionKeepsHistory -deadlock
MCPromptCache p6-attach - -deadlock
MCPromptCache p6-openai-attach - -deadlock
MCPromptCache p6-mutant-attach-in-instructions MidSessionKeepsHistory -deadlock
MCPromptCache p6-edit - -deadlock
MCPromptCache p6-openai-edit - -deadlock
MCPromptCache p6-mutant-edit-in-instructions MidSessionKeepsHistory -deadlock
MCPromptCache p6-closed-edit - -deadlock
MCPromptCache p6-openai-closed-edit - -deadlock
MCPromptCache p6-current-closed-edit MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-closed-edit-not-noted EditReachesModel -deadlock
MCPromptCache p6-overlay - -deadlock
MCPromptCache p6-openai-overlay - -deadlock
MCPromptCache p6-mutant-overlay-rebuilt MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-overlay-not-saved MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-skill-swapped MidSessionKeepsHistory -deadlock
MCPromptCache p6-openai-effort - -deadlock
MCPromptCache p6-mutant-effort-follows-current MidSessionKeepsHistory -deadlock
MCPromptCache p6-summary - -deadlock
MCPromptCache p6-openai-summary - -deadlock
MCPromptCache p6-mutant-summary-stale MidSessionKeepsHistory -deadlock
MCPromptCache p6-openai-effort-summary - -deadlock
MCPromptCache p6-mutant-effort-follows-current-summary MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-summary-stale-effort MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-anchor-restarts-at-effort MidSessionKeepsHistory -deadlock
MCPromptCache p6-edit-summary - -deadlock
MCPromptCache p6-openai-edit-summary - -deadlock
MCPromptCache p6-mutant-summary-stale-edit CurrentProjectRuleAfterSummary -deadlock
MCPromptCache p6-mutant-summary-stale-edit-next-turn MidSessionKeepsHistory -deadlock
MCPromptCache p6-mutant-summary-keeps-scoped ScopedRulesConsistent -deadlock
MCPromptCache p6-resummary-edit - -deadlock
MCPromptCache p6-openai-resummary-edit - -deadlock
MCPromptCache p6-mutant-resummary-drops-rules MidSessionKeepsHistory -deadlock
EOT
