// Runs the built fx along tests/tla/agents/WorkerStart.tla design-a: when a
// chat's worker thread starts, and when it is joined.
//
// Each walk drives the terminal app in tmux against a fake gateway: it opens
// chats with `/launch` or `--instances`, types prompts, closes chats with
// `/close`, and ends fx. After each step that leaves fx quiet the driver
// counts fx's threads in /proc and subtracts the count at the walk's first
// quiet point, where the design has no worker thread alive, which gives the
// worker threads alive. fx's trace says which prompts
// started a thread (`worker_started`) and which chats opened and closed. The
// driver turns the steps into observations, and TLC checks that each run is
// a behavior of the design and keeps its rules (WorkerStartTrace.tla).
//
// The walks cannot reach every action of the model, and these stay with the
// model and the unit tests in src/core/app/app_process_runtime.zig and
// src/main.zig: a report to a chat that has no thread (Admit "mail"; a chat
// gets reports only from subagents its own turns started), a thread start
// that fails (SpawnFails), and work offered to a closed chat that is still
// listed (StopGuard).
//
//   bun test ./tests/tla/drivers/agents/
//   FX_TLA_BIN=<an fx that starts a thread when its chat opens>   must fail: its chats hold threads while idle
//   FX_TLA_AGENTS_WALKS="idle-chats,close-after-work"   runs only those walks
//
// Linux only: it reads /proc. Needs tmux, Java with tla2tools.jar, and a
// built fx (FX_TLA_BIN or zig-out/bin/fx).
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { artifacts, binary, shellQuote, targetHelpers } from "../lib/context";
import { TLA_ROOT, runTlc, writeJson } from "../lib/tlc";

const TIMEOUT = 30_000;
const SPEC_DIR = join(TLA_ROOT, "agents");
// fx's thread count must hold this long before a settle reads it.
const STABLE_MS = 800;

type Step =
  | { settle: true }
  | { launch: true }
  | { prompt: true }
  | { close: true }
  | { exit: true };
type Walk = { name: string; instances?: number; steps: Step[] };
type Obs = { op: "launch" | "admit" | "settle" | "close" | "exit"; chat: string; started: boolean; threads: number };

const settle: Step = { settle: true };
const launch: Step = { launch: true };
const prompt: Step = { prompt: true };
const close: Step = { close: true };
const exit: Step = { exit: true };

// The named edge cases.
const WALKS: Walk[] = [
  // Chats that nobody gave work hold no thread, however many open.
  { name: "idle-chats", steps: [settle, launch, settle, launch, settle, exit] },
  // `--instances` opens its chats with no thread either; a prompt starts one.
  { name: "instances-flag", instances: 3, steps: [settle, prompt, settle, exit] },
  // The first prompt starts the first chat's thread; the next keeps it.
  { name: "first-chat-prompts", steps: [settle, prompt, settle, prompt, settle, exit] },
  // A prompt in a launched chat starts that chat's thread and no other.
  { name: "second-chat-only", steps: [settle, launch, settle, prompt, settle, exit] },
  // Closing a chat that never had work joins nothing.
  { name: "close-idle-chat", steps: [settle, launch, settle, close, settle, exit] },
  // Closing a chat that had work joins its thread.
  { name: "close-after-work", steps: [settle, launch, settle, prompt, settle, close, settle, exit] },
  // Both chats get work, then one closes and the other keeps its thread.
  { name: "both-then-close", steps: [settle, prompt, settle, launch, settle, prompt, settle, close, settle, prompt, settle, exit] },
];

function threadsOf(pid: number): number {
  const status = readFileSync(`/proc/${pid}/status`, "utf8");
  const match = /^Threads:\s+(\d+)$/m.exec(status);
  if (!match) throw new Error(`no thread count for ${pid}`);
  return Number(match[1]);
}

// fx's thread count once it held for STABLE_MS: a thread that ends after its
// work, such as the model catalog's load, must be gone first.
async function stableThreads(pid: number): Promise<number> {
  const deadline = Date.now() + TIMEOUT;
  let last = threadsOf(pid);
  let since = Date.now();
  while (Date.now() < deadline) {
    await Bun.sleep(50);
    const now = threadsOf(pid);
    if (now !== last) {
      last = now;
      since = Date.now();
    } else if (Date.now() - since >= STABLE_MS) {
      return now;
    }
  }
  throw new Error(`fx ${pid}'s thread count never held for ${STABLE_MS} ms`);
}

function traceLines(path: string, event: string): string[] {
  if (!existsSync(path)) return [];
  return readFileSync(path, "utf8").split("\n").filter((line) => line.includes(` event=${event} `) || line.endsWith(` event=${event}`));
}

async function waitFor<T>(what: string, check: () => T | undefined | false, ms = TIMEOUT): Promise<T> {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    const value = check();
    if (value) return value;
    await Bun.sleep(25);
  }
  throw new Error(`timed out waiting for ${what}`);
}

type Run = { observations: Obs[]; exitStatus: number | null; error: string | null };

async function startFx(dir: string, instances: number | undefined) {
  const helpers = await targetHelpers();
  const home = join(dir, "home");
  const workspace = join(dir, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  // Titles off: a title request would start work no step asked for.
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", session_titles: false }));
  const trace = join(dir, "trace.log");
  const gateway = helpers.startDynamicFakeGateway((body: string) => {
    // The newest prompt's token: the request also carries the earlier turns.
    const token = [...body.matchAll(/WSD-(\d+) answer/g)].at(-1)?.[1];
    return helpers.fakeGatewayFinalText(token ? `WSD-ANSWER-${token}` : "WSD-OK");
  });
  const session = await helpers.TmuxSession.create({
    cmd: instances ? `${shellQuote(binary)} --instances ${instances}` : shellQuote(binary),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-worker-start-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "auto",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "host,worker",
    },
    stderrPath: join(dir, "stderr.log"),
    width: 120,
    height: 40,
    remainOnExit: true,
  });
  return { session, gateway, trace };
}

async function runWalk(walk: Walk): Promise<Run> {
  const dir = join(artifacts, walk.name);
  mkdirSync(dir, { recursive: true });
  const { session, gateway, trace } = await startFx(dir, walk.instances);
  const observations: Obs[] = [];
  let error: string | null = null;
  let exitStatus: number | null = null;
  // The chats in the model's names, in the order they opened: "c1" is the
  // first chat, and each launch takes the next name. `shown` is the one on
  // screen, which `/launch` switches to and `/close` leaves.
  const chats = ["c1"];
  let shown = "c1";
  let prompts = 0;
  // fx's thread count at the walk's first settle, where the design has no
  // worker thread alive. The size of the I/O pool that fx's startup grows
  // differs between runs, so each run is its own reference; a launch or an
  // opened chat that held a thread still shows at the next settle.
  let base: number | null = null;
  try {
    await session.waitForComposer(TIMEOUT);
    const pid = session.processPid();
    // Chats --instances opened at startup.
    for (let i = 1; i < (walk.instances ?? 1); i += 1) {
      await waitFor(`startup chat ${i + 1}`, () => traceLines(trace, "instance_launched").length >= i);
      chats.push(`c${chats.length + 1}`);
      observations.push({ op: "launch", chat: chats.at(-1)!, started: false, threads: 0 });
    }
    for (const step of walk.steps) {
      if ("settle" in step) {
        await session.waitForComposer(TIMEOUT);
        const threads = await stableThreads(pid);
        base ??= threads;
        observations.push({ op: "settle", chat: shown, started: false, threads: threads - base });
      } else if ("launch" in step) {
        const before = traceLines(trace, "instance_launched").length;
        await session.sendText("/launch");
        await waitFor("the launched chat", () => traceLines(trace, "instance_launched").length > before);
        chats.push(`c${chats.length + 1}`);
        shown = chats.at(-1)!;
        await session.waitForPane((pane: string) => pane.includes(`fx ${chats.length}/${chats.length}`), TIMEOUT);
        observations.push({ op: "launch", chat: shown, started: false, threads: 0 });
      } else if ("prompt" in step) {
        prompts += 1;
        const before = traceLines(trace, "worker_started").length;
        await session.sendText(`WSD-${prompts} answer this`);
        await session.waitForReplyAndTurnEnd(`WSD-ANSWER-${prompts}`, TIMEOUT);
        const started = traceLines(trace, "worker_started").length > before;
        observations.push({ op: "admit", chat: shown, started, threads: 0 });
      } else if ("close" in step) {
        const before = traceLines(trace, "instance_closed").length;
        const closed = shown;
        await session.sendText("/close");
        await waitFor("the close", () => traceLines(trace, "instance_closed").length > before);
        chats.splice(chats.indexOf(closed), 1);
        shown = chats.at(-1)!;
        observations.push({ op: "close", chat: closed, started: false, threads: 0 });
      } else {
        await session.sendText("/quit");
        exitStatus = (await waitFor("fx's end", () => {
          const pane = session.paneStatus();
          return pane.dead ? { status: pane.status } : undefined;
        })).status;
        observations.push({ op: "exit", chat: shown, started: false, threads: 0 });
      }
    }
  } catch (caught) {
    error = String(caught);
  } finally {
    await session.kill();
    gateway.stop();
  }
  writeJson(join(dir, "observations.json"), observations);
  return { observations, exitStatus, error };
}

function tlaValue(o: Obs): string {
  return `[op |-> "${o.op}", chat |-> "${o.chat}", started |-> ${o.started ? "TRUE" : "FALSE"}, threads |-> ${o.threads}]`;
}

async function checkWithTlc(name: string, observations: Obs[]) {
  const dir = join(artifacts, name, "tlc");
  mkdirSync(dir, { recursive: true });
  writeFileSync(
    join(dir, "WorkerStartObserved.tla"),
    `---- MODULE WorkerStartObserved ----\nEXTENDS Sequences\nObserved == <<\n  ${observations.map(tlaValue).join(",\n  ")}\n>>\n====\n`,
  );
  writeFileSync(
    join(dir, "trace.cfg"),
    [
      "SPECIFICATION TraceSpec",
      "CONSTANTS",
      '  Chats = {"c1", "c2", "c3"}',
      '  First = "c1"',
      "  MaxWork = 2",
      '  Start = "admit"',
      "  StartFirst = TRUE",
      "  StopGuard = TRUE",
      "  MailStarts = TRUE",
      "  SpawnFails = FALSE",
      "CHECK_DEADLOCK FALSE",
      "INVARIANTS TypeOK IdleHoldsNoThread NoStrandedWork JoinedWhenClosed NotAllMatched",
      "",
    ].join("\n"),
  );
  return await runTlc(dir, "WorkerStartTrace", "trace.cfg", ["WorkerStart.tla", "WorkerStartTrace.tla"], SPEC_DIR);
}

const selected = process.env.FX_TLA_AGENTS_WALKS?.split(",").map((name) => name.trim()).filter(Boolean);
const walks = selected ? WALKS.filter((walk) => selected.includes(walk.name)) : WALKS;

test.skipIf(process.platform !== "linux")(
  "every run of the built fx is a behavior of WorkerStart design-a",
  async () => {
    if (selected && walks.length !== selected.length) throw new Error(`unknown walk in FX_TLA_AGENTS_WALKS: ${selected.join(",")}`);
    const failures: string[] = [];
    for (const walk of walks) {
      const run = await runWalk(walk);
      if (run.error) {
        failures.push(`${walk.name}: ${run.error}`);
        continue;
      }
      if (run.exitStatus !== 0) failures.push(`${walk.name}: fx exited with ${run.exitStatus}`);
      const tlc = await checkWithTlc(walk.name, run.observations);
      // NotAllMatched violated: every observation matched a step of the design.
      if (tlc.violated !== "NotAllMatched") {
        failures.push(`${walk.name}: TLC ${tlc.violated ? `found ${tlc.violated} violated` : "matched no full run"} for ${JSON.stringify(run.observations)} (see ${join(artifacts, walk.name, "tlc", "tlc.log")})`);
      }
    }
    writeJson(join(artifacts, "summary.json"), { binary, walks: walks.map((walk) => walk.name), failures });
    expect(failures).toEqual([]);
  },
  walks.length * 90_000 + 60_000,
);
