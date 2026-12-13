// Drives the built fx through TurnCancel.tla's full disk: a cancel whose
// mark comes after the disk filled is never lost (FullDiskCancelKept, D117,
// `tests/tla/turn_cancel/design/SPACE.md`).
//
// TLC checks the model first: full-reserved, the log's reserve, holds every
// rule, and full-today, fx before the reserve, breaks FullDiskCancelKept.
// The real run then walks the full-today trace on a real full disk: fx's
// home is a small tmpfs in a mount namespace that the tmux pane opens. The
// prompt's first write lands and its request waits (FirstWrite), the disk
// fills (DiskFills), Esc cancels the turn (Esc), and fx's marker writes the
// mark (MarkSync). fx must say "Cancelled", the log must hold the mark, and
// after a `kill -9` the next launch must not continue the turn (Crash,
// FullDiskCancelKept).
//
// A probe launch first learns where the log's end sits while the request
// waits, so the real launch pads its prompt to leave the end a few bytes
// short of the reserve's edge: the log asks for its blocks 64 KiB at a time
// and keeps 4 KiB past its end, so a mark that ends past 60 KiB needs the
// next step, which the full disk refuses. The mark then lands in the 4 KiB
// that the log already holds. The edge is also a block's end, so fx before
// the reserve, whose mark needs a new block there, tears the mark, marks
// the session failed (D40), and never says "Cancelled".
//
// A second run cancels while compaction records wait for the next write,
// on a disk that filled while the session was live: the mark must go alone,
// into the reserve, and not take the records along
// (current-full-mark-takes-records, #5918's deep review).
//
//   bun test ./tests/tla/drivers/turn_cancel/full_disk.test.ts
//
// Needs Java with tla2tools.jar, a built fx (FX_TLA_BIN or zig-out/bin/fx),
// tmux, Linux, and a mount namespace: `unshare --user --map-root-user
// --mount`, or `sudo -n unshare --mount`. Without one the real run skips,
// and under CI it fails, so a runner that cannot mount never passes it by
// skipping.
import { expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { cpSync, existsSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir, userInfo } from "node:os";
import { join } from "node:path";
import { TLA_ROOT, runTlc } from "../lib/tlc";
import { artifacts, binary, shellQuote, targetHelpers, testEnvironment } from "../lib/context";

const TIMEOUT = 30_000;
// The tmpfs that holds fx's home: room for the session's first turn, and
// small enough to fill at once.
const DISK_KIB = 4096;

// How the pane gets a mount namespace, or null.
type Mode = { prefix: string; asUser: string; mountOptions: string };

function namespaceMode(): Mode | null {
  if (process.platform !== "linux") return null;
  if (spawnSync("unshare", ["--user", "--map-root-user", "--mount", "true"]).status === 0) {
    return { prefix: "unshare --user --map-root-user --mount", asUser: "", mountOptions: "" };
  }
  if (spawnSync("sudo", ["-n", "unshare", "--mount", "true"]).status === 0) {
    const { uid, gid } = userInfo();
    return {
      prefix: "sudo -n -E unshare --mount",
      asUser: `setpriv --reuid=${uid} --regid=${gid} --clear-groups`,
      mountOptions: `,uid=${uid},gid=${gid}`,
    };
  }
  return null;
}

// Resolves true once `ready()` is true, or false after `ms`. fx writes the
// files this waits for and gives no other sign, so it looks every 20 ms.
async function waitFor(ready: () => boolean, ms = TIMEOUT): Promise<boolean> {
  const deadline = Date.now() + ms;
  while (Date.now() < deadline) {
    if (ready()) return true;
    await Bun.sleep(20);
  }
  return ready();
}

function kinds(log: string): string[] {
  return log
    .split("\n")
    .filter((line) => line.trim())
    .map((line) => {
      try {
        return JSON.parse(line.slice(line.indexOf("{"))).kind ?? "?";
      } catch {
        return "torn";
      }
    });
}

test("the model's full disk verdicts", async () => {
  const dir = join(artifacts, "turn-cancel-full-disk-tlc");
  const run = (cfg: string) =>
    runTlc(join(dir, cfg), "TurnCancel", `${cfg}.cfg`, ["TurnCancel.tla", `${cfg}.cfg`], join(TLA_ROOT, "turn_cancel"));
  const reserved = await run("full-reserved");
  expect({ cfg: "full-reserved", exitCode: reserved.exitCode, violated: reserved.violated }).toEqual({
    cfg: "full-reserved",
    exitCode: 0,
    violated: null,
  });
  expect((await run("full-today")).violated).toBe("FullDiskCancelKept");
  expect((await run("current-full-mark-takes-records")).violated).toBe("FullDiskCancelKept");
}, TIMEOUT * 4);

const helpers = await targetHelpers();
const mode = namespaceMode();
const ready = mode !== null && helpers.tmuxAvailable();
if (!ready && process.env.CI) {
  test("a mount namespace and tmux for the real full disk", () => {
    throw new Error("the real full disk needs tmux and a mount namespace: `unshare --user --map-root-user --mount` or `sudo -n unshare --mount`");
  });
}

// The block size: tmpfs pages, and ext4's blocks.
const BLOCK = 4096;
// The reserve's edge, `src/core/session_manager/log.zig`: the log asks for
// blocks in steps of `reserve_step` (64 KiB) and keeps `reserve_bytes`
// (4 KiB) past its end, so a batch that ends past this edge needs the next
// step. The edge is a block's end too.
const RESERVE_EDGE = 64 * 1024 - 4096;
// Where the log's end goes before the mark: this many bytes short of the
// reserve's edge, fewer than a `turn_cancelling` line takes.
const SHORT_OF_EDGE = [24, 48];
// The most text one tmux `send-keys` call takes here.
const SEND_CHUNK = 4000;

type Launch = {
  app: any;
  log: () => string;
  logPath: () => string;
  inside: (path: string) => string;
  pid: () => string;
  trace: string;
};

// Starts the app in a mount namespace of its own, with a small tmpfs as
// its home, and sends `prompt`. Resolves once the prompt's request waits.
async function launch(
  root: string,
  name: string,
  env: Record<string, string>,
  prompt: string,
  requested: Promise<void>,
  moreSettings: Record<string, unknown> = {},
): Promise<Launch> {
  const dir = join(root, name);
  const disk = join(root, "disk");
  const home = join(disk, "home");
  const pidFile = join(dir, "fx.pid");
  const trace = join(dir, "fx-trace.log");
  mkdirSync(dir);
  mkdirSync(disk, { recursive: true });
  const settings = JSON.stringify({ sandbox: "none", permission_mode: "full-access", permission: {}, ...moreSettings });
  const as = mode!.asUser ? `${mode!.asUser} ` : "";
  const script = join(dir, "in-namespace.sh");
  writeFileSync(
    script,
    [
      "#!/bin/sh",
      "set -e",
      `mount -t tmpfs -o size=${DISK_KIB}k,mode=0755${mode!.mountOptions} tmpfs ${shellQuote(disk)}`,
      `${as}mkdir -p ${shellQuote(join(home, ".fx"))}`,
      `printf '%s' ${shellQuote(settings)} | ${as}tee ${shellQuote(join(home, ".fx", "settings.json"))} > /dev/null`,
      `echo $$ > ${shellQuote(pidFile)}`,
      `exec ${as}${shellQuote(binary)}`,
      "",
    ].join("\n"),
    { mode: 0o700 },
  );
  const app = await helpers.TmuxSession.create({
    cmd: `${mode!.prefix} sh ${shellQuote(script)}`,
    cwd: join(root, "workspace"),
    env: { ...env, HOME: home, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "session" },
    stderrPath: join(dir, "stderr.log"),
  });
  const pid = () => readFileSync(pidFile, "utf8").trim();
  // fx's files on the tmpfs, as the test reaches them from outside the
  // namespace: through the fx process's own root.
  const inside = (path: string) => join(`/proc/${pid()}/root`, path);
  const logPath = () => {
    const sessions = inside(join(home, ".fx", "sessions", "v2"));
    const id = readdirSync(sessions).find((entry) => !entry.startsWith(".") && existsSync(join(sessions, entry, "log.jsonl")));
    return id ? join(sessions, id, "log.jsonl") : "";
  };
  // The caller ends the session only once this returns it, so a launch that
  // fails here ends its own.
  try {
    await app.waitForComposer(TIMEOUT);
    for (let at = 0; at < prompt.length; at += SEND_CHUNK) await app.sendLiteralText(prompt.slice(at, at + SEND_CHUNK));
    await app.sendKeys("Enter");
    await Promise.race([
      requested,
      Bun.sleep(TIMEOUT).then(() => {
        throw new Error("timed out waiting for the prompt's request");
      }),
    ]);
  } catch (err) {
    await app.kill();
    throw err;
  }
  return { app, log: () => readFileSync(logPath(), "utf8"), logPath, inside, pid, trace };
}

test.skipIf(!ready)("the app: a cancel whose mark needs a new block after the disk filled lands in the log's reserve, and the next launch does not continue the turn", async () => {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-full-disk-")));
  mkdirSync(join(root, "workspace"));
  const base = "Task cancelled on a full disk";
  const after = "After the full disk.";
  const turnRequests: string[] = [];
  const waiting: Array<() => void> = [];
  const nextRequest = () => new Promise<void>((resolve) => waiting.push(resolve));
  // Each prompt's request waits until the test ends: its turn runs until Esc.
  const held = [helpers.heldFakeGatewayFinalText(), helpers.heldFakeGatewayFinalText()];
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    if (body.includes(after)) return helpers.fakeGatewayFinalText("AFTER_FULL_DISK");
    if (!body.includes(base)) return helpers.fakeGatewayFinalText("UNRELATED");
    turnRequests.push(body);
    waiting.shift()?.();
    return turnRequests.length <= held.length ? held[turnRequests.length - 1].response : helpers.fakeGatewayFinalText("CANCELLED_TURN_CONTINUED");
  });
  const env = {
    AI_GATEWAY_API_KEY: "fake-full-disk-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    NO_COLOR: "1",
  };
  const launches: Launch[] = [];
  try {
    // A probe launch learns where the log's end sits while the request
    // waits, and how many times the prompt is in it.
    const probePad = "a".repeat(64);
    let requested = nextRequest();
    const probe = await launch(root, "probe", env, `${base} ${probePad}.`, requested);
    launches.push(probe);
    const probeLog = probe.log();
    const copies = probeLog.split(`${base} ${probePad}.`).length - 1;
    expect(copies).toBeGreaterThan(0);
    spawnSync("kill", ["-KILL", probe.pid()]);
    await probe.app.kill();
    launches.pop();

    // The real launch pads its prompt so the log's end sits just short of
    // the reserve's edge: the cancel's mark needs the log's next step.
    const probeEnd = Buffer.byteLength(probeLog);
    let pad = probePad.length;
    const endFor = (n: number) => probeEnd + copies * (n - probePad.length);
    const short = (end: number) => RESERVE_EDGE - end;
    while (!(short(endFor(pad)) >= SHORT_OF_EDGE[0] && short(endFor(pad)) <= SHORT_OF_EDGE[1])) pad += 1;
    requested = nextRequest();
    const run = await launch(root, "run", env, `${base} ${"a".repeat(pad)}.`, requested);
    launches.push(run);
    const end = Buffer.byteLength(run.log());
    expect({ end, short: short(end) }).toEqual({ end: endFor(pad), short: short(endFor(pad)) });

    // DiskFills: the disk refuses every new block from here on.
    const disk = join(root, "disk");
    spawnSync("dd", ["if=/dev/zero", `of=${run.inside(join(disk, "fill"))}`, `bs=${BLOCK}`], { stdio: "ignore" });
    expect(spawnSync("dd", ["if=/dev/zero", `of=${run.inside(join(disk, "more"))}`, `bs=${BLOCK}`, "count=1"], { stdio: "ignore" }).status).not.toBe(0);

    // Esc: the person cancels the turn (Esc twice), and the marker writes
    // its mark.
    await run.app.sendInterruptEscapePair();
    const cancelled = await run.app.waitForText("Cancelled", 10_000).then(() => true, () => false);
    const log = run.log();
    const id = run.logPath().split("/").at(-2)!;
    const kept = join(root, "kept");
    cpSync(run.inside(join(disk, "home", ".fx")), join(kept, ".fx"), { recursive: true });
    writeFileSync(join(root, "log.jsonl"), log);

    // Crash: fx dies by `kill -9`.
    spawnSync("kill", ["-KILL", run.pid()]);
    // The mark ends past the reserve's edge, so it landed in the reserve.
    expect({
      step: "MarkSync",
      cancelled,
      marked: kinds(log).includes("turn_cancelling"),
      torn: kinds(log).includes("torn"),
      inReserve: Buffer.byteLength(log) > RESERVE_EDGE,
    }).toEqual({
      step: "MarkSync",
      cancelled: true,
      marked: true,
      torn: false,
      inReserve: true,
    });

    // The next launch, on a disk with room, takes a new prompt and does not
    // continue the cancelled turn.
    // Not `spawnSync`: the fake gateway answers on this process's own loop.
    const resumed = Bun.spawn([binary, "ask", "--resume", id, after], {
      cwd: join(root, "workspace"),
      env: testEnvironment({ ...env, HOME: kept }),
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const timer = setTimeout(() => resumed.kill(), TIMEOUT * 2);
    const [code, stdout] = await Promise.all([resumed.exited, new Response(resumed.stdout).text()]);
    clearTimeout(timer);
    expect({ code, output: stdout.includes("AFTER_FULL_DISK") }).toEqual({ code: 0, output: true });
    expect({ rule: "FullDiskCancelKept", requests: turnRequests.length }).toEqual({ rule: "FullDiskCancelKept", requests: 2 });
  } finally {
    const keep = join(artifacts, "turn-cancel-full-disk");
    mkdirSync(keep, { recursive: true });
    if (existsSync(join(root, "log.jsonl"))) cpSync(join(root, "log.jsonl"), join(keep, "log.jsonl"));
    for (const name of ["probe", "run"]) {
      for (const file of ["fx-trace.log", "stderr.log"]) {
        if (existsSync(join(root, name, file))) cpSync(join(root, name, file), join(keep, `${name}-${file}`));
      }
    }
    for (const started of launches) {
      writeFileSync(join(keep, "pane.txt"), await started.app.capturePane().catch(() => ""));
      await started.app.kill();
    }
    for (const response of held) response.dispose();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 8);

// The fake model's window: an automatic compaction starts once a request
// reaches 10% of what is left after the output's 8192 tokens, which a.txt's
// read passes and the prompt alone does not (`tests/e2e/tui-compaction-activity.test.ts`).
const COMPACT_AT_TOKENS = 7_800;
const CONTEXT_WINDOW = COMPACT_AT_TOKENS * 10 + 8192;

test.skipIf(!ready)("the app: a cancel while compaction records wait, on a disk that filled while the session was live, lands alone in the log's reserve, and the next launch does not continue the turn", async () => {
  // #5918's deep review: the mark took the records that waited, so it was no
  // lone mark, and the full disk refused it (`TurnCancel.tla`
  // FullDiskCancelKept, current-full-mark-takes-records).
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-full-disk-records-")));
  const workspace = join(root, "workspace");
  mkdirSync(workspace);
  const letters = "a b c d e f g h i j k l m n o p q r s t";
  writeFileSync(join(workspace, "a.txt"), `${letters}\n`.repeat(1000));
  const prompt = "Read a.txt before the disk fills";
  const after = "After the compaction records.";
  // The compaction saves its records (the turn's part, the read's tool call)
  // before it asks for the summary, and that request waits: the records wait
  // for the next write (`src/core/compactor/summarize.zig`).
  let summaries = 0;
  let turnSteps = 0;
  const waiting: Array<() => void> = [];
  const summaryHeld = new Promise<void>((resolve) => waiting.push(resolve));
  const hold = helpers.heldFakeGatewayFinalText();
  const gateway = helpers.startDynamicFakeGateway(async (body: string) => {
    const request = JSON.parse(body);
    const summary = (request.toolChoice?.type === "none" && request.tools?.length === 0) ||
      body.includes("Write the compaction notes") || body.includes("Your notes on the turns above left some out");
    if (summary) {
      summaries += 1;
      waiting.shift()?.();
      return summaries === 1 ? hold.response : helpers.fakeGatewayFinalText("UNEXPECTED_SECOND_SUMMARY");
    }
    if (body.includes(after)) return helpers.fakeGatewayFinalText("AFTER_RECORDS");
    if (!body.includes(prompt)) return helpers.fakeGatewayFinalText("UNRELATED");
    turnSteps += 1;
    if (turnSteps === 1) return helpers.fakeGatewayToolCall("read_a", "read_file", { path: "a.txt", line_count: 1000 });
    return helpers.fakeGatewayFinalText("CANCELLED_TURN_CONTINUED");
  }, { models: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: CONTEXT_WINDOW, max_tokens: 8192 }] });
  const env = {
    AI_GATEWAY_API_KEY: "fake-full-disk-key",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
    NO_COLOR: "1",
  };
  let run: Launch | undefined;
  try {
    run = await launch(root, "records", env, prompt, summaryHeld, { auto_compact_percent: 10 });
    expect({ summaries, turnSteps }).toEqual({ summaries: 1, turnSteps: 1 });

    // DiskFills while the session is live: no write failed yet.
    const disk = join(root, "disk");
    spawnSync("dd", ["if=/dev/zero", `of=${run.inside(join(disk, "fill"))}`, `bs=${BLOCK}`], { stdio: "ignore" });
    expect(spawnSync("dd", ["if=/dev/zero", `of=${run.inside(join(disk, "more"))}`, `bs=${BLOCK}`, "count=1"], { stdio: "ignore" }).status).not.toBe(0);

    // Esc: the person cancels the turn, which stops its compaction, and the
    // marker writes its mark.
    await run.app.sendInterruptEscapePair();
    const cancelled = await run.app.waitForText("Compaction cancelled", 10_000).then(() => true, () => false);
    const log = run.log();
    const id = run.logPath().split("/").at(-2)!;
    const kept = join(root, "kept");
    cpSync(run.inside(join(disk, "home", ".fx")), join(kept, ".fx"), { recursive: true });
    writeFileSync(join(root, "log.jsonl"), log);
    writeFileSync(join(root, "pane.txt"), await run.app.capturePane().catch(() => ""));
    spawnSync("kill", ["-KILL", run.pid()]);
    // The mark went alone: no line of the waiting compaction records landed.
    const recordLines = log.split("\n").filter((line) => line.includes('"kind":"set"') && line.includes("compaction_records")).length;
    expect({
      step: "MarkSync",
      cancelled,
      marked: kinds(log).includes("turn_cancelling"),
      torn: kinds(log).includes("torn"),
      recordLines,
    }).toEqual({ step: "MarkSync", cancelled: true, marked: true, torn: false, recordLines: 0 });

    // The next launch, on a disk with room, does not continue the turn.
    const resumed = Bun.spawn([binary, "ask", "--resume", id, after], {
      cwd: workspace,
      env: testEnvironment({ ...env, HOME: kept }),
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const timer = setTimeout(() => resumed.kill(), TIMEOUT * 2);
    const [code, stdout] = await Promise.all([resumed.exited, new Response(resumed.stdout).text()]);
    clearTimeout(timer);
    expect({ code, output: stdout.includes("AFTER_RECORDS") }).toEqual({ code: 0, output: true });
    expect({ rule: "FullDiskCancelKept", turnSteps }).toEqual({ rule: "FullDiskCancelKept", turnSteps: 1 });
  } finally {
    const keep = join(artifacts, "turn-cancel-full-disk-records");
    mkdirSync(keep, { recursive: true });
    for (const file of ["log.jsonl", "pane.txt"]) {
      if (existsSync(join(root, file))) cpSync(join(root, file), join(keep, file));
    }
    for (const file of ["fx-trace.log", "stderr.log"]) {
      if (existsSync(join(root, "records", file))) cpSync(join(root, "records", file), join(keep, file));
    }
    await run?.app.kill();
    hold.dispose();
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}, TIMEOUT * 8);
