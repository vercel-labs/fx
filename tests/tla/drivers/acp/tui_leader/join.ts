// Runtime driver for S14a-3: runs the real fx TUI in tmux, with an isolated home and a
// short isolated TMPDIR, against a fake Gateway, and asks a JSON-RPC test client on the
// TUI's leader socket for `initialize` and for `session/load` of the TUI-led session.
// The answers are checked by name: InitializeLeader (the answer names the TUI's pid and
// the session), JoinSavedTurns (the saved turn is replayed before the answer), and
// AnswerLast (the answer comes after the replay). The run is also checked by TLC through
// tests/tla/acp/AcpTuiLeaderTrace.tla, against the rules config MCAcpTuiLeader.
//
// The TUI's socket serves both since S14a-3; before it, both got -32601 and these checks were
// red. The model and the trace are checked by TLC.
//
//   bun tests/tla/drivers/acp/tui_leader/join.ts
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, dirname, join } from "node:path";
import { binary } from "../../lib/context";
import { heldLock, parseAll, recordOf, talk, type Message } from "./socket";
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
const FIRST_REPLY_TEXT = "TUI_JOIN_FIRST";
const INIT_ID = 1;
const LOAD_ID = 2;

type Verdict = { rule: string; ok: boolean; detail: string };
const verdicts: Verdict[] = [];

function check(rule: string, ok: boolean, detail: string): void {
  verdicts.push({ rule, ok, detail });
  console.log(`${ok ? "ok  " : "FAIL"} ${rule}: ${detail}`);
}

async function main(): Promise<void> {
  const home = createIsolatedTestHome();
  const tmp = mkdtempSync(join(tmpdir(), "s14a3-"));
  const workspace = mkdtempSync(join(tmpdir(), "s14a3-ws-"));
  const gateway = startFakeGateway([fakeGatewayFinalText(FIRST_REPLY_TEXT)]);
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
    await tui.waitForReplyAndTurnEnd(FIRST_REPLY_TEXT, TIMEOUT_MS);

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
      // The saved turn's own frames: its prompt and its reply. The session's title, which the
      // join also sends, holds the prompt's text too, so a match on the text alone proves nothing.
      const kindOf = (m: Message) => (m as any).params?.update?.sessionUpdate;
      const replayedPrompt = updates.some((m) => kindOf(m) === "user_message_chunk" && JSON.stringify(m).includes(FIRST_TURN_TEXT));
      const replayedReply = updates.some((m) => kindOf(m) === "agent_message_chunk" && JSON.stringify(m).includes(FIRST_REPLY_TEXT));
      const replayed = replayedPrompt && replayedReply;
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
