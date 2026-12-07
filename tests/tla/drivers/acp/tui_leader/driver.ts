// Runtime driver for S14a-2: runs the real fx TUI in tmux, with an isolated home and a
// short isolated TMPDIR, against a fake Gateway, and checks what it observes against the
// named rules of tests/tla/acp/AcpTuiLeader.tla. The model itself is checked by
// check-spec.ts (TLC, every config). This driver checks one run of the real binary.
//
// The plan, in order: the first turn takes the session lock; a JSON-RPC test client
// connects to the leader socket: `initialize` is answered, and a request the TUI does not
// serve gets -32601 (S14a-3); a second `fx -c` and a second `fx acp`
// load of that session are refused while the TUI leads; `/quit` ends cleanly; a second
// turn, then `kill -9`; `fx acp` on the same home takes over the dead leader's folder.
//
//   bun tests/tla/drivers/acp/tui_leader/driver.ts
//
// Rules checked by name: ListenFirst, RecordFollowsLock, Connect, Refusal,
// SecondFxRefused, NormalExitClears, CrashLeavesRecord, DeadFolderTakenOver. Today's code
// is red: the TUI holds its session lock with a PID only, so no socket listens and no
// record is written. The second-process refusals must hold before and after S14a-2.
// No model call: the fake Gateway answers each request. The TUI gets a fake AI_GATEWAY_API_KEY
// value, and no real key is read. The TUI needs some key value to start a turn at all: without
// one it stops at "fx needs access to Vercel AI Gateway". The value is a literal that is not a
// secret, and the TUI sends it only to the fake Gateway, whose URL this driver pins to 127.0.0.1.
// Both real keys stay unset in the shell that runs the driver.
//
// Each run's observations are also checked by TLC: the trace module tests/tla/acp/
// AcpTuiLeaderTrace.tla, through trace.ts. Today's run is a behavior of the planted
// tui-lock-before-listen config with no record. The rules model must accept it once S14a-2 lands.
import { spawn } from "node:child_process";
import { createConnection } from "node:net";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { binary } from "../../lib/context";
import { outDir } from "./tlc";
import { RULES, TODAY, type Observation, validate } from "./trace";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv } from "../../../../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  fakeGatewayFinalText,
  killLiveTmuxSessions,
  shellQuote,
  startFakeGateway,
} from "../../../../e2e/tmux-helpers";

const TIMEOUT_MS = 60_000;
const LEADER_FOLDER_PREFIX = "fx-leader-";
const SECOND_FX_MESSAGE = "another fx process may be using this session";
const INIT = JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
const NOTIFICATION = JSON.stringify({ jsonrpc: "2.0", method: "session/cancel", params: { sessionId: "none" } });
// A request the TUI's socket does not serve until S14b.
const UNSERVED = JSON.stringify({ jsonrpc: "2.0", id: 3, method: "session/new", params: { cwd: "/", mcpServers: [] } });

type Verdict = { rule: string; ok: boolean; detail: string };
const verdicts: Verdict[] = [];

function check(rule: string, ok: boolean, detail: string): void {
  verdicts.push({ rule, ok, detail });
  console.log(`${ok ? "ok  " : "FAIL"} ${rule}: ${detail}`);
}

type Lock = { path: string; bytes: string };
type LeaderRecord = { socket: string; pid: number };

function leaderFolders(tmp: string): string[] {
  return readdirSync(tmp).filter((name) => name.startsWith(LEADER_FOLDER_PREFIX));
}

function locks(home: string): Lock[] {
  const root = join(home, ".fx", "sessions");
  if (!existsSync(root)) return [];
  return readdirSync(root, { recursive: true })
    .map(String)
    .filter((path) => basename(path) === "lock")
    .map((path) => ({ path: join(root, path), bytes: readFileSync(join(root, path), "utf8") }));
}

function heldLock(home: string): Lock | undefined {
  return locks(home).find((lock) => lock.bytes.trim().length > 0);
}

function recordOf(bytes: string): LeaderRecord | null {
  try {
    const value = JSON.parse(bytes.trim());
    if (typeof value.socket === "string" && typeof value.pid === "number") return value as LeaderRecord;
  } catch {
    // A PID-only lock is not a record.
  }
  return null;
}

// Sends the lines to a socket and collects what comes back. Resolves early once
// `expect` replies arrive, otherwise after `waitMs`. `connected` is false when the
// socket refuses or does not exist.
function talk(path: string, lines: string[], expect: number, waitMs: number): Promise<{ connected: boolean; replies: string[] }> {
  return new Promise((resolve) => {
    const replies: string[] = [];
    let buffer = "";
    const socket = createConnection({ path });
    const finish = (connected: boolean) => {
      clearTimeout(timer);
      socket.destroy();
      resolve({ connected, replies });
    };
    const timer = setTimeout(() => finish(true), waitMs);
    socket.setEncoding("utf8");
    socket.on("connect", () => {
      for (const line of lines) socket.write(`${line}\n`);
    });
    socket.on("data", (chunk: string) => {
      buffer += chunk;
      let end = buffer.indexOf("\n");
      while (end !== -1) {
        replies.push(buffer.slice(0, end));
        buffer = buffer.slice(end + 1);
        end = buffer.indexOf("\n");
      }
      if (replies.length >= expect) finish(true);
    });
    socket.on("error", () => finish(false));
  });
}

// Runs `fx` with `args` in `cwd` and returns its exit code and stderr. Killed after 60 s.
function runFx(args: string[], cwd: string, env: Record<string, string | undefined>, stdin?: string): Promise<{ code: number | null; stdout: string; stderr: string }> {
  return new Promise((resolve) => {
    const child = spawn(binary, args, { cwd, env: env as NodeJS.ProcessEnv, stdio: [stdin === undefined ? "ignore" : "pipe", "pipe", "pipe"] });
    let stdout = "";
    let stderr = "";
    child.stdout.on("data", (chunk) => (stdout += chunk));
    child.stderr.on("data", (chunk) => (stderr += chunk));
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, stdout, stderr });
    });
    if (stdin !== undefined) child.stdin?.end(stdin);
  });
}

// A second `fx acp` that loads one session: initialize, then session/load. Returns the
// answer to session/load.
// `stderr` collects what fx acp writes to stderr. The takeover check passes a trace scope in env,
// so a kept folder shows its reason. `whileHeld` runs after the answer, while fx acp still holds
// the session, before its stdin closes: a close clears its record.
async function acpLoad(sessionId: string, cwd: string, env: Record<string, string | undefined>, stderr: { text: string } = { text: "" }, whileHeld: () => void = () => {}): Promise<{ result?: unknown; error?: { code: number; message: string } } | null> {
  const load = JSON.stringify({ jsonrpc: "2.0", id: 2, method: "session/load", params: { sessionId, cwd, mcpServers: [] } });
  const child = spawn(binary, ["acp"], { cwd, env: env as NodeJS.ProcessEnv, stdio: ["pipe", "pipe", "pipe"] });
  child.stderr.on("data", (chunk) => (stderr.text += chunk));
  let stdout = "";
  const answered = new Promise<unknown>((resolve) => {
    child.stdout.on("data", (chunk) => {
      stdout += chunk;
      for (const line of stdout.split("\n")) {
        if (!line.trim()) continue;
        try {
          const value = JSON.parse(line);
          if (value.id === 2) resolve(value);
        } catch {
          // A partial line waits for its end.
        }
      }
    });
  });
  child.stdin.write(`${INIT}\n`);
  child.stdin.write(`${load}\n`);
  const value = (await Promise.race([answered, new Promise((resolve) => setTimeout(() => resolve(null), 60_000))])) as any;
  whileHeld();
  // Closing stdin ends fx acp the normal way, which removes the leader folder it made.
  child.stdin.end();
  const exited = await new Promise<boolean>((resolve) => {
    const wait = setTimeout(() => resolve(false), 20_000);
    child.once("close", () => {
      clearTimeout(wait);
      resolve(true);
    });
  });
  if (!exited) child.kill("SIGKILL");
  return value;
}

// The pane stays after its process ends (remainOnExit), so wait for the pane to die.
async function paneDead(tmux: TmuxSession, ms: number): Promise<boolean> {
  const until = Date.now() + ms;
  while (tmux.isPaneAlive() && Date.now() < until) await new Promise((resolve) => setTimeout(resolve, 100));
  return !tmux.isPaneAlive();
}

async function main(): Promise<void> {
  const home = createIsolatedTestHome();
  const tmp = mkdtempSync(join(tmpdir(), "s14a2-"));
  const workspace = mkdtempSync(join(tmpdir(), "s14a2-ws-"));
  const gateway = startFakeGateway([
    fakeGatewayFinalText("TUI_LEADER_FIRST"),
    fakeGatewayFinalText("TUI_LEADER_SECOND"),
    fakeGatewayFinalText("TUI_LEADER_LOAD"),
  ]);
  const env = fxChildEnv({
    HOME: home,
    // A fake key for the fake Gateway on 127.0.0.1, as the other e2e tests set it. No real key is read.
    AI_GATEWAY_API_KEY: "fake-s14a2-driver-key",
    TMPDIR: tmp,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  });
  const tuiOptions = { cmd: shellQuote(binary), cwd: workspace, env, width: 120, height: 40, isolated: true, remainOnExit: true };
  // What the driver observed, in order, for the TLC trace check.
  const seen: Observation[] = [];

  try {
    // 1. The first turn starts the session, which goes live and takes its lock.
    const tui = await TmuxSession.create(tuiOptions);
    await tui.waitForComposer(TIMEOUT_MS);
    seen.push({ op: "start", who: "p1", found: "-" });
    await tui.sendText("first turn");
    await tui.waitForReplyAndTurnEnd("TUI_LEADER_FIRST", TIMEOUT_MS);
    const held = heldLock(home);
    const folders = leaderFolders(tmp);
    check("ListenFirst", held === undefined || folders.length > 0, `lock ${held ? "holds bytes" : "is empty"}, leader folders ${folders.length}`);
    const record = held ? recordOf(held.bytes) : null;
    if (folders.length > 0) seen.push({ op: "listen", who: "p1", found: "-" });
    if (held) seen.push({ op: "lock", who: "p1", found: "-" });
    if (record) seen.push({ op: "record", who: "p1", found: "-" });
    check("RecordFollowsLock", record !== null, record ? "lock holds a record" : `lock holds ${JSON.stringify(held?.bytes ?? "")}`);

    // 2. A JSON-RPC test client on the socket the record names.
    const sessionId = held ? basename(dirname(held.path)) : "";
    seen.push({ op: "read", who: "reader", found: record ? "record" : "none" });
    const probe = record ? await talk(record.socket, [INIT, NOTIFICATION, UNSERVED], 99, 1_500) : { connected: false, replies: [] as string[] };
    if (probe.connected && record) seen.push({ op: "connect", who: "reader", found: "-" });
    check("Connect", probe.connected, record ? (probe.connected ? "socket accepts a connection" : "socket refuses the connection") : "no socket named by the lock");
    const parsed = probe.replies.map((line) => JSON.parse(line));
    const answered = parsed.find((m) => m.id === 1)?.result?._meta?.["sh.fx/leader"] !== undefined;
    const unserved = parsed.find((m) => m.id === 3)?.error?.code === -32601;
    const refused = parsed.length === 2 && answered && unserved;
    check("Refusal", refused, `replies ${JSON.stringify(parsed)} (expected the initialize answer, one -32601 for id 3, none for the notification)`);

    // 3. A second fx in the same workspace, and a second fx acp loading the session: both
    // are refused while this TUI leads, with today's messages.
    const second = await TmuxSession.create({ ...tuiOptions, cmd: `${shellQuote(binary)} -c` });
    await paneDead(second, TIMEOUT_MS);
    const transcript = await second.captureFullScrollback();
    const status = second.paneStatus().status;
    check("SecondFxRefused", transcript.includes(SECOND_FX_MESSAGE) && status === 1, `fx -c exit ${status}, transcript ${transcript.includes(SECOND_FX_MESSAGE) ? "has" : "lacks"} the message`);
    await second.kill();
    const loaded = sessionId ? await acpLoad(sessionId, workspace, env) : null;
    check("SecondAcpRefused", loaded?.error?.code === -32603 && loaded.error.message === "Session is busy", `session/load answered ${JSON.stringify(loaded)}`);

    // 4. A clean /quit clears the record, empties the lock, removes the folder, exits 0.
    await tui.sendText("/quit");
    const ended = await paneDead(tui, TIMEOUT_MS);
    const afterQuit = locks(home).map((lock) => lock.bytes).join("");
    const exit = tui.paneStatus().status;
    if (record) seen.push({ op: "clear", who: "p1", found: "-" });
    if (held && afterQuit.trim() === "") seen.push({ op: "unlock", who: "p1", found: "-" });
    if (ended) seen.push({ op: "exit", who: "p1", found: "-" });
    check("NormalExitClears", ended && afterQuit.trim() === "" && leaderFolders(tmp).length === 0 && exit === 0, `ended ${ended}, lock ${JSON.stringify(afterQuit)}, folders ${leaderFolders(tmp).length}, exit ${exit}`);

    // 5. A second turn, then kill -9: the record and folder stay on disk.
    const tui2 = await TmuxSession.create(tuiOptions);
    await tui2.waitForComposer(TIMEOUT_MS);
    seen.push({ op: "start", who: "p2", found: "-" });
    await tui2.sendText("second turn");
    await tui2.waitForReplyAndTurnEnd("TUI_LEADER_SECOND", TIMEOUT_MS);
    if (leaderFolders(tmp).length > 0) seen.push({ op: "listen", who: "p2", found: "-" });
    const held2 = heldLock(home);
    if (held2) seen.push({ op: "lock", who: "p2", found: "-" });
    if (held2 && recordOf(held2.bytes)) seen.push({ op: "record", who: "p2", found: "-" });
    const pid = tui2.processPid();
    process.kill(pid, "SIGKILL");
    seen.push({ op: "crash", who: "p2", found: "-" });
    await paneDead(tui2, TIMEOUT_MS);
    const crashed = heldLock(home);
    const crashedRecord = crashed ? recordOf(crashed.bytes) : null;
    const crashedSession = crashed ? basename(dirname(crashed.path)) : "";
    const deadFolders = leaderFolders(tmp);
    check("CrashLeavesRecord", crashedRecord?.pid === pid && deadFolders.length === 1, `record pid ${crashedRecord?.pid ?? "none"} (killed ${pid}), leader folders ${deadFolders.length}`);

    // 6. fx acp on the same home loads the session the crashed TUI held (the second turn's
    // session, not the first one, whose lock /quit cleared): it takes the lock, removes the
    // dead folder before its own record is written.
    const deadFolder = deadFolders[0];
    const takeoverStderr = { text: "" };
    const beforeTakeover = heldLock(home);
    const during: { lock?: Lock; folders: string[] } = { folders: [] };
    await acpLoad(crashedSession, workspace, { ...env, FX_TRACE_STDERR: "1", FX_TRACE_SCOPES: "acp" }, takeoverStderr, () => {
      during.lock = heldLock(home);
      during.folders = leaderFolders(tmp);
    });
    const afterTakeover = during.lock;
    const takenRecord = afterTakeover ? recordOf(afterTakeover.bytes) : null;
    const remaining = during.folders;
    const keep = takeoverStderr.text.split("\n").filter((line) => line.includes("dead_leader")).join(" | ");
    const before = beforeTakeover ? recordOf(beforeTakeover.bytes)?.pid : "none";
    check("DeadFolderTakenOver", deadFolder !== undefined && !remaining.includes(deadFolder) && takenRecord !== null && takenRecord.pid !== pid, `dead folder ${deadFolder ? (remaining.includes(deadFolder) ? "kept" : "removed") : "absent (the crash left none)"}, lock before ${before} (killed ${pid}), lock after ${takenRecord ? "names another process" : "holds no record"}, trace ${keep || "none"}, stderr ${JSON.stringify(takeoverStderr.text.slice(0, 600))}`);

    await tui.kill();
    await tui2.kill();
  } catch (error) {
    check("Run", false, `the run stopped: ${String(error)}`);
  } finally {
    await killLiveTmuxSessions();
    gateway.stop();
    cleanupIsolatedTestHome(home);
    rmSync(tmp, { recursive: true, force: true });
    rmSync(workspace, { recursive: true, force: true });
  }

  // The run, as TLC checks it. The rules model must accept it: that is S14a-2's rule set.
  const dir = outDir("acp-tui-leader-trace");
  const today = await validate(seen, join(dir, "today"), TODAY);
  const rules = await validate(seen, join(dir, "rules"), RULES);
  console.log(`trace: ${seen.length} observations; today's model ${today.verdict}, rules model ${rules.verdict}`);
  check("TraceRules", rules.verdict === "ACCEPTED", rules.firstDivergence ? `the rules model rejects observation ${rules.firstDivergence.step}: ${JSON.stringify(rules.firstDivergence.observation)}` : `rules model ${rules.verdict}`);

  const failed = verdicts.filter((v) => !v.ok);
  console.log(`\n${verdicts.length - failed.length} of ${verdicts.length} rules hold`);
  if (failed.length > 0) process.exit(1);
}

await main();
