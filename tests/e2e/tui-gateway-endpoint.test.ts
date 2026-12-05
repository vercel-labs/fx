// A saved gateway endpoint in the terminal UI: fx reads `gateway_endpoint`
// and its key file from a temp HOME and talks only to a fake gateway on
// loopback, which answers 401 to any key but the one it accepts now. The
// egress test gate (`FX_TEST_EGRESS_ALLOW`, in src/core/shared/net_connect.zig)
// refuses and logs every connection to anywhere else.

import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN } from "../evals/eval-helpers";
import { fakeGatewayFinalText, shellQuote, TmuxSession, tmuxAvailable } from "./tmux-helpers";

const TIMEOUT = 60_000;
const MODEL = "openai/gpt-5.5";
const KEY_FILE = "local-gateway.key";
const FIRST_KEY = "vck_tui_endpoint_first";
const ROTATED_KEY = "vck_tui_endpoint_rotated";

/** A fake gateway that takes only the key it accepts now. */
class RotatingGateway {
  accepted = FIRST_KEY;
  answer = "FIRST_ANSWER_FROM_ENDPOINT";
  readonly chatAuth: string[] = [];
  readonly paths: string[] = [];
  private server: ReturnType<typeof Bun.serve>;

  constructor() {
    this.server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 0,
      fetch: async (req) => {
        const url = new URL(req.url);
        await req.text();
        this.paths.push(`${req.method} ${url.pathname}`);
        const auth = req.headers.get("authorization") ?? "";
        if (url.pathname === "/v4/ai/language-model") this.chatAuth.push(auth);
        if (auth !== `Bearer ${this.accepted}`) {
          return Response.json({ error: { message: "this key was rotated", type: "authentication_error" } }, { status: 401 });
        }
        if (url.pathname === "/coding-agent/v1/models") {
          return Response.json({ data: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        }
        if (url.pathname === "/coding-agent/v1/credits") return Response.json({ balance: "5.00", token_pass: null });
        if (url.pathname === "/v4/ai/language-model") return fakeGatewayFinalText(this.answer);
        return new Response("not found", { status: 404 });
      },
    });
  }

  get address(): string {
    return `127.0.0.1:${this.server.port}`;
  }

  stop(): void {
    this.server.stop(true);
  }
}

type Fixture = { home: string; egressLog: string; stop: () => void };
const fixtures: Fixture[] = [];
const sessions: TmuxSession[] = [];

afterEach(async () => {
  for (const session of sessions.splice(0)) await session.kill();
  for (const fixture of fixtures.splice(0)) {
    fixture.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
});

function profile(address: string, stop: () => void): Fixture {
  const home = createIsolatedTestHome();
  const fixture: Fixture = { home, egressLog: join(home, "egress.log"), stop };
  fixtures.push(fixture);
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      credential_source: "gateway_endpoint",
      gateway_endpoint: { base_url: `http://${address}`, key_file: KEY_FILE },
      models: { gateway: MODEL },
    }) + "\n",
    { mode: 0o600 },
  );
  writeKey(fixture, FIRST_KEY);
  return fixture;
}

function writeKey(fixture: Fixture, key: string) {
  const path = join(fixture.home, ".fx", KEY_FILE);
  writeFileSync(path, `${key}\n`, { mode: 0o600 });
  chmodSync(path, 0o600);
}

async function startTui(fixture: Fixture, allow: string): Promise<TmuxSession> {
  const session = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    cwd: fixture.home,
    env: {
      HOME: fixture.home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: undefined,
      FX_GATEWAY_CHAT_URL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_TEST_EGRESS_ALLOW: allow,
      FX_TEST_EGRESS_LOG: fixture.egressLog,
    },
  });
  sessions.push(session);
  await session.waitForComposer();
  return session;
}

function egress(fixture: Fixture): string[] {
  if (!existsSync(fixture.egressLog)) return [];
  return readFileSync(fixture.egressLog, "utf8").split("\n").filter((line) => line.length > 0);
}

describe.skipIf(!tmuxAvailable())("gateway endpoint in the TUI", () => {
  test("after the endpoint's key file rotates and the old key gets 401, the turn is sent once more with the new key", async () => {
    const gateway = new RotatingGateway();
    const fixture = profile(gateway.address, () => gateway.stop());
    const tui = await startTui(fixture, gateway.address);

    await tui.sendText("first question");
    await tui.waitForReplyAndTurnEnd("FIRST_ANSWER_FROM_ENDPOINT", 20_000);

    // The program that serves the endpoint rotates its key while fx runs.
    writeKey(fixture, ROTATED_KEY);
    gateway.accepted = ROTATED_KEY;
    gateway.answer = "SECOND_ANSWER_WITH_ROTATED_KEY";
    const before = gateway.chatAuth.length;
    await tui.sendText("second question");
    await tui.waitForReplyAndTurnEnd("SECOND_ANSWER_WITH_ROTATED_KEY", 20_000);

    const after = gateway.chatAuth.slice(before);
    // One refused send with the old key, then the new key; never anything else.
    expect(after[0]).toBe(`Bearer ${FIRST_KEY}`);
    expect(after.slice(1).length).toBeGreaterThan(0);
    expect(after.slice(1).every((auth) => auth === `Bearer ${ROTATED_KEY}`)).toBe(true);
    expect(egress(fixture).filter((line) => line !== `connect ${gateway.address}`)).toEqual([]);
  }, TIMEOUT);

  test("an endpoint that is not running is named by its address while the turn waits", async () => {
    // A port nothing listens on, as when the program that serves the endpoint is closed.
    const probe = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch: () => new Response("") });
    const address = `127.0.0.1:${probe.port}`;
    probe.stop(true);
    const fixture = profile(address, () => {});
    const tui = await startTui(fixture, address);

    await tui.sendText("hello");
    const pane = await tui.waitForText(`Gateway endpoint http://${address} is not answering`, 20_000);
    expect(pane).not.toContain("Offline");
    // Esc ends the wait, as for any request that waits to retry.
    await tui.sendKeys("Escape");
    await tui.sendKeys("Escape");
    await tui.waitForComposer();
    expect(egress(fixture).filter((line) => line !== `connect ${address}`)).toEqual([]);
  }, TIMEOUT);
});
