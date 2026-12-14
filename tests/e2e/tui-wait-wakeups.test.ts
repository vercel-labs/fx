import { afterEach, describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../evals/eval-helpers";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  fakeShellRun,
  type FakeGatewayResponse,
  shellQuote,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
} from "./tmux-helpers";

// A turn that waits for the person's answer lets fx's event loop sleep as it
// does at an idle prompt. Each time the loop's poll wakes, its thread gives up
// the CPU once more, which Linux counts per thread in /proc.
const COUNTS_WAKES = process.platform === "linux";
const TIMEOUT = 30_000;
// How long the test counts the event loop's wakes while the prompt waits.
const WINDOW_MS = 2_000;
// An idle poll (250 ms) wakes about 4 times a second, and a loop at the active
// rate (8 ms) about 120. The limit leaves room for a frame or a trace write.
const MAX_WAKES_PER_SECOND = 20;
const QUESTION = "Which step comes next?";
const APPROVAL_PROMPT = "Would you like to run the following command?";

const roots: string[] = [];
const gateways: Array<{ stop(): void }> = [];
let activeSession: TmuxSession | null = null;

afterEach(async () => {
  if (activeSession) {
    await activeSession.kill();
    activeSession = null;
  }
  for (const gateway of gateways.splice(0)) gateway.stop();
  for (const root of roots.splice(0)) rmSync(root, { recursive: true, force: true });
});

async function launch(responses: FakeGatewayResponse[]) {
  const root = realpathSync(mkdtempSync(join(tmpdir(), "fx-wait-wakeups-e2e-")));
  roots.push(root);
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({ sandbox: "none", permission_mode: "ask", permission: {} }),
  );
  const gateway = startFakeGateway(responses);
  gateways.push(gateway);
  const stderrPath = join(root, "stderr.log");
  writeFileSync(stderrPath, "");
  activeSession = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: workspace,
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-wait-wakeups-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "ask",
      FX_AUTO_UPGRADE: "0",
      NO_COLOR: "1",
    },
    stderrPath,
    width: 120,
    height: 40,
  });
  await activeSession.waitForComposer(TIMEOUT);
  return { session: activeSession, stderrPath, workspace };
}

/// The times fx's main thread, which runs the event loop, gave up the CPU.
function mainThreadWakes(pid: number): number {
  const status = readFileSync(`/proc/${pid}/task/${pid}/status`, "utf8");
  const count = status.match(/^voluntary_ctxt_switches:\s+(\d+)$/m)?.[1];
  if (count === undefined) throw new Error(`no voluntary_ctxt_switches for ${pid}`);
  return Number.parseInt(count, 10);
}

/// The event loop's wakes per second over `WINDOW_MS`. The count needs a span
/// of time, so this waits the window out: no signal marks a wake that did not
/// happen.
async function wakesPerSecond(session: TmuxSession): Promise<number> {
  const pid = session.processPid();
  const before = mainThreadWakes(pid);
  await Bun.sleep(WINDOW_MS);
  const after = mainThreadWakes(pid);
  return (after - before) / (WINDOW_MS / 1000);
}

describe.skipIf(!tmuxAvailable() || !COUNTS_WAKES)("tui: a turn that waits for the person sleeps", () => {
  test(
    "the event loop sleeps while a question waits for the person's answer",
    async () => {
      const { session, stderrPath } = await launch([
        fakeGatewayToolCall("question_1", "ask_user_question", {
          questions: [
            {
              question: QUESTION,
              options: [
                { label: "Read the files", description: "Look first." },
                { label: "Run the tests", description: "Check first." },
              ],
            },
          ],
        }),
        fakeGatewayFinalText("Question answered."),
      ]);
      await session.sendText("Ask me which step comes next.");
      await session.waitForText(QUESTION, TIMEOUT);

      expect(await wakesPerSecond(session)).toBeLessThan(MAX_WAKES_PER_SECOND);

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("Question answered.", TIMEOUT);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );

  test(
    "the event loop sleeps while a command waits for the person's approval",
    async () => {
      const { session, stderrPath, workspace } = await launch([
        fakeShellRun("command_1", "touch approved.txt"),
        fakeGatewayFinalText("Command approved."),
      ]);
      await session.sendText("Make the approved file.");
      await session.waitForText(APPROVAL_PROMPT, TIMEOUT);

      expect(await wakesPerSecond(session)).toBeLessThan(MAX_WAKES_PER_SECOND);

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("Command approved.", TIMEOUT);
      expect(existsSync(join(workspace, "approved.txt"))).toBe(true);
      expect(session.isAlive()).toBe(true);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    TIMEOUT * 2,
  );
});
