// Runtime driver for S14a-3: runs the real fx TUI in tmux, with an isolated home and a
// short isolated TMPDIR, against a fake Gateway, and asks a JSON-RPC test client on the
// TUI's leader socket for `initialize` and for `session/load` of the TUI-led session.
// The answers are checked by name: InitializeLeader (the answer names the TUI's pid and
// the session), JoinSavedTurns (the saved turn is replayed before the answer), and
// AnswerLast (the answer comes after the replay). The run is also checked by TLC through
// tests/tla/acp/AcpTuiLeaderTrace.tla, against the rules config MCAcpTuiLeader.
//
// Today's TUI answers both requests with -32601, so these checks are red on today's code
// until the TUI's socket serves them (S14a-3). The model and the trace are checked by TLC.
//
//   bun tests/tla/drivers/acp/tui_leader/join.ts
import { createConnection } from "node:net";
import { existsSync, mkdtempSync, readFileSync, readdirSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { binary } from "../../lib/context";
import { outDir } from "./tlc";
import { RULES, type Observation, validate } from "./trace";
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
const COLLECT_MS = 4_000;
const FIRST_TURN_TEXT = "first turn";
const INIT_ID = 1;
const LOAD_ID = 2;

type Verdict = { rule: string; ok: boolean; detail: string };
const verdicts: Verdict[] = [];

function check(rule: string, ok: boolean, detail: string): void {
  verdicts.push({ rule, ok, detail });
  console.log(`${ok ? "ok  " : "FAIL"} ${rule}: ${detail}`);
}

type Lock = { path: string; bytes: string };
type LeaderRecord = { socket: string; pid: number };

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

// Sends the lines to a socket and collects every reply that comes back within `waitMs`.
function talk(path: string, lines: string[], waitMs: number): Promise<string[]> {
  return new Promise((resolve) => {
    const replies: string[] = [];
    let buffer = "";
    const socket = createConnection({ path });
    const finish = () => {
      clearTimeout(timer);
      socket.destroy();
      resolve(replies);
    };
    const timer = setTimeout(finish, waitMs);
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
    });
    socket.on("error", finish);
  });
}

type Message = { id?: number; method?: string; result?: any; error?: any };

function parseAll(lines: string[]): Message[] {
  const out: Message[] = [];
  for (const line of lines) {
    try {
      out.push(JSON.parse(line) as Message);
    } catch {
      // A reply that is not JSON is not an answer.
    }
  }
  return out;
}

async function main(): Promise<void> {
  const home = createIsolatedTestHome();
  const tmp = mkdtempSync(join(tmpdir(), "s14a3-"));
  const workspace = mkdtempSync(join(tmpdir(), "s14a3-ws-"));
  const gateway = startFakeGateway([fakeGatewayFinalText("TUI_JOIN_FIRST")]);
  const env = fxChildEnv({
    HOME: home,
    // A fake key for the fake Gateway on 127.0.0.1, as the other e2e tests set it. No real key is read.
    AI_GATEWAY_API_KEY: "fake-s14a3-driver-key",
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
    const tui = await TmuxSession.create(tuiOptions);
    await tui.waitForComposer(TIMEOUT_MS);
    seen.push({ op: "start", who: "p1", found: "-" });
    await tui.sendText(FIRST_TURN_TEXT);
    await tui.waitForReplyAndTurnEnd("TUI_JOIN_FIRST", TIMEOUT_MS);

    const held = heldLock(home);
    const record = held ? recordOf(held.bytes) : null;
    if (held) seen.push({ op: "listen", who: "p1", found: "-" }, { op: "lock", who: "p1", found: "-" });
    if (record) seen.push({ op: "record", who: "p1", found: "-" }, { op: "turn_start", who: "p1", found: "-" }, { op: "turn_save", who: "p1", found: "-" });
    check("RecordFollowsLock", record !== null, record ? "lock holds a record" : `lock holds ${JSON.stringify(held?.bytes ?? "")}`);

    if (record && held) {
      const sessionId = basename(dirname(held.path));
      const load = JSON.stringify({ jsonrpc: "2.0", id: LOAD_ID, method: "session/load", params: { sessionId, cwd: workspace, mcpServers: [] } });
      const init = JSON.stringify({ jsonrpc: "2.0", id: INIT_ID, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
      seen.push({ op: "read", who: "reader", found: "record" });
      const replies = parseAll(await talk(record.socket, [init, load], COLLECT_MS));
      seen.push({ op: "connect", who: "reader", found: "-" });

      const initAnswer = replies.find((m) => m.id === INIT_ID);
      const leader = initAnswer?.result?._meta?.["sh.fx/leader"];
      const names = Array.isArray(leader?.sessions) && leader.sessions.includes(sessionId);
      check(
        "InitializeLeader",
        leader?.pid === record.pid && names,
        leader ? `leader pid ${leader.pid}, sessions ${JSON.stringify(leader.sessions)}` : `answer ${JSON.stringify(initAnswer?.error ?? initAnswer ?? "none")}`,
      );
      if (leader?.pid === record.pid && names) seen.push({ op: "ask", who: "reader", found: "record" });

      const loadIndex = replies.findIndex((m) => m.id === LOAD_ID);
      const loadAnswer = loadIndex >= 0 ? replies[loadIndex] : undefined;
      const updates = replies.filter((m) => m.method === "session/update");
      const replayed = updates.some((m) => JSON.stringify(m).includes(FIRST_TURN_TEXT));
      check(
        "JoinSavedTurns",
        replayed && loadAnswer?.result !== undefined,
        replayed ? `saved turn replayed, answer ${loadAnswer?.result !== undefined ? "result" : "error"}` : `no replayed turn; answer ${JSON.stringify(loadAnswer?.error ?? loadAnswer ?? "none")}`,
      );
      const answerAfterReplay = loadIndex >= 0 && replies.slice(0, loadIndex).some((m) => m.method === "session/update");
      check("AnswerLast", loadAnswer?.result !== undefined && answerAfterReplay, `answer at reply ${loadIndex}, updates before it ${answerAfterReplay}`);
      if (loadAnswer?.result !== undefined) {
        seen.push({ op: "join_load", who: "reader", found: "-" }, { op: "join_answer", who: "reader", found: "-" });
      }
    }

    await tui.kill();
  } catch (error) {
    check("Run", false, `the run stopped: ${String(error)}`);
  } finally {
    await killLiveTmuxSessions();
    gateway.stop();
    cleanupIsolatedTestHome(home);
    rmSync(tmp, { recursive: true, force: true });
    rmSync(workspace, { recursive: true, force: true });
  }

  // The run, as TLC checks it: the rules config of the TUI leader model.
  const rules = await validate(seen, join(outDir("acp-tui-join-trace"), "rules"), RULES);
  console.log(`trace: ${seen.length} observations; rules model ${rules.verdict}`);
  check(
    "TraceRules",
    rules.verdict === "ACCEPTED",
    rules.firstDivergence ? `the rules model rejects observation ${rules.firstDivergence.step}: ${JSON.stringify(rules.firstDivergence.observation)}` : `rules model ${rules.verdict}`,
  );

  const failed = verdicts.filter((v) => !v.ok);
  console.log(`\n${verdicts.length - failed.length} of ${verdicts.length} checks hold`);
  if (failed.length > 0) process.exit(1);
}

await main();
