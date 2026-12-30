#!/bin/sh
# Model-checks DurableSession.tla, DurableHandOff.tla, PromptIntake.tla,
# ImageStore.tla, DurableSteer.tla, AgentRouting.tla, UiStreamOrder.tla,
# CancelMark.tla and IdRetention.tla with TLC, confirms each witness is violated, and writes the state graphs
# the drivers in ../drivers/ walk against the code.
#
# Needs Java 11+ and tla2tools.jar:
#   brew install openjdk
#   mkdir -p ~/.local/share/tla
#   curl -fL -o ~/.local/share/tla/tla2tools.jar \
#     https://github.com/tlaplus/tlaplus/releases/latest/download/tla2tools.jar
#
# Then drive the code along the graphs with the drivers in ../drivers/:
#   bun ../drivers/drive.mjs send && bun ../drivers/drive.mjs lookup
#   bun ../drivers/drive.mjs write && bun ../drivers/drive.mjs cutoff
#   bun ../drivers/drive.mjs leased   # the Heartbeat graph, on a World without liveness
#   bun ../drivers/drive.mjs queue    # the QueueHeld graph, on a World whose queue shows it
#   bun ../drivers/drive.mjs handoff  # the hand-off graph: a host stops one worker's process
#   bun ../drivers/drive-intake.mjs   # prompts with images
#   bun ../drivers/drive-images.mjs   # images stored once, across crashes and reopens
#   bun ../drivers/drive-agents.mjs   # AgentRouting
#   bun ../drivers/drive-steer.mjs ideal && bun ../drivers/drive-steer.mjs faults   # DurableSteer
#   bun ../drivers/drive-tenants.mjs   # TenantIsolation
#   bun ../drivers/sdk/ui-order.ts   # UiStreamOrder, with TLC checking each run
#   bun ../drivers/sdk/id-retention.ts   # IdRetention, which writes its own graph
set -eu
CDPATH='' cd -- "$(dirname -- "$0")/."

jar="${TLA2TOOLS_JAR:-$HOME/.local/share/tla/tla2tools.jar}"
[ -f "$jar" ] || { echo "tla2tools.jar not found at $jar (set TLA2TOOLS_JAR)" >&2; exit 2; }
java=""
for candidate in "${JAVA_HOME:+$JAVA_HOME/bin/java}" /opt/homebrew/opt/openjdk/bin/java /usr/local/opt/openjdk/bin/java "$(command -v java 2>/dev/null || true)"; do
    if [ -n "$candidate" ] && [ -x "$candidate" ] && "$candidate" -version >/dev/null 2>&1; then java="$candidate"; break; fi
done
[ -n "$java" ] || { echo "no working Java runtime (set JAVA_HOME or brew install openjdk)" >&2; exit 2; }

# A new private folder per run for logs and TLC state, so nothing planted in
# the temp folder can redirect them. Logs print on failure, so it is removed.
work="$(mktemp -d "${TMPDIR:-/tmp}/libfx-model-tlc.XXXXXX")"
trap 'rm -rf "$work"' EXIT
mkdir -p graphs
status=0
for tool in send lookup write cutoff leased queue; do
    echo "== DurableSession ($tool)"
    if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers 1 -cleanup \
        -metadir "$work/$tool" -dump dot,actionlabels "graphs/$tool" \
        -config "DurableSession-$tool.cfg" DurableSession.tla > "$work/$tool.log" 2>&1; then
        cat "$work/$tool.log"; status=1; continue
    fi
    grep -E 'distinct states|depth of' "$work/$tool.log"
done
# Each witness must break the invariant named after it: it shows the model
# reaches that state. NoSelfStop breaks TwoActiveNeedsFreeze: without the
# self-stop, two workers are active at once with no freeze at all.
# NoClaimFence breaks EffectsAtMostOnce: a claim that counts on a stale read
# continues the turn from before a call with effects started, and runs it
# again. NoCutoffBound breaks HandoffsBounded: without the bound, a call
# that outlasts every delivery is cut off and run again forever.
# LeasedTwoActive breaks NotTwoActive with Heartbeat: a renewed lease ends a
# woken worker's run at its next renewal, not before, so two can still be
# active at once until it lands.
# LookupRunsAhead breaks EveryCallAfterIntent: a lookup starts before its
# intent is in the chain. LookupNewId breaks IdsAtMostOne: a crash before
# that intent lands has the model ask again, under a new execution id.
# WriteRunsAhead breaks OneExecutionId: a write that ran ahead the same way
# would run under two ids, which is why a write waits for its intent.
for pair in UiInOrder:UiInOrder NoStaleShown:NoStaleShown NotTwoActive:NotTwoActive \
    NoSelfStop:TwoActiveNeedsFreeze NoClaimFence:EffectsAtMostOnce NoCutoffBound:HandoffsBounded \
    LeasedTwoActive:NotTwoActive LookupRunsAhead:EveryCallAfterIntent LookupNewId:IdsAtMostOne \
    WriteRunsAhead:OneExecutionId; do
    witness="${pair%%:*}" invariant="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/w-$witness" \
        -config "Witness-$witness.cfg" DurableSession.tla 2>&1 | grep -q -E "Invariant $invariant is violated"; then
        echo "== witness $witness reached"
    else
        echo "== witness $witness NOT reached" >&2; status=1
    fi
done
# DurableHandOff.tla: a host hands one worker's process off, as on SIGTERM
# (agent.handOff()). The lookup graph is the one drive.mjs handoff walks; the
# send config adds a freeze and a call with effects.
echo "== DurableHandOff (lookup)"
if "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers 1 -cleanup \
    -metadir "$work/handoff-lookup" -dump dot,actionlabels "graphs/handoff" \
    -config DurableHandOff-lookup.cfg DurableHandOff.tla > "$work/handoff-lookup.log" 2>&1; then
    grep -E 'distinct states|depth of' "$work/handoff-lookup.log"
else
    cat "$work/handoff-lookup.log"; status=1
fi
echo "== DurableHandOff (send)"
if "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup \
    -metadir "$work/handoff-send" -config DurableHandOff-send.cfg DurableHandOff.tla > "$work/handoff-send.log" 2>&1; then
    grep -E 'distinct states|depth of' "$work/handoff-send.log"
else
    cat "$work/handoff-send.log"; status=1
fi
# Each hand-off witness must break its invariant. Today breaks HandOffReleases:
# SIGTERM ends the process while it holds its lease. TakesWork and Retakes
# break AskedClaimsNothing: an asked worker claims, or takes the session back
# at the bound. YieldFirst breaks YieldMakesProgress, CountsCutoff breaks
# YieldIsNoCutoff, and Continues breaks NotContinued: another worker finishes
# the turn after a hand-off.
for pair in Today:HandOffReleases TakesWork:AskedClaimsNothing Retakes:AskedClaimsNothing \
    YieldFirst:YieldMakesProgress CountsCutoff:YieldIsNoCutoff Continues:NotContinued; do
    witness="${pair%%:*}" invariant="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/hw-$witness" \
        -config "HandOffWitness-$witness.cfg" DurableHandOff.tla 2>&1 | grep -q -E "Invariant $invariant is violated"; then
        echo "== hand-off witness $witness reached"
    else
        echo "== hand-off witness $witness NOT reached" >&2; status=1
    fi
done

# UiStreamOrder.tla: the order a viewer sees a session's UI lines in, which
# check-ui-order.sh checks with its planted mutations.
./check-ui-order.sh || status=1
# DurableSteer.tla: where each message a user sends ends up. The ideal graph
# has no faults, and the faults graph adds cancels, deadline handoffs and
# client retries.
for graph in ideal faults; do
    echo "== DurableSteer ($graph)"
    if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers 1 -cleanup \
        -metadir "$work/steer-$graph" -dump dot,actionlabels "graphs/steer-$graph" \
        -config "DurableSteer-$graph.cfg" DurableSteer.tla > "$work/steer-$graph.log" 2>&1; then
        cat "$work/steer-$graph.log"; status=1; continue
    fi
    grep -E 'distinct states|depth of' "$work/steer-$graph.log"
done
# Each witness turns one rule off and must break the property it protects:
# without Interrupt a steer waits on a streaming reply, without HandBack a
# cancel loses a steer that never reached the model, without JoinBeforeStart
# a steer sent before the first turn starts runs as a turn of its own, and
# without Dedupe a retried steer reaches the model twice.
for pair in NoInterrupt:NoSteerWaitsOnReply NoHandBack:NothingLost \
    NoJoinBeforeStart:PreStartJoins NoDedupe:AtMostOnce; do
    witness="${pair%%:*}" invariant="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/sw-$witness" \
        -config "SteerWitness-$witness.cfg" DurableSteer.tla 2>&1 | grep -q -E "Invariant $invariant is violated"; then
        echo "== steer witness $witness reached"
    else
        echo "== steer witness $witness NOT reached" >&2; status=1
    fi
done

# PromptIntake.tla: how a session object takes prompts in. Deadlock checking
# stays on, since a prompt left waiting forever is a failure there; the
# drive graph is the one drive-intake.mjs walks.
for config in PromptIntake PromptIntake-drive; do
    echo "== $config"
    dump=""
    [ "$config" = PromptIntake-drive ] && dump="-dump dot,actionlabels graphs/intake"
    # shellcheck disable=SC2086 # $dump is two words or none
    if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -cleanup \
        -metadir "$work/$config" $dump -config "$config.cfg" PromptIntake.tla > "$work/$config.log" 2>&1; then
        cat "$work/$config.log"; status=1; continue
    fi
    grep -E 'distinct states|depth of' "$work/$config.log"
done
# NoGate breaks ImageOrder: a prompt that does not wait for an earlier one
# still preparing its images is stored first. NoCloseCheck breaks
# ClosedStopsPreparing: a prompt still preparing when the agent closes is
# stored anyway. GateHeldOnFailure deadlocks: a failed prompt that never
# lets the prompts behind it go leaves them waiting forever. NoWithdraw
# breaks CancelOnlyWhenSent: a prompt that goes on after an abort before
# its send began has its cancel go out before it does.
for pair in NoGate:"Invariant ImageOrder is violated" NoCloseCheck:"Invariant ClosedStopsPreparing is violated" \
    GateHeldOnFailure:"Deadlock reached" NoWithdraw:"Invariant CancelOnlyWhenSent is violated"; do
    witness="${pair%%:*}" expected="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -workers auto -cleanup -metadir "$work/intake-$witness" \
        -config "PromptIntake-$witness.cfg" PromptIntake.tla 2>&1 | grep -q -F "$expected"; then
        echo "== witness PromptIntake-$witness reached"
    else
        echo "== witness PromptIntake-$witness NOT reached" >&2; status=1
    fi
done

# ImageStore.tla: how a session saves each image once and names it. The
# durable config sends prompts through the log; the engine config straight
# to the core; the drive graph is the one drive-images.mjs walks. Deadlock
# checking stays on: an open that can never finish is a failure.
for config in ImageStore ImageStore-engine ImageStore-drive; do
    echo "== $config"
    dump=""
    [ "$config" = ImageStore-drive ] && dump="-dump dot,actionlabels graphs/images"
    # shellcheck disable=SC2086 # $dump is two words or none
    if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -workers auto -cleanup \
        -metadir "$work/$config" $dump -config "$config.cfg" ImageStore.tla > "$work/$config.log" 2>&1; then
        cat "$work/$config.log"; status=1; continue
    fi
    grep -E 'distinct states|depth of' "$work/$config.log"
done
# SendBeforeStore breaks NoDanglingRef: a prompt sent while its image write
# is in flight leaves a record naming an image the store does not hold.
# NameUnstored breaks NoDanglingRef: a checkpoint names an image an older
# libfx saved inline, which the store never held. DropMissing breaks
# OpenExact: an open that drops an image the store lost runs on a history
# that is not the one saved. RetryLands breaks NoDanglingRef: a retry stores
# nothing, so a log that kept its input would name an image never stored.
# KeepAll breaks WindowHeld: a core that keeps every image outgrows the
# window an open can stage. NeedAll breaks FailsOnlyOnLossInWindow: an open
# that stages every named image fails on one the window had dropped.
# ToolBeforeStore breaks NoDanglingRef: a tool result handed to the core
# while its image write is in flight leaves a record naming an image the
# store does not hold. InlineUncounted breaks WindowBound: a window that
# never counts a tool image the store refused holds more than Window images.
for pair in SendBeforeStore:NoDanglingRef NameUnstored:NoDanglingRef DropMissing:OpenExact RetryLands:NoDanglingRef KeepAll:WindowHeld NeedAll:FailsOnlyOnLossInWindow ToolBeforeStore:NoDanglingRef InlineUncounted:WindowBound; do
    witness="${pair%%:*}" invariant="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -workers auto -cleanup -metadir "$work/images-$witness" \
        -config "ImageStore-$witness.cfg" ImageStore.tla 2>&1 | grep -q -F "Invariant $invariant is violated"; then
        echo "== witness ImageStore-$witness reached"
    else
        echo "== witness ImageStore-$witness NOT reached" >&2; status=1
    fi
done

# AgentRouting.tla: which agent runs a session's turns when an app has
# several. Its graph is what ../drivers/drive-agents.mjs walks, with process p2
# lacking one agent; every sender stores its input before it queues it. Drains is checked under fairness, a simulation runs a larger
# config, and each witness breaks RunsOnOwner: NoNames is routing without
# names, as before them, and NoOwnerCheck a worker that runs any session it
# is handed.
# One config today; the loop keeps the shape of the other config loops.
# shellcheck disable=SC2043
for config in send; do
    echo "== AgentRouting ($config)"
    if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers 1 -cleanup \
        -metadir "$work/agents-$config" -dump dot,actionlabels "graphs/agents-$config" \
        -config "AgentRouting-$config.cfg" AgentRouting.tla > "$work/agents-$config.log" 2>&1; then
        cat "$work/agents-$config.log"; status=1; continue
    fi
    grep -E 'distinct states|depth of' "$work/agents-$config.log"
done
# One config today; the loop keeps the shape of the other config loops.
# shellcheck disable=SC2043
for config in drains-send; do
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/agents-$config" \
        -config "AgentRouting-$config.cfg" AgentRouting.tla > "$work/agents-$config.log" 2>&1; then
        echo "== AgentRouting ($config): Drains holds"
    else
        cat "$work/agents-$config.log"; status=1
    fi
done
if "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -simulate num=20000 -depth 50 -deadlock -workers auto -cleanup \
    -metadir "$work/agents-sim" -config AgentRouting-sim.cfg AgentRouting.tla > "$work/agents-sim.log" 2>&1; then
    echo "== AgentRouting (simulation): $(grep -E 'states checked' "$work/agents-sim.log" | tail -1)"
else
    cat "$work/agents-sim.log"; status=1
fi
for witness in NoNames NoOwnerCheck; do
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/w-$witness" \
        -config "Witness-$witness.cfg" AgentRouting.tla 2>&1 | grep -q -E "Invariant RunsOnOwner is violated"; then
        echo "== witness $witness reached"
    else
        echo "== witness $witness NOT reached" >&2; status=1
    fi
done

# TenantIsolation.tla: tenants whose agents share one process, and an
# attacker who can post to its route. Its graph, with every rule on, is what
# ../drivers/drive-tenants.mjs walks; SentRuns is checked under fairness.
# Each witness turns one rule off and must break what it protects:
# TrustBody runs a forged delivery, ShareName runs one tenant's prompt on
# another's agent, RouteByName strands a prompt on another store,
# NoAdmission stores an oversized input, and Today, every rule off as libfx
# was before them, runs a prompt in another tenant's store.
echo "== TenantIsolation (route)"
if ! "$java" -XX:+UseParallelGC -cp "$jar" tlc2.TLC -deadlock -workers 1 -cleanup \
    -metadir "$work/tenants-route" -dump dot,actionlabels graphs/tenants-route \
    -config TenantIsolation-route.cfg TenantIsolation.tla > "$work/tenants-route.log" 2>&1; then
    cat "$work/tenants-route.log"; status=1
else
    grep -E 'distinct states|depth of' "$work/tenants-route.log"
fi
if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/tenants-drains" \
    -config TenantIsolation-drains.cfg TenantIsolation.tla > "$work/tenants-drains.log" 2>&1; then
    echo "== TenantIsolation (drains): SentRuns holds"
else
    cat "$work/tenants-drains.log"; status=1
fi
for pair in "TrustBody:Invariant OnlySentRuns is violated" "ShareName:Invariant RunsOnSenderAgent is violated" \
    "RouteByName:Temporal properties were violated" "NoAdmission:Invariant StoredWithinLimit is violated" \
    "Today:Invariant RunsInSenderStore is violated"; do
    witness="${pair%%:*}" verdict="${pair#*:}"
    if "$java" -cp "$jar" tlc2.TLC -deadlock -workers auto -cleanup -metadir "$work/tw-$witness" \
        -config "TenantWitness-$witness.cfg" TenantIsolation.tla 2>&1 | grep -q -F "$verdict"; then
        echo "== tenant witness $witness reached"
    else
        echo "== tenant witness $witness NOT reached" >&2; status=1
    fi
done

# QueueRecovery.tla: restart recovery on a World the app shares with the
# Workflow SDK. QueueRecovery is libfx as it is and must pass. NoNamespace is
# libfx before its sessions recorded their queue namespace: recovery sends
# them to the Workflow SDK, which fails them. NoBareAck records it but has a
# route that refuses a recovery message when no agent is named "default",
# which the World delivers again. ../drivers/sdk/queue-recovery.ts checks
# runs of the real SDK against it through QueueRecoveryTrace.tla.
echo "== QueueRecovery"
# shellcheck source-path=SCRIPTDIR source=../lib/tlc.sh
. ../lib/tlc.sh
# Every QueueRecovery check runs: this script's arguments are not config names.
# shellcheck disable=SC2119
tlc_verdicts <<'VERDICTS' || status=1
QueueRecovery QueueRecovery -
QueueRecovery QueueRecovery-NoNamespace LibfxRunsNotFailed
QueueRecovery QueueRecovery-NoBareAck RecoveryAckedFirstTime
VERDICTS

# CancelMark.tla: once fx says a turn is cancelled, or its cancel is on
# record, no start after that sends a model request for it, for the engine
# with a host journal on each core and for a durable session. Each planted bug breaks its
# rule: NoMark is fx before the journal mark, ResumeIgnoresMark a resume
# that continues a marked turn, ResumeThenCancel durable.js resuming and only
# then cancelling, SnapshotDropsMark a snapshot taken while the mark stands,
# ResultSkipsSettle a result that says cancelled before the mark is stored,
# SayAtYield a result that says cancelled for a turn the core kept open at
# its yield, AbortFirst a host that aborts the native core's open request
# before the core has the cancel, so the turn ends as a finished one while fx
# says it is cancelled, and WebReadEndsFinished a web core that ends a turn
# whose read the host's cancel aborted as a finished one. A run ends in a state with nothing left to do, so deadlock is
# not checked.
echo "== CancelMark"
# Every CancelMark check runs: this script's arguments are not config names.
# shellcheck disable=SC2119
tlc_verdicts <<'VERDICTS' || status=1
CancelMark CancelMark-engine - -deadlock
CancelMark CancelMark-durable - -deadlock
CancelMark CancelMark-NoMark CancelledTurnNeverSent -deadlock
CancelMark CancelMark-ResumeIgnoresMark CancelledTurnNeverSent -deadlock
CancelMark CancelMark-ResumeThenCancel CancelledTurnNeverSent -deadlock
CancelMark CancelMark-SnapshotDropsMark CancelledTurnNeverSent -deadlock
CancelMark CancelMark-ResultSkipsSettle SaidAfterMark -deadlock
CancelMark CancelMark-SayAtYield CancelledTurnNeverSent -deadlock
CancelMark CancelMark-AbortFirst SaidCancelledEndsCancelled -deadlock
CancelMark CancelMark-web - -deadlock
CancelMark CancelMark-WebReadEndsFinished SaidCancelledEndsCancelled -deadlock
VERDICTS

# IdRetention.tla: what a durable session remembers of the message ids it
# took, across checkpoints. Window is libfx before it kept every id, which
# forgot one past a checkpoint's ordered list and ran it again on a retry,
# and WorkerWrites its worker, which wrote an input with no content for a
# delivery the log forgot; KeepAndWorkerWrites is that worker with every id
# kept. OlderTakesHeld and OlderFromOrder are bugs planted in the fix. Each
# must break its rule. A run ends with nothing left to do, so deadlock is not
# checked. The drive config is the graph ../drivers/sdk/id-retention.ts has
# TLC write and walks.
echo "== IdRetention"
# Every IdRetention check runs: this script's arguments are not config names.
# shellcheck disable=SC2119
tlc_verdicts <<'VERDICTS' || status=1
IdRetention IdRetention - -deadlock
IdRetention IdRetention-drive - -deadlock
IdRetention IdRetention-KeepAndWorkerWrites - -deadlock
IdRetention IdRetention-Window RunsOnce -deadlock
IdRetention IdRetention-WorkerWrites NoBlankTurn -deadlock
IdRetention IdRetention-OlderTakesHeld NothingLost -deadlock
IdRetention IdRetention-OlderFromOrder RemembersTaken -deadlock
VERDICTS

# TerminalEntryFence.tla: fencing of `failed`, `ended`, and `stopped` log
# entries in sdk/durable.js across all-new workers, saved 0.0.21 logs (where
# `a` is omitted), and mixed-version rolling upgrades. Compares Option A
# (AdvanceHead = TRUE: terminal entries advance `head`) and Option B
# (AdvanceHead = FALSE: terminal entries are fenced against `head` without
# advancing it). Option B (NoAdvance) preserves head agreement and handoff
# with 0.0.21 workers during a rolling upgrade, whereas Option A breaks both
# (Mixed-Advance, Mixed-Advance-Handoff). NoAdvance-EarlyClaim records the
# tradeoff of Option B: a concurrent claim using a pre-terminal read still
# wins because `head` did not move. Each planted defect must break its rule:
# UnchainedWrite omits `a` on new writes, DropLegacy rejects legacy entries,
# and LegacyAdvancesHead lets legacy entries advance `head`. The log stops
# growing at initLen + MaxExtra, so deadlock is not checked.
echo "== TerminalEntryFence"
# Every TerminalEntryFence check runs: this script's arguments are not config names.
# shellcheck disable=SC2119
tlc_verdicts <<'VERDICTS' || status=1
TerminalEntryFence TerminalEntryFence-NoAdvance - -deadlock
TerminalEntryFence TerminalEntryFence-LegacyLog-NoAdvance - -deadlock
TerminalEntryFence TerminalEntryFence-Mixed-NoAdvance - -deadlock
TerminalEntryFence TerminalEntryFence-Advance - -deadlock
TerminalEntryFence TerminalEntryFence-LegacyLog-Advance - -deadlock
TerminalEntryFence TerminalEntryFence-NoAdvance-EarlyClaim ClaimSeesPrecedingTerminal -deadlock
TerminalEntryFence TerminalEntryFence-Mixed-Advance OldAndNewAgreeOnHead -deadlock
TerminalEntryFence TerminalEntryFence-Mixed-Advance-Handoff OldAndNewCanHandOff -deadlock
TerminalEntryFence TerminalEntryFence-UnchainedWrite NoStaleNewWorkerKillsLiveTurn -deadlock
TerminalEntryFence TerminalEntryFence-DropLegacy LegacyEntriesPreserved -deadlock
TerminalEntryFence TerminalEntryFence-LegacyAdvancesHead ChainedAfterLegacyPreserved -deadlock
VERDICTS

# CheckpointFence.tla: fencing and scoping durable-session checkpoints without
# advancing the chain head, so seed and legacy checkpoints stay readable and
# older and newer workers coexist. CheckpointFence checks an out-of-band store
# (where stale checkpoints may land and must be skipped), InBand an in-band
# store (where they are refused before landing), and Mixed a rolling upgrade
# with one older and one newer worker. Each planted defect must break its rule.
# A run ends with nothing left to do, so deadlock is not checked.
echo "== CheckpointFence"
# Every CheckpointFence check runs: this script's arguments are not config names.
# shellcheck disable=SC2119
tlc_verdicts <<'VERDICTS' || status=1
CheckpointFence CheckpointFence - -deadlock
CheckpointFence CheckpointFence-InBand - -deadlock
CheckpointFence CheckpointFence-Mixed - -deadlock
CheckpointFence CheckpointFence-UnfencedCheckpoint StaleCheckpointIgnored -deadlock
CheckpointFence CheckpointFence-FoldPastThrough OpenTurnContextPreserved -deadlock
CheckpointFence CheckpointFence-MutableHolder CheckpointHolderMatchesEpoch -deadlock
CheckpointFence CheckpointFence-AllowRewind CheckpointThroughMonotonic -deadlock
CheckpointFence CheckpointFence-DropLegacyCheckpoint LegacyAndSeedPreserved -deadlock
CheckpointFence CheckpointFence-SkipRecheckAfterSnapshot NoCheckpointAfterHandoffOrFailure -deadlock
VERDICTS
exit "$status"
