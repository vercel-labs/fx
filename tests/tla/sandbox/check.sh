#!/bin/sh
# Model-check sandbox placement and `fx sandbox run` over the Vercel Sandbox CLI
# with TLC, and require each config's expected verdict.
#
# SandboxProvider.tla checks placement, grants, tty refusal, and host stop grace.
# ProviderRun.tla checks `fx sandbox run`: link check before any CLI call,
# nonce-marker exit truth, remote process-group stop + Dekker cancel/pgid guard
# against a late exec, and remote lock/generation guard.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh provider-run-design-a provider-run-mutant-late-exec-no-recheck
set -eu

CDPATH='' cd -- "$(dirname -- "$0")/."
# shellcheck source=tests/tla/lib/tlc.sh
. ../lib/tlc.sh

tlc_verdicts "$@" <<'VERDICTS'
SandboxProvider sandbox-provider -
SandboxProvider grace-today NoOrphanAfterStop
SandboxProvider mutation-local-fallback NoLocalFallback
SandboxProvider mutation-grant-any-placement GrantPerPlacement
SandboxProvider mutation-tty-placed TtyNeverPlaced
SandboxProvider mutation-overwrite-local NoLostLocalEdit
SandboxProvider mutation-trust-missing HonestResult
SandboxProvider mutation-no-timeout OrphanBounded
ProviderRun provider-run-design-a -
ProviderRun provider-run-two-owners -
ProviderRun provider-run-unlinked -
ProviderRun provider-run-mutant-cli-code ExitTruth
ProviderRun provider-run-mutant-signal-only-stop NoOrphanAfterStop
ProviderRun provider-run-mutant-no-cancel-mark NoOrphanAfterStop
ProviderRun provider-run-mutant-late-exec-no-recheck NoOrphanAfterStop
ProviderRun provider-run-mutant-lost-as-125 ExitTruth
ProviderRun provider-run-mutant-grace-short NoOrphanAfterStop
ProviderRun provider-run-mutant-no-remote-lock TreeStableDuringRun
ProviderRun provider-run-mutant-skip-link-check NoCallWithoutLink
ProviderRun provider-run-mutant-no-dirty-check NoSandboxWorkLost
ProviderRun provider-run-mutant-pull-loses-mac-edit NoLostLocalEdit
ProviderRun provider-run-mutant-force-keeps-dirty ForceDiscardsDirty
ProviderRun provider-run-plain -
ProviderRun provider-run-mutant-plain-overwrite-sandbox NoSandboxWorkLost
ProviderRun provider-run-mutant-plain-pull-not-refused NoPlainPullWithoutPath
ProviderRun provider-run-simulate simulate -simulate num=20000 -depth 20 -seed 1
SandboxSweep sandbox-sweep-design -
SandboxSweep sandbox-sweep-mutant-live-worktree LiveWorktreeProtected
SandboxSweep sandbox-sweep-mutant-other-prefix OnlyOwnPrefixRemoved
SandboxSweep sandbox-sweep-mutant-leaves-snapshots NoOrphanSnapshots
SandboxSweep sandbox-sweep-mutant-removes-busy BusyProtected
SandboxProtocol sandbox-protocol-design -
SandboxProtocol sandbox-protocol-mutant-kill-leaves-running NoOrphanOnExit143
SandboxProtocol sandbox-protocol-mutant-crash-reports-zero CrashOrBadFrameExits255
SandboxProtocol sandbox-protocol-mutant-leaks-model-key NoModelKeyInProviderEnv
SandboxProtocol sandbox-protocol-mutant-sweep-foreign SweepOnlyOwnPrefix
SandboxProtocol sandbox-protocol-mutant-builtin-fallback NoSilentFallback
SandboxBase sandbox-base-design -
SandboxBase sandbox-base-mutant-failed-setup-saves FailedSetupKeepsOldBase
SandboxBase sandbox-base-mutant-replace-leaves-old ReplacedOwnBaseRemoved
SandboxBase sandbox-base-mutant-create-foreign NoForeignSnapshotCreate
SandboxBase sandbox-base-mutant-gone-base-no-refuse GoneBaseStopsBeforeCopy
VERDICTS
