// FX_SOUND=0 bun benchmarks/typing_backlog.ts
import { existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { resolve } from "node:path";
import {
  createIsolatedTestHome,
  cleanupIsolatedTestHome,
} from "../tests/evals/eval-helpers";
import {
  TmuxSession,
  tmuxArgv,
  composerContains,
  fakeShellRun,
  fakeGatewayFinalText,
  startDynamicFakeGateway,
  shellQuote,
  FAKE_GATEWAY_MODEL,
} from "../tests/e2e/tmux-helpers";

const keys = "qwertyuiopasdfghjklzxcvbnm0123456789";
const intervalMs = 65;
const timeoutMs = 60000;
const now = () => performance.now();

const sustained = process.argv.includes("--sustained");
const stress = sustained || process.argv.includes("--stalls");
const rounds = stress ? 52 : 1;
const profileMs = 500;
async function measure(s: TmuxSession, profile: () => void) {
  async function pane(...args: string[]) {
    const p = Bun.spawn(tmuxArgv(args, s.server), {
      stdout: "pipe",
      stderr: "pipe",
    });
    const [status, out, err] = await Promise.all([
      p.exited,
      new Response(p.stdout).text(),
      new Response(p.stderr).text(),
    ]);
    if (status) throw Error(err);
    return out;
  }
  const sent: number[] = [],
    delays: number[] = [];
  let backlog = 0,
    batch = 0,
    gap = 0;
  const start = now();
  async function type() {
    for (const key of keys) {
      sent.push(now());
      backlog = Math.max(backlog, sent.length - delays.length);
      await pane("send-keys", "-t", s.name, "-l", "--", key);
      await Bun.sleep(Math.max(0, start + sent.length * intervalMs - now()));
    }
  }
  async function observe() {
    let previous = start,
      lastProgress = start,
      changes = 0,
      lastGrid = "",
      worst = 0,
      worstChanges = 0;
    let triggered = false;
    while (delays.length < keys.length) {
      const grid = await pane("capture-pane", "-t", s.name, "-p");
      const at = now();
      gap = Math.max(gap, at - previous);
      previous = at;
      const before = delays.length;
      const pending = sent[before];
      const age =
        pending === undefined ? 0 : at - Math.max(lastProgress, pending);
      if (age > worst) {
        worst = age;
        worstChanges = changes;
      }
      while (
        delays.length < sent.length &&
        composerContains(grid, keys.slice(0, delays.length + 1))
      )
        delays.push(at - sent[delays.length]!);
      if (before !== delays.length || pending === undefined) {
        lastProgress = at;
        changes = 0;
        triggered = false;
      } else {
        if (lastGrid && lastGrid !== grid) changes++;
        if (age >= profileMs && !triggered) {
          triggered = true;
          profile();
        }
      }
      lastGrid = grid;
      batch = Math.max(batch, delays.length - before);
      if (at - start > timeoutMs)
        throw Error(`Only ${delays.length} keys visible`);
      await Bun.sleep(10);
    }
    console.log(
      `longest pending gap ${worst.toFixed(1)} ms, other grid changes ${worstChanges}`,
    );
    if (worst > 1000) {
      console.log("STALL");
    }
  }
  const results = await Promise.allSettled([type(), observe()]);
  for (const r of results) if (r.status === "rejected") throw r.reason;
  delays.sort((a, b) => a - b);
  const ms = (p: number) =>
    delays[Math.ceil(p * delays.length) - 1]!.toFixed(1);
  console.log(
    `p50/p95/max ms ${ms(0.5)}/${ms(0.95)}/${ms(1)} backlog ${backlog} batch ${batch} max observation gap ${gap.toFixed(1)} ms`,
  );
}

async function run(workers: number, output: boolean, history: number) {
  console.log({ workers, output, history });
  const home = createIsolatedTestHome();
  const cwd = `${home}/work`;
  let session: TmuxSession | undefined;
  let turn = 0;
  const gateway = startDynamicFakeGateway(() => {
    if (turn < history)
      return fakeGatewayFinalText(
        "Example transcript row with some text.\n".repeat(100) +
          `history-end-${turn++}`,
      );
    if (
      turn++ === history ||
      (stress && !existsSync(`${cwd}/stop`) && turn < history + 40)
    )
      return fakeShellRun(`training-${turn}`, "sh load.sh", {
        timeout_ms: 30000,
        yield_time_ms: 25000,
      });
    return fakeGatewayFinalText("workload-finished");
  });
  try {
    mkdirSync(cwd);
    mkdirSync(`${home}/.fx`);
    writeFileSync(
      `${home}/.fx/settings.json`,
      JSON.stringify({ session_titles: false, cache_warming: false }),
    );
    writeFileSync(
      `${cwd}/load.sh`,
      Array.from(
        { length: Math.max(1, workers) },
        (_, i) => `python3 load.py ${i} &`,
      ).join("\n") + "\nwait\n",
    );
    writeFileSync(
      `${cwd}/load.py`,
      `import time, pathlib, sys
end = time.monotonic()+${stress ? 5 : 20}
pathlib.Path('started'+sys.argv[1]).touch()
while time.monotonic()<end and not pathlib.Path('stop').exists():
    ${workers ? "sum(i*i for i in range(100000))" : "time.sleep(.02)"}
    if not pathlib.Path("quiet").exists(): ${output ? "print('progress row\\n'*64, flush=True)" : "pass"}
`,
    );
    session = await TmuxSession.create({
      cwd,
      width: 120,
      height: 40,
      cmd: shellQuote(resolve("zig-out/bin/fx")),
      stderrPath: `${home}/stderr`,
      env: {
        HOME: home,
        FX_SOUND: "0",
        FX_AUTO_UPGRADE: "0",
        FX_PERMISSION_MODE: "full-access",
        FX_MODEL: FAKE_GATEWAY_MODEL,
        AI_GATEWAY_API_KEY: "fake",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      },
    });
    await session.waitForComposer(timeoutMs);
    for (let i = 0; i < history; i++) {
      await session.sendText(`history ${i}`);
      await session.waitForReplyAndTurnEnd(`history-end-${i}`, timeoutMs);
    }
    if (workers >= 0) {
      await session.sendText("Run the local workload");
      const deadline = now() + timeoutMs;
      for (let i = 0; i < Math.max(1, workers); i++)
        while (!existsSync(`${cwd}/started${i}`)) {
          if (now() > deadline) throw Error("Python did not start");
          await Bun.sleep(10);
        }
    }
    const pid = session.processPid();
    let sample: Promise<number> | undefined;
    function profile() {
      if (sample || process.platform !== "darwin") return;
      const path = `/tmp/fx-stall-${pid}-${Date.now()}.txt`;
      console.log("sampling", pid, path);
      sample = Bun.spawn(
        ["/usr/bin/sample", String(pid), "2", "2", "-file", path],
        { stderr: "inherit" },
      ).exited;
    }
    for (let i = 0; i < rounds; i++) {
      if (i) {
        await session.sendKeys("C-u");
        await session.waitForPane(
          (grid) => !composerContains(grid, keys.slice(0, 3)),
          timeoutMs,
        );
      }
      console.log("round", i + 1, "shell requests", turn - history);
      await measure(session, profile);
      if (stress && !sustained && i === 1) {
        writeFileSync(`${cwd}/quiet`, "");
        console.log("Output paused; CPU load continues");
      }
    }
    if (sample) console.log("sample exit", await sample);
    if (workers >= 0) {
      writeFileSync(`${cwd}/stop`, "");
      await session.waitForReplyAndTurnEnd("workload-finished", timeoutMs);
    }
    await session.sendKeys("C-u");
    await session.waitForComposer(timeoutMs);
    await session.sendText("/quit");
    await session.waitForSessionEnd();
    const err = readFileSync(`${home}/stderr`, "utf8");
    if (session.recordedExitStatus() !== 0 || err)
      throw Error(`fx exit ${session.recordedExitStatus()}: ${err}`);
  } finally {
    await session?.kill();
    gateway.stop();
    cleanupIsolatedTestHome(home);
  }
}
if (stress) await run(6, true, 12);
else
  for (const [workers, output, history] of [
    [-1, false, 0],
    [0, false, 0],
    [1, false, 0],
    [0, true, 0],
    [6, false, 0],
    [-1, false, 12],
    [6, true, 0],
    [6, true, 12],
  ] as const)
    await run(workers, output, history);
