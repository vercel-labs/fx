// Runtime driver for S14a-3's publish points: runs the real fx TUI in tmux against a fake
// Gateway, changes what the TUI serves through its own commands, and checks each change from
// outside, in the answer that a later `session/load` on the TUI's leader socket gets
// (R-S14a3-served). Each check loads the session again until the answer shows the change or
// its deadline passes, so a TUI that misses a publish fails that check by name:
//
// - PublishEffort, PublishFast, PublishMode, PublishModel, PublishUltrafast: `/effort high`,
//   `/fast on`, `/permissions ask`, `/model <id>` and `/ultrafast on` reach the answer's
//   config options (`SettingsSync.publish`, each UI tick).
// - PublishCatalog: a model the Gateway lists after a catalog refresh is in the answer's model
//   options (the catalog's own lock, read at each answer).
// - PublishNew and RetireOld: after `/new`, the new session is served and the old one is not
//   (`serveSession` in `beginFreshV2Session`, `retireServedSession` in `closeV2Session`).
// - PublishResume: `fx --resume <id>` serves the resumed session (`installResumedV2Session`).
// - PublishPick: a session picked with `/resume` is served (`installPickedSession`).
//
// The provider is not checked: the TUI's answer has no provider option, since it passes no
// provider definitions.
//
//   bun tests/tla/drivers/acp/tui_leader/publish.ts
import { mkdtempSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { binary } from "../../lib/context";
import { lockSession, locks, parseAll, recordOf, talk, type Message } from "./socket";
import { cleanupIsolatedTestHome, createIsolatedTestHome, fxChildEnv } from "../../../../evals/eval-helpers";
import {
  TmuxSession,
  fakeGatewayFinalText,
  killLiveTmuxSessions,
  shellQuote,
  startFakeGateway,
} from "../../../../e2e/tmux-helpers";

const TIMEOUT_MS = 60_000;
/// How long a check loads the session again before it fails.
const PUBLISH_DEADLINE_MS = 20_000;
/// How long one load waits for its answer.
const LOAD_WAIT_MS = 4_000;
/// The model picker refetches the catalog only when the last fetch is older than this
/// (`picker_revalidate_floor_ms` in src/core/app/model_cache_runtime.zig), with a margin.
const CATALOG_FLOOR_MS = 5_500;
const INIT_ID = 1;
const LOAD_ID = 2;

const FIRST_MODEL = "anthropic/claude-opus-4.8";
const ULTRA_MODEL = "openai/gpt-6-astra";
const LATER_MODEL = "private-team/later-model";

type Verdict = { rule: string; ok: boolean; detail: string };
const verdicts: Verdict[] = [];

function check(rule: string, ok: boolean, detail: string): void {
  verdicts.push({ rule, ok, detail });
  console.log(`${ok ? "ok  " : "FAIL"} ${rule}: ${detail}`);
}

/// The Gateway's catalog: the first model has effort levels and Fast, the second has the
/// Ultrafast lane, and the later one is listed only after `withLater` is set.
function catalog(withLater: boolean) {
  const models: any[] = [
    {
      id: FIRST_MODEL,
      type: "language",
      released: 400,
      tags: ["reasoning", "tool-use"],
      reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
      fast_options: [{ type: "toggle" }],
      context_window: 1_000_000,
      max_tokens: 32_000,
    },
    {
      id: ULTRA_MODEL,
      type: "language",
      owned_by: "openai",
      tags: ["tool-use", "reasoning"],
      reasoning_options: [{ type: "effort", values: ["high", "xhigh"] }],
      pricing: {
        input_cache_read: "0.000001",
        service_tiers: {
          priority: { input: "0.00003", output: "0.00015", input_cache_read: "0.000003" },
          ultrafast: { input: "0.00006", output: "0.0003", input_cache_read: "0.000006" },
        },
      },
    },
  ];
  if (withLater) models.push({ id: LATER_MODEL, type: "language", released: 100, tags: ["tool-use"], context_window: 128_000 });
  return models;
}

/// The socket of the live process that leads `sessionId`, from the session's lock.
function socketFor(home: string, sessionId: string): string | null {
  const lock = locks(home).find((entry) => lockSession(entry) === sessionId);
  return lock ? (recordOf(lock.bytes)?.socket ?? null) : null;
}

/// The id of a session whose lock holds a leader record, other than the ones in `not`.
function ledSession(home: string, not: string[] = []): string | null {
  const lock = locks(home).find((entry) => recordOf(entry.bytes) !== null && !not.includes(lockSession(entry)));
  return lock ? lockSession(lock) : null;
}

/// The answer that a new connection's `session/load` of `sessionId` gets, or null.
async function loadAnswer(home: string, sessionId: string, workspace: string): Promise<Message | null> {
  const socket = socketFor(home, sessionId) ?? (() => {
    const led = ledSession(home);
    return led ? socketFor(home, led) : null;
  })();
  if (!socket) return null;
  const init = JSON.stringify({ jsonrpc: "2.0", id: INIT_ID, method: "initialize", params: { protocolVersion: 1, clientCapabilities: {} } });
  const load = JSON.stringify({ jsonrpc: "2.0", id: LOAD_ID, method: "session/load", params: { sessionId, cwd: workspace, mcpServers: [] } });
  const answered = (lines: string[]) => parseAll(lines).some((m) => m.id === LOAD_ID);
  const replies = parseAll(await talk(socket, [init, load], LOAD_WAIT_MS, answered));
  return replies.find((m) => m.id === LOAD_ID) ?? null;
}

function option(answer: Message | null, id: string): any {
  return answer?.result?.configOptions?.find((entry: any) => entry.id === id);
}

/// Loads `sessionId` again until `holds` accepts the answer, then records the check.
async function expectAnswer(
  rule: string,
  home: string,
  sessionId: string,
  workspace: string,
  holds: (answer: Message | null) => boolean,
  describe: (answer: Message | null) => string,
): Promise<Message | null> {
  const deadline = Date.now() + PUBLISH_DEADLINE_MS;
  let answer: Message | null = null;
  while (Date.now() < deadline) {
    answer = await loadAnswer(home, sessionId, workspace);
    if (holds(answer)) break;
    await Bun.sleep(200);
  }
  check(rule, holds(answer), describe(answer));
  return answer;
}

async function main(): Promise<void> {
  const home = createIsolatedTestHome();
  const tmp = mkdtempSync(join(tmpdir(), "s14a3p-"));
  const workspace = mkdtempSync(join(tmpdir(), "s14a3p-ws-"));
  let withLater = false;
  let lastCatalogFetch = 0;
  const gateway = startFakeGateway(
    [fakeGatewayFinalText("PUBLISH_FIRST"), fakeGatewayFinalText("PUBLISH_SECOND")],
    {
      models: () => {
        lastCatalogFetch = Date.now();
        return catalog(withLater);
      },
    },
  );
  const env = fxChildEnv({
    HOME: home,
    // A fake key for the fake Gateway on 127.0.0.1, as the other e2e tests set it. No real key is read.
    AI_GATEWAY_API_KEY: "fake-s14a3-publish-key",
    TMPDIR: tmp,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_MODEL: FIRST_MODEL,
    FX_PERMISSION_MODE: "auto",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  });
  const tuiOptions = (cmd: string) => ({ cmd, cwd: workspace, env, width: 120, height: 40, isolated: true, remainOnExit: true });

  try {
    let tui = await TmuxSession.create(tuiOptions(shellQuote(binary)));
    await tui.waitForComposer(TIMEOUT_MS);
    await tui.sendText("first turn");
    await tui.waitForReplyAndTurnEnd("PUBLISH_FIRST", TIMEOUT_MS);
    const first = ledSession(home);
    if (!first) throw new Error("no lock with a leader record after the first turn");

    const base = await expectAnswer("SessionServed", home, first, workspace, (a) => a?.result !== undefined, (a) => `answer ${a?.result ? "result" : JSON.stringify(a?.error ?? "none")}`);
    const baseMode = base?.result?.modes?.currentModeId;

    await tui.sendText("/effort high");
    await expectAnswer("PublishEffort", home, first, workspace, (a) => option(a, "effort")?.currentValue === "high", (a) => `effort ${option(a, "effort")?.currentValue}`);
    await tui.sendText("/fast on");
    await expectAnswer("PublishFast", home, first, workspace, (a) => option(a, "fast")?.currentValue === "true", (a) => `fast ${option(a, "fast")?.currentValue}`);
    await tui.sendText("/permissions ask");
    await expectAnswer(
      "PublishMode",
      home,
      first,
      workspace,
      (a) => a?.result?.modes?.currentModeId !== undefined && a.result.modes.currentModeId !== baseMode,
      (a) => `mode ${baseMode} -> ${a?.result?.modes?.currentModeId}`,
    );
    // With an effort and a speed, `/model` switches at once instead of opening the model's menus.
    await tui.sendText(`/model ${ULTRA_MODEL} high normal`);
    await expectAnswer("PublishModel", home, first, workspace, (a) => option(a, "model")?.currentValue === ULTRA_MODEL, (a) => `model ${option(a, "model")?.currentValue}`);
    await tui.sendText("/ultrafast on");
    await expectAnswer("PublishUltrafast", home, first, workspace, (a) => option(a, "ultrafast")?.currentValue === "true", (a) => `ultrafast ${option(a, "ultrafast")?.currentValue}`);

    // The model picker refetches a catalog older than its floor; the refetch lists one more model.
    withLater = true;
    const fetches = gateway.modelRequests.length;
    while (Date.now() - lastCatalogFetch < CATALOG_FLOOR_MS) await Bun.sleep(100);
    await tui.sendKeys("C-p");
    await tui.waitForText("esc close", TIMEOUT_MS);
    const refetched = Date.now() + TIMEOUT_MS;
    while (gateway.modelRequests.length === fetches && Date.now() < refetched) await Bun.sleep(50);
    await tui.sendKeys("Escape");
    await tui.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT_MS);
    const listsLater = (a: Message | null) => (option(a, "model")?.options ?? []).some((entry: any) => entry.value === LATER_MODEL);
    await expectAnswer("PublishCatalog", home, first, workspace, listsLater, (a) => `${gateway.modelRequests.length - fetches} refetch, later model listed ${listsLater(a)}`);

    await tui.sendText("/new");
    await tui.waitForComposer(TIMEOUT_MS);
    await tui.sendText("second turn");
    await tui.waitForReplyAndTurnEnd("PUBLISH_SECOND", TIMEOUT_MS);
    const second = ledSession(home, [first]);
    if (!second) throw new Error("no new led session after /new");
    await expectAnswer("PublishNew", home, second, workspace, (a) => a?.result !== undefined, (a) => `new session ${a?.result ? "result" : JSON.stringify(a?.error ?? "none")}`);
    await expectAnswer("RetireOld", home, first, workspace, (a) => a?.error !== undefined, (a) => `old session ${a?.error ? JSON.stringify(a.error.message) : "still served"}`);

    await tui.sendText("/quit");
    // The pane stays after fx exits (remainOnExit), so the wait reads its status.
    const quitBy = Date.now() + TIMEOUT_MS;
    while (!tui.paneStatus().dead && Date.now() < quitBy) await Bun.sleep(50);
    check("QuitExits", tui.paneStatus().dead && tui.paneStatus().status === 0, `pane ${JSON.stringify(tui.paneStatus())}`);
    await tui.kill();
    tui = await TmuxSession.create(tuiOptions(`${shellQuote(binary)} --resume ${shellQuote(first)}`));
    await tui.waitForComposer(TIMEOUT_MS);
    await expectAnswer("PublishResume", home, first, workspace, (a) => a?.result !== undefined, (a) => `resumed session ${a?.result ? "result" : JSON.stringify(a?.error ?? "none")}`);

    await tui.sendText("/resume");
    await tui.waitForText("second turn", TIMEOUT_MS);
    await tui.sendKeys("Enter");
    await expectAnswer("PublishPick", home, second, workspace, (a) => a?.result !== undefined, (a) => `picked session ${a?.result ? "result" : JSON.stringify(a?.error ?? "none")}`);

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

  const failed = verdicts.filter((v) => !v.ok);
  console.log(`\n${verdicts.length - failed.length} of ${verdicts.length} checks hold`);
  if (failed.length > 0) process.exit(1);
}

await main();
