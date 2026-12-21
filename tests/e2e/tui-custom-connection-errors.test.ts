import { describe, expect, test } from "bun:test";
import { completion, createConfiguredProviderFixture as fixture, neverAnswers } from "./fixtures/chat-completions";
import { FX_BIN, runFx } from "../evals/eval-helpers";
import { chatCompletionsCall, chatCompletionsFinishToolCalls } from "./fixtures/tool-stream-parity";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FAKE_GATEWAY_MODEL, TmuxSession, startFakeGateway, tmuxAvailable, shellQuote } from "./tmux-helpers";

// The TUI reports a custom connection's wrong settings the way `fx ask` does:
// the file, the setting's path, and what to do
// (`tests/e2e/configured-providers.test.ts` covers the other surfaces).
// tmux's exit line can push fx's message above the visible screen, so this
// reads the whole scrollback. The exit status comes from the pane's wrapper,
// which records it as fx exits: tmux can leave a pane whose process exits this
// early unreaped, and so not dead, for many seconds.
async function waitForExit(tui: TmuxSession, message: string): Promise<string> {
  const deadline = Date.now() + 15000;
  let screen = "";
  while (Date.now() < deadline && !(screen.includes(message) && tui.recordedExitStatus() !== null)) {
    await Bun.sleep(100);
    screen = await tui.captureFullScrollback();
  }
  return screen;
}

// A refused FX_GATEWAY_BASE_URL is named at startup as a warning note, and the TUI still opens. Every gateway
// override points at the fake gateway or at a closed port, so no request leaves the machine.
describe("TUI gateway base URL", () => {
  function tuiEnv(
    home: string,
    gateway: ReturnType<typeof startFakeGateway>,
    base: string | undefined,
  ): Record<string, string | undefined> {
    return {
      HOME: home,
      AI_GATEWAY_API_KEY: "fake-tui-gateway-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_PERMISSION_MODE: "auto",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_GATEWAY_BASE_URL: base,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits",
    };
  }

  async function withHome(run: (home: string, gateway: ReturnType<typeof startFakeGateway>, workspace: string) => Promise<void>) {
    const home = mkdtempSync(join(tmpdir(), "fx-tui-gateway-"));
    const workspace = join(home, "workspace");
    mkdirSync(workspace);
    const gateway = startFakeGateway([]);
    try {
      await run(home, gateway, workspace);
    } finally {
      gateway.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }

  test.skipIf(!tmuxAvailable())("a refused FX_GATEWAY_BASE_URL is named at startup, and the TUI still opens", async () => {
    await withHome(async (home, gateway, workspace) => {
      let tui: TmuxSession | null = null;
      try {
        // The warning hides user info and credential values, and shows the rest of the URL.
        const value = "https://user:tok_test_W0@example.com/v1?q=zig&token=tok_test_W1";
        tui = await TmuxSession.create({ cwd: workspace, env: tuiEnv(home, gateway, value), width: 240, height: 30 });
        await tui.waitForText(
          "FX_GATEWAY_BASE_URL=https://[redacted]@example.com/v1?q=zig&token=[redacted] is ignored: it is not an http:// address",
          20000,
        );
        await tui.waitForComposer(15000);
        expect(await tui.captureFullScrollback()).not.toContain("tok_test_");
      } finally {
        await tui?.kill();
      }
    });
  }, 60000);

  async function expectNoGatewayWarning(base: (gateway: ReturnType<typeof startFakeGateway>) => string | undefined) {
    await withHome(async (home, gateway, workspace) => {
      let tui: TmuxSession | null = null;
      try {
        tui = await TmuxSession.create({ cwd: workspace, env: tuiEnv(home, gateway, base(gateway)), width: 240, height: 30 });
        await tui.waitForComposer(15000);
        expect(await tui.captureFullScrollback()).not.toContain("FX_GATEWAY_BASE_URL=");
      } finally {
        await tui?.kill();
      }
    });
  }

  test.skipIf(!tmuxAvailable())("a loopback FX_GATEWAY_BASE_URL shows no gateway warning at startup", async () => {
    await expectNoGatewayWarning((gateway) => gateway.baseUrl);
  }, 60000);

  test.skipIf(!tmuxAvailable())("an unset FX_GATEWAY_BASE_URL shows no gateway warning at startup", async () => {
    await expectNoGatewayWarning(() => undefined);
  }, 60000);
});

describe("TUI custom connection errors", () => {
  test.skipIf(!tmuxAvailable())("startup with a refused setting names the setting and what to do", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      const models = f.settings.providers.local.model_metadata as Record<string, any>;
      models["local-model"].request = { messages: [] };
      f.save();
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 160, height: 30, remainOnExit: true });
      await tui.waitForComposer(15000);
      await tui.waitForPane(
        (pane) => pane.includes("configuration issue") && pane.includes("ctrl+o to view"),
        15000,
      );
      await tui.sendKeys("C-o");
      await tui.waitForPane(
        (pane) => {
          const flat = pane.replace(/\s+/g, " ");
          return flat.includes("providers is ignored") &&
            flat.includes("other settings still load");
        },
        15000,
      );
      expect(tui.isAlive()).toBe(true);
      // Gateway fallback on startup may send a model catalog warmup to FX_GATEWAY_BASE_URL (which points at the fixture server);
      // ensure the refused custom connection was never sent a chat request.
      expect(f.requests.filter((request) => request.path === "/v1/chat/completions" || request.path === "/unexpected-gateway")).toHaveLength(0);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 30000);

  test.skipIf(!tmuxAvailable())("a request whose header variable is unset names the header, the connection, and the variable", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      f.settings.providers.local.headers = { "X-Org": { env: "FX_PROBE_ORG" } };
      f.save();
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 200, height: 30 });
      await tui.waitForComposer(15000);
      await tui.sendText("hello");
      await tui.sendKeys("Enter");
      await tui.waitForText("the header X-Org of connection local reads FX_PROBE_ORG, which is not set", 20000);
      expect(f.requests).toHaveLength(0);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 40000);

  // Opening a saved session in the TUI checks its connection before the
  // first frame; a changed or removed one stops fx with what to do.
  test.skipIf(!tmuxAvailable()).each([
    ["changed its protocol", (f: ReturnType<typeof fixture>) => { f.settings.providers.local.protocol = "anthropic-messages"; },
      "fx: This session's custom connection changed in ~/.fx/settings.json or its mod after the session was saved: its protocol, base_url, or auth. Change it back, or start a new session."],
    ["was removed", (f: ReturnType<typeof fixture>) => {
      delete (f.settings.providers as Record<string, unknown>).local;
      (f.settings as Record<string, unknown>).provider = "remote";
    }, "fx: This session's custom connection is no longer in ~/.fx/settings.json or an installed mod. Add it back, or start a new session."],
  ] as const)("resume: a session whose connection %s says so before the first frame", async (_name, edit, message) => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      const session = JSON.parse(first.stdout).session_id;
      edit(f);
      f.save();
      tui = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${session}`, cwd: f.workspace, env: f.env, width: 200, height: 20, remainOnExit: true });
      expect(await waitForExit(tui, message)).toContain(message);
      expect(tui.recordedExitStatus()).toBe(1);
      expect(f.requests).toHaveLength(1);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 40000);

  test.skipIf(!tmuxAvailable())("resume: /resume names a session's changed connection", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      f.settings.providers.local.protocol = "anthropic-messages";
      f.save();
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 220, height: 30 });
      await tui.waitForComposer(15000);
      await tui.sendText("/resume");
      // The only saved session is selected, so Enter opens it.
      await tui.sendKeys("Enter");
      await tui.waitForText("This session's custom connection changed in ~/.fx/settings.json or its mod after the session was saved", 15000);
      expect(f.requests).toHaveLength(1);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 50000);

  // The TUI keeps retrying a connection that stays silent, so its retry
  // status, not a final failure, says which setting to raise.
  test.skipIf(!tmuxAvailable())("a first response that never comes names the connection and its setting in the retry status", async () => {
    const f = fixture(() => neverAnswers());
    let tui: TmuxSession | null = null;
    try {
      f.settings.providers.local.timeouts = { first_response_ms: 500 };
      f.save();
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 200, height: 30 });
      await tui.waitForComposer(15000);
      await tui.sendText("hello");
      await tui.sendKeys("Enter");
      await tui.waitForText(/⚠ local did not send a first response within 500 ms; raise timeouts\.first_response_ms · retrying in \d+s \(try \d+\)/, 20000);
      // A narrow row wraps the status and keeps all of it.
      await tui.resizeWindow(60, 30);
      await tui.waitForText(/⚠ local did not send a first response within 500 ms; raise\s*\n\s*timeouts\.first_response_ms · retrying in \d+s \(try \d+\)/, 20000);
      expect(f.requests.length).toBeGreaterThan(0);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("a connection changed during a session says so on the next turn, without offering a retry", async () => {
    const f = fixture();
    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 220, height: 30 });
      await tui.waitForComposer(15000);
      await tui.sendText("first turn");
      await tui.sendKeys("Enter");
      await tui.waitForText("local reply", 15000);
      f.settings.providers.local.protocol = "anthropic-messages";
      f.save();
      await tui.sendText("second turn");
      await tui.sendKeys("Enter");
      const screen = await tui.waitForText("This session's custom connection changed in ~/.fx/settings.json or its mod after the session was saved", 15000);
      expect(screen).not.toContain("press enter to retry");
      expect(f.requests).toHaveLength(1);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 50000);
});

test.skipIf(!tmuxAvailable())("Chat Completions keeps out-of-order duplicate IDs on separate tool rows", async () => {
  let requests = 0;
  const f = fixture(({ model }) => {
    if (++requests > 1) return completion(model, "Both reads finished");
    return new Response(
      chatCompletionsCall(model, 1, { id: "c1", name: "read_file", args: { path: "b.txt" } }, false) +
      chatCompletionsCall(model, 0, { id: "c1", name: "read_file", args: { path: "a.txt" } }, false) +
      chatCompletionsFinishToolCalls(model),
      { headers: { "content-type": "text/event-stream" } },
    );
  });
  let tui: TmuxSession | null = null;
  const trace = join(f.home, "trace.log");
  try {
    writeFileSync(join(f.workspace, "a.txt"), "alpha-marker");
    writeFileSync(join(f.workspace, "b.txt"), "bravo-marker");
    tui = await TmuxSession.create({
      cwd: f.workspace,
      env: { ...f.env, FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "ui_activity,core" },
    });
    await tui.waitForComposer(15000);
    await tui.sendText("Read a.txt and b.txt");
    await tui.waitForReplyAndTurnEnd("Both reads finished", 20000);
    const chats = f.requests.filter(request => request.path === "/v1/chat/completions");
    expect(chats).toHaveLength(2);
    const results = chats[1].body.messages.filter((message: any) => message.role === "tool");
    expect(results).toHaveLength(2);
    expect(results[0].tool_call_id).toBe("fx_call_1");
    expect(results[0].content).toContain("alpha-marker");
    expect(results[1].tool_call_id).toBe("c1");
    expect(results[1].content).toContain("bravo-marker");
    await tui.sendText("/exit");
    expect(await tui.waitForSessionEnd(15000)).toBe(true);
    expect(tui.recordedExitStatus()).toBe(0);
    const log = readFileSync(trace, "utf8");
    expect(log).toContain("lifecycle_reduced");
    expect(log).not.toContain("LifecycleReconciliationCollision");
  } finally {
    await tui?.kill();
    f.close();
  }
}, 60000);

// A custom connection's reply can name another model. The TUI shows the
// notice once per session, under its own topic. The notice is a reply's
// finding, not a settings error, so it is covered here with the other
// custom-connection TUI checks.
describe("TUI custom connection served model", () => {
  const notice = `requested model "local-model", but the server answered with "served-model-AAA"`;

  test.skipIf(!tmuxAvailable())("a reply naming another model shows the notice once, under the served model topic", async () => {
    let calls = 0;
    const f = fixture(() => completion("served-model-AAA", `reply ${++calls}`));
    let tui: TmuxSession | null = null;
    try {
      tui = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 200, height: 40 });
      await tui.waitForComposer(15000);
      await tui.sendText("hello");
      await tui.sendKeys("Enter");
      await tui.waitForReplyAndTurnEnd("reply 1", 20000);
      const first = await tui.captureFullScrollback();
      expect(first.split("\n").find(line => line.includes(notice))).toContain("served model");

      await tui.sendText("again");
      await tui.sendKeys("Enter");
      await tui.waitForReplyAndTurnEnd("reply 2", 20000);
      const second = await tui.captureFullScrollback();
      expect(second.split(notice).length - 1).toBe(1);
      expect(f.requests).toHaveLength(2);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 60000);

  // The session's saved model calls already showed the notice.
  test.skipIf(!tmuxAvailable())("a resumed session does not show the notice again", async () => {
    let calls = 0;
    const f = fixture(() => completion("served-model-AAA", `reply ${++calls}`));
    let tui: TmuxSession | null = null;
    try {
      const first = await runFx(["ask", "--json", "first turn"], { cwd: f.workspace, env: f.env, timeoutMs: 15000 });
      if (first.code !== 0) throw new Error(first.stdout + first.stderr);
      expect(first.stderr.split(notice).length - 1).toBe(1);
      const session = JSON.parse(first.stdout).session_id;
      tui = await TmuxSession.create({ cmd: `${shellQuote(FX_BIN)} --resume ${session}`, cwd: f.workspace, env: f.env, width: 200, height: 40 });
      await tui.waitForComposer(15000);
      await tui.sendText("again");
      await tui.sendKeys("Enter");
      await tui.waitForReplyAndTurnEnd("reply 2", 20000);
      expect(await tui.captureFullScrollback()).not.toContain(notice);
      expect(f.requests).toHaveLength(2);
    } finally {
      await tui?.kill();
      f.close();
    }
  }, 60000);
});
