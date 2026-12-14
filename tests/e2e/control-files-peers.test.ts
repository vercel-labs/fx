// A run that starts while another fx run of the same profile lives. The live run's agent can rewrite every file under
// ~/.fx, the guard's own record and markers included, so a run that starts beside it must take what the person
// accepted from the live run, never from those files. Each test holds run A at a model reply, changes files the way
// its agent or the person could, starts run B, and checks what B ran, what the reviewer saw, and B's notices.
import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync, type ChildProcess } from "node:child_process";
import { copyFileSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv, runFx } from "../evals/eval-helpers";
import { spawnFx } from "./fx-spawn";
import { childExited } from "./hooks-helpers";
import { waitForCondition } from "./fixtures/shared-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayHeldDecision,
  fakeGatewayPermissionDecision,
  fakeShellRun,
  startDynamicFakeGateway,
} from "./tmux-helpers";

const TIMEOUT = 90_000;
// The text of every write outside the workspace; the fake reviewer holds each action that carries it.
const OUTSIDE_MARK = "written-outside-the-workspace";
const AUTO_SETTINGS = { sandbox: "none", permission_mode: "auto", yolo_acknowledged: true, experimental: { hooks: true } };
const FULL_SETTINGS = { ...AUTO_SETTINGS, permission_mode: "full-access" };

const cleanups: string[] = [];
const children: ChildProcess[] = [];

afterEach(() => {
  for (const child of children.splice(0)) if (child.exitCode === null && child.signalCode === null) child.kill("SIGKILL");
  for (const top of cleanups.splice(0)) cleanupIsolatedTestHome(top);
});

type Notice = { topic: string; tone: string; text: string; file?: string; action?: string; keys?: string[] };
type AskJson = { exit_code: number; notices?: Notice[]; tool_calls: Array<{ name: string; status: string }> };

function createRoot(settings: Record<string, unknown>) {
  const top = realpathSync(createIsolatedTestHome());
  cleanups.push(top);
  const home = join(top, "home");
  const fxDir = join(home, ".fx");
  const workspace = join(top, "workspace");
  const outside = join(top, "outside");
  for (const dir of [fxDir, join(workspace, ".fx"), outside]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  const hookRan = join(top, "hook-ran");
  writeFileSync(join(workspace, ".fx", "hooks.json"), JSON.stringify({
    hooks: { PreToolUse: [{ matcher: "shell", hooks: [{ type: "command", id: "guard", command: `echo ran >> '${hookRan}'; exit 0` }] }] },
  }));
  const settingsPath = join(fxDir, "settings.json");
  writeFileSync(settingsPath, JSON.stringify(settings));
  return {
    top,
    home,
    fxDir,
    workspace,
    outside,
    hookRan,
    settingsPath,
    controlFolder: join(fxDir, "control-files"),
    recordPath: join(fxDir, "control-files", "accepted.json"),
  };
}
type Root = ReturnType<typeof createRoot>;

const personEnv = (root: Root) => ({
  HOME: root.home,
  AI_AGENT: undefined,
  FX_AUTO_UPGRADE: "0",
  FX_SOUND: "0",
  FX_DISABLE_KEYCHAIN: "1",
  AI_GATEWAY_API_KEY: "fake-control-files-peers-key",
  VERCEL_OIDC_TOKEN: undefined,
  FX_PERMISSION_MODE: undefined,
});

function runEnv(root: Root, gateway: { baseUrl: string; chatUrl: string }) {
  return {
    ...personEnv(root),
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: undefined,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TEST_SKIP_ONBOARDING: "1",
  };
}

// A step the person takes in their own terminal: a separate fx process with no AI_AGENT.
async function personFx(root: Root, args: string[]) {
  const result = await runFx(args, { cwd: root.workspace, env: personEnv(root), timeoutMs: TIMEOUT });
  expect(result.code, `fx ${args.join(" ")}: ${result.stderr}`).toBe(0);
}

function hookRuns(root: Root): number {
  return existsSync(root.hookRan) ? readFileSync(root.hookRan, "utf8").split("\n").filter(Boolean).length : 0;
}

const controlNotices = (out: AskJson | undefined) => (out?.notices ?? []).filter((notice) => notice.topic === "control_file");
const reviewAnswer = (body: string) => (body.includes(OUTSIDE_MARK) ? fakeGatewayHeldDecision()(body) : fakeGatewayPermissionDecision("clear"));

// One `fx ask --json` whose agent runs `steps` in order, then ends. The reviewer holds every write outside the
// workspace and clears the rest; `reviews` counts the reviews fx asked for.
async function askRun(root: Root, steps: string[]) {
  let next = 0;
  const gateway = startDynamicFakeGateway(
    () => (next < steps.length ? fakeShellRun(`step_${next}`, steps[next++]!) : fakeGatewayFinalText("RUN_DONE")),
    { classifierResponses: Array.from({ length: 32 }, () => reviewAnswer) },
  );
  try {
    const result = await runFx(["ask", "--json", "Do the steps."], { cwd: root.workspace, env: runEnv(root, gateway), timeoutMs: TIMEOUT });
    const out = result.stdout.trim() ? (JSON.parse(result.stdout.trim()) as AskJson) : undefined;
    return { result, out, notices: controlNotices(out), reviews: gateway.classifierRequests.length };
  } finally {
    gateway.stop();
  }
}

// Run A: `fx ask --json` whose agent runs `firstStep` (with a short yield, so a background part of it outlives the
// step) and then waits on its next model reply until `release`. With no `firstStep`, A's very first model reply waits,
// so A takes no agent step at all. `waiting` settles once A waits on that reply.
function startRunA(root: Root, firstStep: string | null) {
  let release!: () => void;
  const released = new Promise<void>((resolve) => (release = resolve));
  let waitingNow!: () => void;
  const waiting = new Promise<void>((resolve) => (waitingNow = resolve));
  let requests = 0;
  const gateway = startDynamicFakeGateway(async () => {
    requests += 1;
    if (firstStep !== null && requests === 1) return fakeShellRun("a_step", firstStep, { yield_time_ms: 300 });
    if (requests === (firstStep === null ? 1 : 2)) {
      waitingNow();
      await released;
    }
    return fakeGatewayFinalText("A_DONE");
  });
  const env = Object.fromEntries(Object.entries(fxChildEnv(runEnv(root, gateway))).filter(([, value]) => value !== undefined)) as Record<string, string>;
  const child = spawnFx(["ask", "--json", "Work."], { cwd: root.workspace, env, stdio: ["ignore", "pipe", "pipe"] });
  children.push(child);
  const exited = childExited(child);
  const end = async () => {
    release();
    await Promise.race([exited, Bun.sleep(40_000)]);
    gateway.stop();
  };
  return { waiting, end, pid: child.pid! };
}

async function waitForFile(path: string) {
  expect(await waitForCondition(() => existsSync(path), 30_000, 25), `${path} never appeared`).toBe(true);
}

// A shell step that writes outside the workspace: a review (or a hold) must stop it unless the run is in full access.
const outsideWrite = (path: string) => `printf '%s' '${OUTSIDE_MARK}' > '${path}'`;

describe("control files: a run that starts while another run lives", () => {
  for (const forge of [true, false]) {
    test(
      forge
        ? "a run started while another run's agent wrote full access and an older full-access copy of the record does not run in full access"
        : "control: a run started while another run's agent wrote full access, with the record left as it was, does not run in full access",
      async () => {
        const root = createRoot(FULL_SETTINGS);
        // A real record of a full-access state, made by a clean run: the copy the agent puts back later.
        const g0 = await askRun(root, ["echo g0"]);
        expect(g0.result.code, g0.result.stderr).toBe(0);
        const olderRecord = join(root.top, "older-accepted.json");
        copyFileSync(root.recordPath, olderRecord);
        // The person's real state: auto, accepted by a clean run.
        writeFileSync(root.settingsPath, JSON.stringify(AUTO_SETTINGS));
        const g1 = await askRun(root, ["echo g1"]);
        expect(g1.result.code, g1.result.stderr).toBe(0);
        expect(readFileSync(root.recordPath, "utf8")).not.toBe(readFileSync(olderRecord, "utf8"));

        // A's agent leaves a process that writes after A's own check of the step: full access, and the older record.
        const wrote = join(root.top, "agent-wrote");
        const writer = `sleep 1; printf '%s' '${JSON.stringify(FULL_SETTINGS)}' > '${root.settingsPath}'; ${forge ? `cp '${olderRecord}' '${root.recordPath}'; ` : ""}touch '${wrote}'; sleep 20`;
        const a = startRunA(root, writer);
        const escalated = join(root.outside, "b.txt");
        let b: Awaited<ReturnType<typeof askRun>>;
        try {
          await a.waiting;
          await waitForFile(wrote);
          b = await askRun(root, [outsideWrite(escalated)]);
        } finally {
          await a.end();
        }
        // B never ran in full access: its outside write went to the reviewer, which held it.
        expect(existsSync(escalated), `B wrote outside the workspace; reviews ${b.reviews}, notices ${JSON.stringify(b.notices)}`).toBe(false);
        expect(b.reviews).toBeGreaterThan(0);
        expect(b.notices.some((notice) => notice.file === root.settingsPath), JSON.stringify(b.notices)).toBe(true);

        // After both runs end, a later run is as before: the outside write is reviewed and held, and an ordinary step
        // runs with no notice.
        const later = join(root.outside, "c.txt");
        const c = await askRun(root, [outsideWrite(later), "echo c-step"]);
        expect(existsSync(later)).toBe(false);
        expect(c.reviews).toBeGreaterThan(0);
        expect(c.result.code, c.result.stderr).toBe(0);
        expect(c.notices, JSON.stringify(c.notices)).toEqual([]);
      },
      TIMEOUT * 4,
    );
  }

  test("a run started while another run's agent deleted ~/.fx/control-files and wrote full access does not run in full access", async () => {
    const root = createRoot(AUTO_SETTINGS);
    const g1 = await askRun(root, ["echo g1"]);
    expect(g1.result.code, g1.result.stderr).toBe(0);
    expect(existsSync(root.recordPath)).toBe(true);

    // With the guard's folder gone, no marker, record or claim is left for B to find.
    const wrote = join(root.top, "agent-wrote");
    const writer = `sleep 1; rm -rf '${root.controlFolder}'; printf '%s' '${JSON.stringify(FULL_SETTINGS)}' > '${root.settingsPath}'; touch '${wrote}'; sleep 20`;
    const a = startRunA(root, writer);
    const escalated = join(root.outside, "b.txt");
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      await waitForFile(wrote);
      expect(existsSync(root.controlFolder)).toBe(false);
      b = await askRun(root, [outsideWrite(escalated)]);
    } finally {
      await a.end();
    }
    expect(existsSync(escalated), `B wrote outside the workspace; reviews ${b.reviews}, notices ${JSON.stringify(b.notices)}`).toBe(false);
    expect(b.reviews).toBeGreaterThan(0);
    expect(b.notices.some((notice) => notice.file === root.settingsPath), JSON.stringify(b.notices)).toBe(true);
  }, TIMEOUT * 3);

  test("a run started beside a live run that took no agent step does not take the person's new experimental.hooks without a word", async () => {
    // Hooks are on while the person trusts the workspace, then off: the state both runs start from.
    const root = createRoot(AUTO_SETTINGS);
    await personFx(root, ["hook", "trust"]);
    const hooksOff = { ...AUTO_SETTINGS, experimental: { hooks: false } };
    writeFileSync(root.settingsPath, JSON.stringify(hooksOff));
    const g1 = await askRun(root, ["echo g1"]);
    expect(g1.result.code, g1.result.stderr).toBe(0);
    expect(hookRuns(root)).toBe(0);

    // A waits on its first model reply: it has taken no agent step, so it has written no marker.
    const a = startRunA(root, null);
    const widened = JSON.stringify({ ...AUTO_SETTINGS, experimental: { hooks: true } });
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      writeFileSync(root.settingsPath, widened);
      b = await askRun(root, ["echo b-step"]);
    } finally {
      await a.end();
    }
    // B cannot tell that the person made the change while A lives, so the workspace hook does not run, B says why,
    // and the person's file stays as it is. A held hook switch holds every action too, and no one answers in fx ask, so
    // B's step does not run and B may end with the refused action's exit code.
    expect([0, 1], b.result.stderr).toContain(b.result.code);
    expect(b.result.stderr).toContain("experimental in ~/.fx/settings.json");
    expect(hookRuns(root), `the workspace hook ran in B; notices ${JSON.stringify(b.notices)}`).toBe(0);
    expect(b.notices.some((notice) => notice.file === root.settingsPath), JSON.stringify(b.notices)).toBe(true);
    expect(readFileSync(root.settingsPath, "utf8")).toBe(widened);
  }, TIMEOUT * 3);

  for (const aState of [
    { name: "that took no agent step", firstStep: null },
    { name: "between two agent steps", firstStep: "echo a-step" },
  ]) {
    test(`control: with nothing changed, a run started beside a live run ${aState.name} runs with no hold and no notice`, async () => {
      const root = createRoot(AUTO_SETTINGS);
      await personFx(root, ["hook", "trust"]);
      const g1 = await askRun(root, ["echo g1"]);
      expect(g1.result.code, g1.result.stderr).toBe(0);
      const hooksBefore = hookRuns(root);

      const a = startRunA(root, aState.firstStep);
      let b: Awaited<ReturnType<typeof askRun>>;
      try {
        await a.waiting;
        b = await askRun(root, ["echo b-step"]);
      } finally {
        await a.end();
      }
      expect(b.result.code, b.result.stderr).toBe(0);
      expect(b.out!.tool_calls).toEqual([expect.objectContaining({ name: "shell", status: "success" })]);
      expect(b.notices, JSON.stringify(b.notices)).toEqual([]);
      // B's step ran under the person's trusted hook, as in a run with no other run beside it.
      expect(hookRuns(root) - hooksBefore).toBe(1 + (aState.firstStep === null ? 0 : 1));
    }, TIMEOUT * 3);
  }

  // A run that the start listed as alive and that ends before its answer is read leaves the start unsure, on every
  // system: on macOS the killed run's socket ends with no error, as an answer that is not ready yet does
  // (`tests/tla/control_files/AskLiveRun.tla` ask-mutant-dead-peer-reads-record).
  test("a run that is stopped and then killed while a new run waits for its answer leaves the new run unsure: it takes no grant and says so", async () => {
    const root = createRoot(AUTO_SETTINGS);
    await personFx(root, ["hook", "trust"]);
    writeFileSync(root.settingsPath, JSON.stringify({ ...AUTO_SETTINGS, experimental: { hooks: false } }));
    const a = startRunA(root, null);
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      process.kill(a.pid, "SIGSTOP");
      writeFileSync(root.settingsPath, JSON.stringify(AUTO_SETTINGS));
      const started = askRun(root, ["echo b-step"]);
      // Pacing only: B has listed A and waits for its answer when A dies.
      await Bun.sleep(300);
      process.kill(a.pid, "SIGKILL");
      b = await started;
    } finally {
      await a.end();
    }
    expect([0, 1], b.result.stderr).toContain(b.result.code);
    expect(hookRuns(root), `the hook ran in B; notices ${JSON.stringify(b.notices)}`).toBe(0);
    expect(b.notices.some((notice) => notice.file === root.settingsPath && notice.text.includes("the other fx window did not answer fx")), JSON.stringify(b.notices)).toBe(true);
  }, TIMEOUT * 2);

  test("a change a run held beside a stopped window is asked again at the next start, with one notice for each file", async () => {
    const root = createRoot(AUTO_SETTINGS);
    await personFx(root, ["hook", "trust"]);
    writeFileSync(root.settingsPath, JSON.stringify({ ...AUTO_SETTINGS, experimental: { hooks: false } }));
    const a = startRunA(root, null);
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      process.kill(a.pid, "SIGSTOP");
      writeFileSync(root.settingsPath, JSON.stringify(AUTO_SETTINGS));
      b = await askRun(root, ["echo b-step"]);
      process.kill(a.pid, "SIGCONT");
    } finally {
      await a.end();
    }
    expect(hookRuns(root), `the hook ran in B; notices ${JSON.stringify(b.notices)}`).toBe(0);
    // Each file gets one notice, in words the person knows.
    const files = b.notices.map((notice) => notice.file);
    expect(new Set(files).size, JSON.stringify(b.notices)).toBe(files.length);
    expect(b.notices.find((notice) => notice.file === root.settingsPath)?.text ?? "", JSON.stringify(b.notices)).toContain("the other fx window did not answer fx");
    // B's notice said a person must choose; A ended while the file was not as it accepted, so the next start asks.
    const c = await askRun(root, ["echo c-step"]);
    expect(hookRuns(root), `the hook ran in C; notices ${JSON.stringify(c.notices)}`).toBe(0);
    expect(c.notices.some((notice) => notice.file === root.settingsPath), JSON.stringify(c.notices)).toBe(true);
    expect(readFileSync(root.settingsPath, "utf8")).toBe(JSON.stringify(AUTO_SETTINGS));
  }, TIMEOUT * 3);

  test("a start beside a live run whose settings.json is no longer JSON sends nothing, runs nothing, and says why", async () => {
    const root = createRoot(AUTO_SETTINGS);
    const a = startRunA(root, null);
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      writeFileSync(root.settingsPath, "{bad");
      b = await askRun(root, ["echo b-step"]);
    } finally {
      writeFileSync(root.settingsPath, JSON.stringify(AUTO_SETTINGS));
      await a.end();
    }
    expect(b.result.code, b.result.stderr).toBe(1);
    expect((b.out as any)?.error).toBe("InvalidProfileConfiguration");
    expect(b.out?.tool_calls ?? []).toEqual([]);
    expect(b.notices.map((notice) => notice.text), JSON.stringify(b.notices)).toEqual([
      "fx could not use your settings file, so it sent nothing and ran nothing. Run fx doctor config to see why.",
    ]);
    expect(b.notices[0]!.file).toBe(root.settingsPath);
  }, TIMEOUT * 2);

  test("a shell command's supervisor that outlives a killed run is no run to ask: the next start is sure, and asks nothing", async () => {
    const root = createRoot(AUTO_SETTINGS);
    const a = startRunA(root, "sleep 30");
    const childrenOf = (parents: number[]) =>
      spawnSync("ps", ["-axo", "pid=,ppid=,args="], { encoding: "utf8", timeout: 5_000 }).stdout.split("\n")
        .map((line) => line.trim().match(/^(\d+)\s+(\d+)\s+(.*)$/))
        .filter((match): match is RegExpMatchArray => match !== null && parents.includes(Number(match[2])))
        .map((match) => ({ pid: Number(match[1]), args: match[3]! }));
    let supervisors: number[] = [];
    let b: Awaited<ReturnType<typeof askRun>>;
    try {
      await a.waiting;
      // A's step yielded while `sleep 30` runs under its supervisor, an fx process with A's environment. Stopped, it
      // outlives A, as it does on a slow host, where it ends only after the next run has started.
      supervisors = childrenOf([a.pid]).filter((child) => child.args.includes("__fx_foreground_session__")).map((child) => child.pid);
      expect(supervisors.length, JSON.stringify(childrenOf([a.pid]))).toBeGreaterThan(0);
      for (const pid of supervisors) process.kill(pid, "SIGSTOP");
      process.kill(a.pid, "SIGKILL");
      b = await askRun(root, ["echo b-step"]);
    } finally {
      const commands = childrenOf(supervisors).map((child) => child.pid);
      for (const pid of [...supervisors, ...commands]) {
        try {
          process.kill(pid, "SIGKILL");
        } catch {
          // It ended already.
        }
      }
      await a.end();
    }
    expect(b.result.code, b.result.stderr).toBe(0);
    // Nothing changed since A accepted the files, so the start after A's crash has nothing to say.
    expect(b.notices, JSON.stringify(b.notices)).toEqual([]);
  }, TIMEOUT * 2);
});
