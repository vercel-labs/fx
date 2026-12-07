#!/bin/sh
# Model-check libfx's socket model with TLC and require each config's expected
# verdict.
#
# sockets.cfg is the design: every rule must hold.
#
# sockets-today.cfg is libfx before F12 (history): in auto mode, a dynamic tool
# ran after an automatic review, with no question to the host, so
# AskWithoutPolicy must fail. sockets-today-sdk.cfg is the SDK before F13
# (history): once a question reached it, its "cancelled" answer refused the
# call, so SdkAnswersYes must fail there. Both stay as controls for those rules.
# sockets.cfg is what libfx runs now. Every other rule holds in both.
#
# Each sockets-mutation-*.cfg plants one defect, a single guarded branch in
# Sockets.tla (see mutations.json). The named rule must catch it:
#
#   empty-at-start         a provider tool on at the start             EmptyAtStart
#   only-host-tools        a tool libfx ships, never registered        OnlyHostTools
#   ask-without-policy     a call runs before the host answers yes     AskWithoutPolicy
#   sdk-answers-no         the SDK answers no with no policy           SdkAnswersYes
#   unoffered-runs         an answer the question did not offer runs   AskWithoutPolicy
#   unregistered-no-error  an unknown name never gets the tool error   UnregisteredIsToolError
#   provider-offered       a provider tool offered before it is on     ProviderToolsOffUntilOn
#   own-effect             libfx writes a file on its own              NoOwnEffects
#   power-off-runs         a call runs after power is off              PowerOffStops
#   post-tool-early        PostToolUse runs before its tool            HookOrder
#   drop-on-failure        a failed write's lease is no longer tracked  LeaseGivenBack
#   own-credential         the engine reads the credential store       HostProviderOnly
#   authority-kept         a call's authority outlives the call        LiveAuthorityPerCall
#   engine-hooks           the engine runs a hook with no hooks socket HooksThroughSocket
#   engine-stats           the engine stats an instruction file itself WorkspaceThroughSocket
#   engine-resolves        the engine resolves a call's paths itself   WorkspaceThroughSocket
#   engine-grant-stat      the engine stats a grant's target itself    WorkspaceThroughSocket
#   engine-walks-change    the engine walks a file change itself       WorkspaceThroughSocket
#   engine-reviews         the engine makes a review record itself     ReviewThroughSocket
#   engine-reads-profile   the engine reads a profile's files itself   ProfilesThroughSocket
#   core-owns-trace        the MCP core traces to a sink of its own    TraceThroughSocket
#   engine-reads-snapshot  the engine reads an image snapshot itself   ImagesThroughSocket
#   engine-renders         the engine renders a reply for its host     RenderedByFrontEnd
#
# sockets-mutation-post-tool-early-others.cfg plants the same defect and checks
# every other rule, which must hold: the defect breaks only HookOrder.
# sockets-mutation-drop-on-failure-others.cfg does the same for LeaseGivenBack,
# sockets-mutation-own-credential-others.cfg for HostProviderOnly,
# sockets-mutation-authority-kept-others.cfg for LiveAuthorityPerCall,
# sockets-mutation-engine-hooks-others.cfg for HooksThroughSocket, and
# sockets-mutation-engine-stats-others.cfg,
# sockets-mutation-engine-resolves-others.cfg,
# sockets-mutation-engine-grant-stat-others.cfg and
# sockets-mutation-engine-walks-change-others.cfg for WorkspaceThroughSocket,
# sockets-mutation-engine-reviews-others.cfg for ReviewThroughSocket, and
# sockets-mutation-engine-reads-profile-others.cfg for ProfilesThroughSocket,
# sockets-mutation-core-owns-trace-others.cfg for TraceThroughSocket,
# sockets-mutation-engine-reads-snapshot-others.cfg for ImagesThroughSocket, and
# sockets-mutation-engine-renders-others.cfg for RenderedByFrontEnd.
#
# sockets-lease.cfg and the drop-on-failure configs run the lease part of the
# model (MCSocketsLease.tla): one call, two writes, a cancel and a person who
# takes the session over. The other configs leave the lease part off.
#
# sockets-creds.cfg, sockets-creds-today.cfg and the own-credential configs run
# the provider part (MCSocketsCreds.tla): the turn's requests, the cache
# warmer's pings, and a refused credential. sockets-creds-today.cfg is the code
# before L17 PR 9 (history): the cache warmer read the credential store itself
# after a refused ping, so HostProviderOnly must fail there.
#
# sockets-authority.cfg and the authority-kept configs run the authority part
# (MCSocketsAuthority.tla): two calls, each of which asks the host for its
# authority before it is asked about or run.
#
# sockets-workspace.cfg, sockets-workspace-today.cfg and the engine-stats
# configs run the workspace part (MCSocketsWorkspace.tla): the stamps of
# delivered instruction files. sockets-workspace-today.cfg is the code before
# L18c (history): the engine stamped a local file by its own stat, so
# WorkspaceThroughSocket must fail there. sockets-targets-today.cfg is the
# code before L18c-2 (history): the engine resolved a call's paths on disk
# itself, so WorkspaceThroughSocket must fail there too, and so must
# sockets-grant-root-today.cfg: the engine stat'd an external grant's target,
# and sockets-change-walk-today.cfg, the code before L18d: the engine walked a
# typed file change's target through the host's tool_admission.
#
# sockets-review.cfg, sockets-review-today.cfg and the engine-reviews configs
# run the review part (MCSocketsReview.tla): a reused review hold's /trace
# record. sockets-review-today.cfg is the code before L18d (history): the
# engine called the host's recordReusedReviewHold itself, so
# ReviewThroughSocket must fail there.
#
# sockets-profiles.cfg, sockets-profiles-today.cfg and the engine-reads-profile
# configs run the profiles part (MCSocketsProfiles.tla): a child's agent
# profile and a saved child's prompt. sockets-profiles-today.cfg is the code
# before L18e (history): the engine read the profile files itself, so
# ProfilesThroughSocket must fail there.
#
# sockets-mcp-trace.cfg and the core-owns-trace configs run the MCP trace part
# (MCSocketsMcpTrace.tla): each MCP core trace step goes to the writer its
# owner handed in. It has no history config: the code before L18f already did.
#
# sockets-images.cfg, sockets-images-today.cfg and the engine-reads-snapshot
# configs run the images part (MCSocketsImages.tla): a verified snapshot
# before a request, a saved session's snapshot, and the unreferenced
# snapshots at a turn's end. sockets-images-today.cfg is the code before
# L18g-6 (history): the engine read the snapshot files itself, so
# ImagesThroughSocket must fail there.
#
# sockets-render.cfg, sockets-render-today.cfg and the engine-renders configs
# run the render part (MCSocketsRender.tla): each reply the front end renders
# from its source, and the engine's text facts of it read from the source.
# sockets-render-today.cfg is fx ask on a terminal before L18g-8 (history):
# the engine rendered the reply for it, so RenderedByFrontEnd must fail there.
#
# UnregisteredIsToolError is temporal: its tool-error part is liveness under the
# weak fairness of ToolError in Spec, so its mutation reports a temporal
# violation.
#
# --driver also runs drivers/libfx/sockets.ts: it runs each case on the built
# artifacts (zig-out/lib/libfx.node, zig-out/bin/fx-core.wasm, zig-out/bin/fx)
# and has TLC check each trace against SocketsTrace.tla. It needs the builds
# first, and it is the one part of this check that runs the real code. CI's
# Model drivers job runs it with --driver after it builds the addon and
# fx-core.wasm, when scripts/detect-ci-need.sh reports a libfx change.
#
# Needs Java 11+ and tla2tools.jar, as ../README.md describes.
#
# Usage:
#   ./check.sh
#   ./check.sh sockets sockets-today
#   ./check.sh --driver
#   TLA2TOOLS_JAR=/path/tla2tools.jar ./check.sh
set -eu

cd "$(dirname "$0")"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh

run_driver=0
configs=""
for arg in "$@"; do
    case "$arg" in
    --driver) run_driver=1 ;;
    *) configs="$configs $arg" ;;
    esac
done
# shellcheck disable=SC2086
set -- $configs

tlc_verdicts "$@" <<'EOF'
MCSockets sockets -
MCSockets sockets-today AskWithoutPolicy
MCSockets sockets-today-sdk SdkAnswersYes
MCSockets sockets-mutation-empty-at-start EmptyAtStart
MCSockets sockets-mutation-only-host-tools OnlyHostTools
MCSockets sockets-mutation-ask-without-policy AskWithoutPolicy
MCSockets sockets-mutation-sdk-answers-no SdkAnswersYes
MCSockets sockets-mutation-unoffered-runs AskWithoutPolicy
MCSockets sockets-mutation-unregistered-no-error temporal
MCSockets sockets-mutation-provider-offered ProviderToolsOffUntilOn
MCSockets sockets-mutation-own-effect NoOwnEffects
MCSockets sockets-mutation-power-off-runs PowerOffStops
MCSockets sockets-mutation-answer-reused AskWithoutPolicy
MCSockets sockets-mutation-post-tool-early HookOrder
MCSockets sockets-mutation-post-tool-early-others -
MCSockets sockets-mutation-engine-hooks HooksThroughSocket
MCSockets sockets-mutation-engine-hooks-others -
MCSocketsLease sockets-lease -
MCSocketsLease sockets-mutation-drop-on-failure LeaseGivenBack
MCSocketsLease sockets-mutation-drop-on-failure-others -
MCSocketsCreds sockets-creds -
MCSocketsCreds sockets-creds-today HostProviderOnly
MCSocketsCreds sockets-mutation-own-credential HostProviderOnly
MCSocketsCreds sockets-mutation-own-credential-others -
MCSocketsAuthority sockets-authority -
MCSocketsAuthority sockets-mutation-authority-kept LiveAuthorityPerCall
MCSocketsAuthority sockets-mutation-authority-kept-others -
MCSocketsWorkspace sockets-workspace -
MCSocketsWorkspace sockets-workspace-today WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-stats WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-stats-others -
MCSocketsWorkspace sockets-targets-today WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-resolves WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-resolves-others -
MCSocketsWorkspace sockets-grant-root-today WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-grant-stat WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-grant-stat-others -
MCSocketsWorkspace sockets-change-walk-today WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-walks-change WorkspaceThroughSocket
MCSocketsWorkspace sockets-mutation-engine-walks-change-others -
MCSocketsReview sockets-review -
MCSocketsReview sockets-review-today ReviewThroughSocket
MCSocketsReview sockets-mutation-engine-reviews ReviewThroughSocket
MCSocketsReview sockets-mutation-engine-reviews-others -
MCSocketsProfiles sockets-profiles -
MCSocketsProfiles sockets-profiles-today ProfilesThroughSocket
MCSocketsProfiles sockets-mutation-engine-reads-profile ProfilesThroughSocket
MCSocketsProfiles sockets-mutation-engine-reads-profile-others -
MCSocketsMcpTrace sockets-mcp-trace -
MCSocketsMcpTrace sockets-mutation-core-owns-trace TraceThroughSocket
MCSocketsMcpTrace sockets-mutation-core-owns-trace-others -
MCSocketsImages sockets-images -
MCSocketsImages sockets-images-today ImagesThroughSocket
MCSocketsImages sockets-mutation-engine-reads-snapshot ImagesThroughSocket
MCSocketsImages sockets-mutation-engine-reads-snapshot-others -
MCSocketsRender sockets-render -
MCSocketsRender sockets-render-today RenderedByFrontEnd
MCSocketsRender sockets-mutation-engine-renders RenderedByFrontEnd
MCSocketsRender sockets-mutation-engine-renders-others -
HostSteer host-steer -
HostSteer host-steer-today NoLoss
HostSteer host-steer-stuck HeldJoins
EOF

if [ "$run_driver" -eq 1 ]; then
    cd ../../..
    bun tests/tla/drivers/libfx/sockets.ts
fi
