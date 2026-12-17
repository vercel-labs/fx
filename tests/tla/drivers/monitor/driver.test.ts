// Compare the built fx with the recovery graph, then replay its trace in TLC.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { loadGraph } from "../graph.mjs";
import { artifacts, binary, targetHelpers, targetModule } from "../lib/context";
import { TLA_ROOT, runTlc, writeJson } from "../lib/tlc";

const TIMEOUT = 120_000;
const STEP_TIMEOUT = 30_000;
const SPEC_DIR = join(TLA_ROOT, "monitor");
const MONITOR_ON = { experimental: { monitor: true }, session_titles: false };
const BASE_ENV = { FX_SOUND: "0", FX_TRACE_SCOPES: "wiring,monitor" };
const AUTO_ACTS = new Set(["reconcile", "deliver_legacy", "launch", "complete", "commit_stop"]);

type GraphState = {
  act?: { name: string; kind?: string };
  live: { sess: string; watch: string; kind: string; inFlight: boolean; legacyQueued: boolean };
  obs: { legacyDelivered: number };
};

type LoadedGraph = {
  states: Map<string, GraphState>;
  next: Map<string, Set<string>>;
  init: string;
};

type TraceObs = {
  op: "open" | "start" | "settled" | "stop" | "close";
  kind: "none" | "reminder" | "sched";
  watch: "none" | "active" | "stopped";
  inFlight: boolean;
  legacyDelivered: number;
  invokedAgent: boolean;
};

type MenuSnapshot = {
  active: boolean;
  hasId: (id: string) => boolean;
  pane: string;
};

function recordPath(profile: { home: string }, sessionId: string): string {
  return join(profile.home, ".fx", "monitors", `${sessionId}.json`);
}

function readSavedDeadline(profile: { home: string }, sessionId: string, monitorId: string): number | null {
  const path = recordPath(profile, sessionId);
  if (!existsSync(path)) return null;
  try {
    const parsed = JSON.parse(readFileSync(path, "utf8")) as {
      monitors?: Array<Record<string, unknown>>;
    };
    const entry = parsed.monitors?.find((item) => item.id === monitorId);
    if (!entry) return null;
    const due = entry.next_run_ms;
    return typeof due === "number" && Number.isFinite(due) ? due : null;
  } catch {
    return null;
  }
}

async function inspectMonitorMenu(session: {
  sendText: (text: string) => Promise<void>;
  sendKeys: (keys: string) => Promise<void>;
  waitForPane: (pred: (pane: string) => boolean, ms: number) => Promise<string>;
  waitForComposer: (ms: number) => Promise<void>;
}): Promise<MenuSnapshot> {
  await session.sendText("/monitor");
  const pane = await session.waitForPane(
    (text: string) => /Monitors [1-9]/.test(text) || text.includes("No monitors are running."),
    STEP_TIMEOUT,
  );
  await session.sendKeys("Escape");
  await session.waitForPane(text => !text.includes("esc close") && !text.includes("No monitors are running.") && !/Monitors [1-9]/.test(text), STEP_TIMEOUT);
  await session.waitForComposer(STEP_TIMEOUT);
  const active = /Monitors [1-9]/.test(pane);
  return {
    active,
    hasId: (id: string) => pane.includes(id),
    pane,
  };
}

async function buildDesignAGraph(name: string, initLegacy: boolean): Promise<LoadedGraph> {
  const dir = join(artifacts, name, "graph");
  mkdirSync(dir, { recursive: true });
  const cfg = [
    "SPECIFICATION GraphSpec",
    "CONSTANTS",
    '  Design = "A"',
    '  Mutant = "none"',
    "  AllowFailures = FALSE",
    "  MaxTime = 4",
    "  MaxGen = 3",
    "  MaxJournal = 2",
    "  MaxRestarts = 1",
    `  InitLegacy = ${initLegacy ? "TRUE" : "FALSE"}`,
    "INVARIANTS",
    "  TypeOK",
    "  StopConfirmedBeforeAck",
    "  FailedWriteKeepsLastValid",
    "  OneOwner",
    "  OldRecordsAsDataOnly",
    "  ReminderNoProcess",
    "  SingleActiveRun",
    "  PausedStoppedStayOff",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
  writeFileSync(join(dir, "graph.cfg"), cfg);
  const dotPath = join(dir, "graph.dot");
  const run = await runTlc(
    dir,
    "MonitorRecoveryGraph",
    "graph.cfg",
    ["MonitorRecovery.tla", "MonitorRecoveryGraph.tla"],
    SPEC_DIR,
    ["-dump", "dot,actionlabels", dotPath],
  );
  if (run.exitCode !== 0) {
    throw new Error(`failed to dump MonitorRecoveryGraph (${name}): exit ${run.exitCode}\n${run.output}`);
  }
  return (await loadGraph(dotPath)) as LoadedGraph;
}

function settledStates(graph: LoadedGraph, startId: string): Set<string> {
  const seen = new Set<string>([startId]);
  const queue = [startId];
  const quiet = new Set<string>();
  while (queue.length > 0) {
    const id = queue.shift()!;
    const succ = [...(graph.next.get(id) ?? [])].filter((to) => to !== id);
    const autos = succ.filter((to) => AUTO_ACTS.has(graph.states.get(to)?.act?.name ?? ""));
    if (autos.length === 0) quiet.add(id);
    for (const to of autos) {
      if (!seen.has(to)) {
        seen.add(to);
        queue.push(to);
      }
    }
  }
  return quiet;
}

function viewGraphState(state: GraphState): string {
  return JSON.stringify({
    sess: state.live.sess,
    watch: state.live.watch,
    kind: state.live.watch === "active" ? state.live.kind : "none",
    inFlight: state.live.inFlight,
    legacyDelivered: state.obs.legacyDelivered,
  });
}

function advanceGraph(
  graph: LoadedGraph,
  current: Set<string>,
  actName: string,
  actKind: string | undefined,
  observedView: string,
): { next: Set<string>; allowed: string[] } {
  const next = new Set<string>();
  const allowed = new Set<string>();
  for (const from of current) {
    for (const to of graph.next.get(from) ?? []) {
      const act = graph.states.get(to)?.act;
      if (!act || act.name !== actName) continue;
      if (actKind !== undefined && act.kind !== actKind) continue;
      for (const settled of settledStates(graph, to)) {
        const shown = viewGraphState(graph.states.get(settled)!);
        allowed.add(shown);
        if (shown === observedView) next.add(settled);
      }
    }
  }
  return { next, allowed: [...allowed] };
}

function tlaObs(o: TraceObs): string {
  return `[op |-> "${o.op}", kind |-> "${o.kind}", watch |-> "${o.watch}", inFlight |-> ${
    o.inFlight ? "TRUE" : "FALSE"
  }, legacyDelivered |-> ${o.legacyDelivered}, invokedAgent |-> ${o.invokedAgent ? "TRUE" : "FALSE"}]`;
}

async function checkTraceWithTlc(name: string, initLegacy: boolean, observations: TraceObs[]) {
  const dir = join(artifacts, name, "trace");
  mkdirSync(dir, { recursive: true });
  writeJson(join(dir, "observations.json"), observations);
  writeFileSync(
    join(dir, "MonitorRecoveryObserved.tla"),
    `---- MODULE MonitorRecoveryObserved ----\nEXTENDS Sequences\nObserved == <<\n  ${observations
      .map(tlaObs)
      .join(",\n  ")}\n>>\n====\n`,
  );
  writeFileSync(
    join(dir, "trace.cfg"),
    [
      "SPECIFICATION TraceSpec",
      "CONSTANTS",
      '  Design = "A"',
      '  Mutant = "none"',
      "  AllowFailures = FALSE",
      "  MaxTime = 4",
      "  MaxGen = 3",
      "  MaxJournal = 2",
      "  MaxRestarts = 1",
      `  InitLegacy = ${initLegacy ? "TRUE" : "FALSE"}`,
      "INVARIANTS",
      "  TypeOK",
      "  StopConfirmedBeforeAck",
      "  FailedWriteKeepsLastValid",
      "  StorageBounded",
      "  OneOwner",
      "  ForkStartsClean",
      "  OldRecordsAsDataOnly",
      "  ReminderNoProcess",
      "  SingleActiveRun",
      "  PausedStoppedStayOff",
      "  NotAllMatched",
      "PROPERTIES",
      "  PendingRecordedBeforeLaunch",
      "  OneOwnerWrites",
      "  NoUnknownInFlightRestart",
      "  RestoreOnlyPermittedSafeSameSession",
      "  SafeWorkRestoredOnReopen",
      "  DeniedOrUncertainPaused",
      "  RemindersAreQuiet",
      "  PausedStoppedRemainOff",
      "  NoDuplicateCheckOrEvent",
      "  OverdueCoalesced",
      "  AutoUpgradeSafe",
      "  StoppedNeverRestarts",
      "CHECK_DEADLOCK FALSE",
      "",
    ].join("\n"),
  );
  return await runTlc(
    dir,
    "MonitorRecoveryTrace",
    "trace.cfg",
    ["MonitorRecovery.tla", "MonitorRecoveryTrace.tla"],
    SPEC_DIR,
  );
}

const helpers = await targetHelpers();
const { Profile } = await targetModule("shell-sessions.ts");

test.skipIf(!helpers.tmuxAvailable())(
  "legacy record invokes agent once as data only and never auto-restores (MonitorRecovery design A)",
  async () => {
    const graph = await buildDesignAGraph("legacy-record", true);
    let graphCursor = settledStates(graph, graph.init);

    const profile = new Profile("mon-rec-legacy", binary);
    let passed = false;
    const observations: TraceObs[] = [];
    try {
      profile.settings(MONITOR_ON);
      profile.answer("Seed legacy session.", "LEGACY_SEED_OK");
      profile.answer("were running in this session before it closed", "LEGACY_DATA_NOTED");

      // Create a saved session and plant a pre-recovery legacy record on disk.
      const seed = await profile.launch({ env: BASE_ENV });
      await seed.prompt("Seed legacy session.", "LEGACY_SEED_OK");
      const sessionId = seed.current()!;
      await seed.quit();

      mkdirSync(join(profile.home, ".fx", "monitors"), { recursive: true });
      writeFileSync(
        recordPath(profile, sessionId),
        JSON.stringify(
          {
            next_id: 2,
            monitors: [{ id: "mon-1", label: "legacy-watch", command: "sleep 600" }],
          },
          null,
          2,
        ),
      );

      // 1. Open session with legacy record: must invoke agent once as data, never auto-restore.
      const reqBeforeFirst = profile.gateway.requests.length;
      const first = await profile.launch({ args: ["-r", sessionId], env: BASE_ENV });
      await first.session.waitForReplyAndTurnEnd("LEGACY_DATA_NOTED", STEP_TIMEOUT);
      const firstReqs = profile.gateway.requests.slice(reqBeforeFirst);
      const firstMenu = await inspectMonitorMenu(first.session);

      expect(firstReqs.length).toBe(1);
      expect(firstReqs[0]!.body).toContain("were running in this session before it closed");
      expect(firstReqs[0]!.body).toContain("legacy-watch");
      expect(firstMenu.active).toBe(false);

      const view1 = JSON.stringify({
        sess: "S1",
        watch: "none",
        kind: "none",
        inFlight: false,
        legacyDelivered: 1,
      });
      const step1 = advanceGraph(graph, graphCursor, "open", undefined, view1);
      expect(step1.next.size).toBeGreaterThan(0);
      graphCursor = step1.next;

      observations.push(
        { op: "open", kind: "none", watch: "none", inFlight: false, legacyDelivered: 0, invokedAgent: false },
        { op: "settled", kind: "none", watch: "none", inFlight: false, legacyDelivered: 1, invokedAgent: true },
      );

      await first.quit();
      const close1 = advanceGraph(
        graph,
        graphCursor,
        "close",
        undefined,
        JSON.stringify({ sess: "none", watch: "none", kind: "none", inFlight: false, legacyDelivered: 1 }),
      );
      expect(close1.next.size).toBeGreaterThan(0);
      graphCursor = close1.next;
      observations.push({
        op: "close",
        kind: "none",
        watch: "none",
        inFlight: false,
        legacyDelivered: 1,
        invokedAgent: false,
      });

      // 2. Reopen same session again: zero new gateway calls, still no monitor running.
      const reqBeforeSecond = profile.gateway.requests.length;
      const second = await profile.launch({ args: ["-r", sessionId], env: BASE_ENV });
      const secondMenu = await inspectMonitorMenu(second.session);

      expect(profile.gateway.requests.length).toBe(reqBeforeSecond);
      expect(secondMenu.active).toBe(false);

      const step2 = advanceGraph(graph, graphCursor, "open", undefined, view1);
      expect(step2.next.size).toBeGreaterThan(0);
      graphCursor = step2.next;
      observations.push(
        { op: "open", kind: "none", watch: "none", inFlight: false, legacyDelivered: 1, invokedAgent: false },
        { op: "settled", kind: "none", watch: "none", inFlight: false, legacyDelivered: 1, invokedAgent: false },
      );

      await second.quit();
      const close2 = advanceGraph(
        graph,
        graphCursor,
        "close",
        undefined,
        JSON.stringify({ sess: "none", watch: "none", kind: "none", inFlight: false, legacyDelivered: 1 }),
      );
      expect(close2.next.size).toBeGreaterThan(0);
      observations.push({
        op: "close",
        kind: "none",
        watch: "none",
        inFlight: false,
        legacyDelivered: 1,
        invokedAgent: false,
      });

      // Code -> Spec TLC replay against MonitorRecovery design A.
      const tlc = await checkTraceWithTlc("legacy-record", true, observations);
      expect(tlc.violated).toBe("NotAllMatched");
      passed = true;
    } finally {
      await profile.close(!passed);
    }
  },
  TIMEOUT,
);

type RecoveryScenario = {
  name: string;
  kind: "reminder" | "sched";
  prompt: string;
  startedReply: string;
  toolArgs: Record<string, unknown>;
};

const SCENARIOS: RecoveryScenario[] = [
  {
    name: "future-reminder-1d",
    kind: "reminder",
    prompt: "Start future daily reminder.",
    startedReply: "REMINDER_STARTED_OK",
    toolArgs: {
      action: "start",
      every: "1d",
      prompt: "Review release checklist",
      label: "release-check",
    },
  },
  {
    name: "scheduled-echo-green-5m",
    kind: "sched",
    prompt: "Start scheduled green check.",
    startedReply: "SCHED_STARTED_OK",
    toolArgs: {
      action: "start",
      every: "5m",
      command: "echo green",
      label: "green-check",
    },
  },
];

for (const sc of SCENARIOS) {
  test.skipIf(!helpers.tmuxAvailable())(
    `${sc.name}: open/start/close/reopen/stop/reopen matches MonitorRecovery design A`,
    async () => {
      const graph = await buildDesignAGraph(sc.name, false);
      let graphCursor = settledStates(graph, graph.init);

      const profile = new Profile(`mon-rec-${sc.kind}`, binary);
      let passed = false;
      const observations: TraceObs[] = [];
      try {
        profile.settings(MONITOR_ON);
        profile.script(sc.prompt, [
          () => helpers.fakeGatewayToolCall("start_1", "monitor", sc.toolArgs),
          () => helpers.fakeGatewayFinalText(sc.startedReply),
        ]);
        profile.answer("were running in this session before it closed", "UNEXPECTED_RESTART_NOTE");

        // 1. Open fresh session.
        const first = await profile.launch({ env: BASE_ENV });
        const open1 = advanceGraph(
          graph,
          graphCursor,
          "open",
          undefined,
          JSON.stringify({ sess: "S1", watch: "none", kind: "none", inFlight: false, legacyDelivered: 0 }),
        );
        expect(open1.next.size).toBeGreaterThan(0);
        graphCursor = open1.next;
        observations.push(
          { op: "open", kind: "none", watch: "none", inFlight: false, legacyDelivered: 0, invokedAgent: false },
          { op: "settled", kind: "none", watch: "none", inFlight: false, legacyDelivered: 0, invokedAgent: false },
        );

        // 2. Start monitor and observe settled active mon-1.
        await first.session.sendText(sc.prompt);
        await first.session.waitForReplyAndTurnEnd(sc.startedReply, STEP_TIMEOUT);
        const indicator = sc.kind === "reminder" ? "1 reminder" : "waiting on 1 monitor";
        await first.session.waitForText(indicator, STEP_TIMEOUT);
        const sessionId = first.current()!;
        if (sc.kind === "sched") {
          const record = recordPath(profile, sessionId);
          await first.session.waitForPane(() => {
            if (!existsSync(record)) return false;
            const entry = JSON.parse(readFileSync(record, "utf8")).monitors[0];
            return entry?.first_run_done === true && entry.in_flight === false && entry.baseline?.exit_code === 0;
          }, STEP_TIMEOUT);
        }
        const startMenu = await inspectMonitorMenu(first.session);
        expect(startMenu.active).toBe(true);
        expect(startMenu.hasId("mon-1")).toBe(true);

        const startedView = JSON.stringify({
          sess: "S1",
          watch: "active",
          kind: sc.kind,
          inFlight: false,
          legacyDelivered: 0,
        });
        const startStep = advanceGraph(graph, graphCursor, "start", sc.kind, startedView);
        expect(startStep.next.size).toBeGreaterThan(0);
        graphCursor = startStep.next;
        observations.push(
          { op: "start", kind: sc.kind, watch: "active", inFlight: false, legacyDelivered: 0, invokedAgent: false },
          { op: "settled", kind: sc.kind, watch: "active", inFlight: false, legacyDelivered: 0, invokedAgent: false },
        );

        // 3. Close cleanly and capture saved future deadline.
        await first.quit();
        const savedDeadline = readSavedDeadline(profile, sessionId, "mon-1");
        expect(savedDeadline).not.toBeNull();
        expect(savedDeadline!).toBeGreaterThan(Date.now());

        const close1 = advanceGraph(
          graph,
          graphCursor,
          "close",
          undefined,
          JSON.stringify({ sess: "none", watch: "none", kind: "none", inFlight: false, legacyDelivered: 0 }),
        );
        expect(close1.next.size).toBeGreaterThan(0);
        graphCursor = close1.next;
        observations.push({
          op: "close",
          kind: "none",
          watch: "none",
          inFlight: false,
          legacyDelivered: 0,
          invokedAgent: false,
        });

        // 4. Reopen same session: Design A must restore mon-1 quietly with preserved id,
        // preserved deadline, and zero new gateway calls.
        const reqBeforeReopen = profile.gateway.requests.length;
        const second = await profile.launch({ args: ["-r", sessionId], env: BASE_ENV });
        await second.session.waitForPane(
          (pane: string) => pane.includes(indicator) || pane.includes("UNEXPECTED_RESTART_NOTE"),
          STEP_TIMEOUT,
        );
        const reopenMenu = await inspectMonitorMenu(second.session);
        const newGatewayCalls = profile.gateway.requests.length - reqBeforeReopen;
        const reopenedDeadline = readSavedDeadline(profile, sessionId, "mon-1");
        const observedReopenWatch: "active" | "none" = reopenMenu.active ? "active" : "none";

        observations.push(
          { op: "open", kind: "none", watch: "none", inFlight: false, legacyDelivered: 0, invokedAgent: false },
          {
            op: "settled",
            kind: reopenMenu.active ? sc.kind : "none",
            watch: observedReopenWatch,
            inFlight: false,
            legacyDelivered: 0,
            invokedAgent: newGatewayCalls > 0,
          },
        );

        // Check both Spec -> Code graph transition and Code -> Spec TLC trace on reopen.
        const reopenView = JSON.stringify({
          sess: "S1",
          watch: observedReopenWatch,
          kind: reopenMenu.active ? sc.kind : "none",
          inFlight: false,
          legacyDelivered: 0,
        });
        const reopenStep = advanceGraph(graph, graphCursor, "open", undefined, reopenView);

        expect(reopenStep.allowed).toEqual([startedView]);
        expect(reopenStep.next.size).toBeGreaterThan(0);
        expect(reopenMenu.active).toBe(true);
        expect(reopenMenu.pane).not.toContain("paused");
        expect(reopenMenu.hasId("mon-1")).toBe(true);
        expect(newGatewayCalls).toBe(0);
        expect(reopenedDeadline).toBe(savedDeadline);
        graphCursor = reopenStep.next;

        // 5. Stop mon-1 cleanly via /monitor stop mon-1 (zero gateway calls).
        const reqBeforeStop = profile.gateway.requests.length;
        await second.session.sendText("/monitor stop mon-1");
        await second.session.waitForText("Monitor mon-1 stopped.", STEP_TIMEOUT);
        const postStopMenu = await inspectMonitorMenu(second.session);
        expect(postStopMenu.active).toBe(false);
        expect(profile.gateway.requests.length).toBe(reqBeforeStop);

        const stoppedView = JSON.stringify({
          sess: "S1",
          watch: "stopped",
          kind: "none",
          inFlight: false,
          legacyDelivered: 0,
        });
        const stopStep = advanceGraph(graph, graphCursor, "stop", undefined, stoppedView);
        expect(stopStep.next.size).toBeGreaterThan(0);
        graphCursor = stopStep.next;
        observations.push(
          { op: "stop", kind: sc.kind, watch: "stopped", inFlight: false, legacyDelivered: 0, invokedAgent: false },
          { op: "settled", kind: "none", watch: "stopped", inFlight: false, legacyDelivered: 0, invokedAgent: false },
        );

        await second.quit();
        const close2 = advanceGraph(
          graph,
          graphCursor,
          "close",
          undefined,
          JSON.stringify({ sess: "none", watch: "none", kind: "none", inFlight: false, legacyDelivered: 0 }),
        );
        expect(close2.next.size).toBeGreaterThan(0);
        graphCursor = close2.next;
        observations.push({
          op: "close",
          kind: "none",
          watch: "none",
          inFlight: false,
          legacyDelivered: 0,
          invokedAgent: false,
        });

        // 6. Reopen again after stop: stopped monitor stays off with zero new gateway calls.
        const reqBeforeFinalReopen = profile.gateway.requests.length;
        const third = await profile.launch({ args: ["-r", sessionId], env: BASE_ENV });
        const finalMenu = await inspectMonitorMenu(third.session);
        expect(profile.gateway.requests.length).toBe(reqBeforeFinalReopen);
        expect(finalMenu.active).toBe(false);

        const finalOpen = advanceGraph(graph, graphCursor, "open", undefined, stoppedView);
        expect(finalOpen.next.size).toBeGreaterThan(0);
        graphCursor = finalOpen.next;
        observations.push(
          { op: "open", kind: "none", watch: "none", inFlight: false, legacyDelivered: 0, invokedAgent: false },
          { op: "settled", kind: "none", watch: "stopped", inFlight: false, legacyDelivered: 0, invokedAgent: false },
        );

        await third.quit();
        expect(profile.gateway.requests.length).toBe(reqBeforeFinalReopen);
        observations.push({
          op: "close",
          kind: "none",
          watch: "none",
          inFlight: false,
          legacyDelivered: 0,
          invokedAgent: false,
        });

        // Code -> Spec TLC replay of the complete open/start/close/reopen/stop/reopen trace.
        const tlc = await checkTraceWithTlc(sc.name, false, observations);
        expect(tlc.violated).toBe("NotAllMatched");
        passed = true;
      } finally {
        await profile.close(!passed);
      }
    },
    TIMEOUT,
  );
}
