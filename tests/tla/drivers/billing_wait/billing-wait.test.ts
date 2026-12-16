// Runs the built fx along tests/tla/billing_wait/BillingWait.tla.
//
// A plan limit that resets by itself (a Codex usage limit): the request is
// refused once, fx waits with its picker open, and at the reset it sends
// again on its own. fx runs in tmux against a local Codex fake.
//
// Out of credits on AI Gateway: several fx windows of one person wait on one
// API key and one window on another key, against one local gateway fake. A
// request that works in one window sends every other wait of its key again
// (Reply, SignalSeen), and "Retry all affected (N)" does it on purpose
// (PersonRetryAll).
//
// The driver reads fx's panes and the fakes' requests and checks each against
// the rule the model states for it: BoundedRate (one request before the
// reset, never a retry loop), Heals (nobody answers, and the request goes out
// again), SameAccount (each try sends the wait's own login or key),
// NoCancelledResend (Esc ends the wait, and nothing sends it again),
// OnlyMatching (a signal moves only the waits of its own key),
// OncePerSignal (one signal sends a wait again once), and ParentToldOnce (a
// subagent's wait that fx sends again by itself tells main once). The model
// has no trace spec, so the rules are asserted here by name rather than
// replayed through TLC.
//
//   bun test ./tests/tla/drivers/billing_wait/billing-wait.test.ts
//   FX_TLA_BIN=<binary>   drives another build (a build before the plan
//                         limit fails every rule here)
import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, mkdirSync, readFileSync, readdirSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTeardown } from "../../../evals/eval-helpers";
import { binary, targetHelpers, worktree } from "../lib/context";

const TIMEOUT = 60_000;
const MODEL = "gpt-5.6-sol";

type Helpers = Awaited<ReturnType<typeof targetHelpers>>;
type Seen = { body: string; authorization: string | null };

/** A ChatGPT access token for `accountId`, in the shape fx reads. */
function accessToken(accountId: string, signature: string): string {
  const payload = Buffer.from(JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: accountId } })).toString("base64url");
  return `header.${payload}.${signature}`;
}

function usageLimit(resetsInSeconds: number | null): Response {
  const error: Record<string, unknown> = { type: "usage_limit_reached", message: "The usage limit has been reached", plan_type: "plus" };
  if (resetsInSeconds !== null) error.resets_in_seconds = resetsInSeconds;
  return Response.json({ error }, { status: 429 });
}

function reply(text: string): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "response.output_text.delta", delta: text })}\n\n` +
      `data: ${JSON.stringify({ type: "response.completed", response: { status: "completed", usage: { input_tokens: 4, output_tokens: 2 } } })}\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

/** A Codex reply that calls `name` with `input`. */
function toolCall(callId: string, name: string, input: object): Response {
  return new Response(
    `data: ${JSON.stringify({ type: "response.output_item.added", output_index: 0, item: { type: "function_call", call_id: callId, name } })}\n\n` +
      `data: ${JSON.stringify({ type: "response.function_call_arguments.done", output_index: 0, arguments: JSON.stringify(input) })}\n\n` +
      `data: ${JSON.stringify({ type: "response.completed", response: { status: "completed", usage: { input_tokens: 5, output_tokens: 2 } } })}\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

/** Waits until `holds`, for at most TIMEOUT. */
async function until(holds: () => boolean, what: string): Promise<void> {
  const started = Date.now();
  while (!holds()) {
    if (Date.now() - started >= TIMEOUT) throw new Error(`timed out waiting for ${what}`);
    await Bun.sleep(25);
  }
}

/** Runs the check a rule stands for, so a failure starts with the rule's name. */
function rule(name: string, check: () => void): void {
  try {
    check();
  } catch (err) {
    throw new Error(`${name}: ${(err as Error).message}`, { cause: err });
  }
}

const joined = (pane: string) => pane.replace(/\s+/g, " ");

/** One fx under tmux on a Codex login, against a local Codex fake whose
 * replies `respond` decides. */
class Window {
  home = "";
  workspace = "";
  seen: Seen[] = [];
  session: Awaited<ReturnType<Helpers["TmuxSession"]["create"]>> | null = null;
  server: ReturnType<typeof Bun.serve> | null = null;
  gateway: ReturnType<Helpers["startDynamicFakeGateway"]> | null = null;
  readonly token = accessToken("acct_billing_wait", "own");

  constructor(
    readonly helpers: Helpers,
    readonly respond: (body: string, calls: number) => Response,
    readonly pollMs: number,
    readonly env: Record<string, string> = {},
  ) {}

  async start() {
    const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
    const self = this;
    this.server = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        if (path === "/chatgpt/models") {
          return Response.json({ models: [{ slug: MODEL, visibility: "list", supported_in_api: true, supported_reasoning_levels: [{ effort: "high" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 }] });
        }
        if (path === "/chatgpt/token") return Response.json({ access_token: self.token, refresh_token: "refresh", expires_in: 3600 });
        const body = await request.text();
        if (body.includes(self.helpers.TITLE_GENERATION_MARKER)) return self.helpers.fakeResponsesTitleDefault();
        self.seen.push({ body, authorization: request.headers.get("authorization") });
        return self.respond(body, self.seen.length);
      },
    });
    const base = `http://127.0.0.1:${this.server.port}`;
    this.gateway = this.helpers.startDynamicFakeGateway(() => new Response("unused", { status: 500 }));
    this.home = evals.createIsolatedTestHome();
    this.workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-billing-ws-")));
    const fxDir = join(this.home, ".fx");
    mkdirSync(fxDir, { recursive: true, mode: 0o700 });
    writeFileSync(join(fxDir, "chatgpt-auth.json"), JSON.stringify({
      version: 1, access_token: this.token, refresh_token: "refresh", expires_at_ms: Date.now() + 3_600_000, account_id: "acct_billing_wait",
    }) + "\n", { mode: 0o600 });
    writeFileSync(join(fxDir, "settings.json"), JSON.stringify({ provider: "codex", models: { codex: MODEL } }) + "\n", { mode: 0o600 });
    this.session = await this.helpers.TmuxSession.create({
      cmd: binary,
      cwd: this.workspace,
      env: {
        HOME: this.home,
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        FX_MODEL: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: this.gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
        FX_TEST_CHATGPT_ISSUER_URL: base,
        FX_TEST_CHATGPT_TOKEN_URL: `${base}/chatgpt/token`,
        FX_TEST_CHATGPT_REVOKE_URL: `${base}/oauth/revoke`,
        FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/chatgpt/models`,
        FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/chatgpt/responses`,
        FX_TEST_BILLING_POLL_MS: String(this.pollMs),
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_SOUND: "0",
        ...this.env,
      },
      width: 120,
      height: 40,
    });
    await this.session.waitForComposer(30_000);
  }

  async stop(bodyFailed = false) {
    const { session, server, gateway, home, workspace } = this;
    await runTeardown(
      [
        ["session.kill", () => session?.kill()],
        ["server.stop", () => server?.stop(true)],
        ["gateway.stop", () => gateway?.stop()],
        [
          "cleanupIsolatedTestHome",
          async () => {
            if (!home) return;
            const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
            evals.cleanupIsolatedTestHome(home);
          },
        ],
        ["rmSync(workspace)", () => { if (workspace) rmSync(workspace, { recursive: true, force: true }); }],
      ],
      bodyFailed,
    );
  }

  async pane(predicate: (pane: string) => boolean, what: string): Promise<string> {
    try {
      return await this.session!.waitForPane(predicate, TIMEOUT);
    } catch (err) {
      console.log(`\n===== ${what} =====\n${await this.session?.capturePane().catch(() => "")}\n===== end =====\n`);
      throw new Error(`${what}: ${(err as Error).message}`, { cause: err });
    }
  }

  prompts(marker: string): Seen[] {
    return this.seen.filter((request) => request.body.includes(marker));
  }
}

test("BillingWait: a plan limit with a reset waits with its picker open, then sends again by itself on the same login", async () => {
  const helpers = await targetHelpers();
  const window = new Window(helpers, (_body, calls) => (calls === 1 ? usageLimit(3) : reply("BW_HEALED")), 2_000);
  try {
    await window.start();
    await window.session!.sendText("BW_TASK fix the failing test");
    await window.pane((pane) => joined(pane).includes(`Usage limit reached for ${MODEL} · resets in under a minute. fx continues by itself then.`), "the plan limit's picker names its reset");
    rule("BoundedRate: one request before the reset, no retry loop", () => expect(window.prompts("BW_TASK")).toHaveLength(1));
    await window.pane((pane) => pane.includes("BW_HEALED"), "Heals: the request goes out again at the reset, with no answer");
    rule("Heals: the reset sent the request once more", () => expect(window.prompts("BW_TASK")).toHaveLength(2));
    rule("SameAccount: the try sent the wait's own login", () => {
      for (const request of window.prompts("BW_TASK")) expect(request.authorization).toBe(`Bearer ${window.token}`);
    });
  } catch (err) {
    await window.stop(true);
    throw err;
  }
  await window.stop();
}, TIMEOUT * 2);

test("BillingWait: a plan limit with no reset tries again by itself on the poll", async () => {
  const helpers = await targetHelpers();
  const window = new Window(helpers, (_body, calls) => (calls === 1 ? usageLimit(null) : reply("BW_POLLED")), 2_000);
  try {
    await window.start();
    await window.session!.sendText("BW_POLL_TASK fix the failing test");
    await window.pane((pane) => joined(pane).includes(`Usage limit reached for ${MODEL}. fx tries again by itself in under a minute.`), "the plan limit's picker says when fx tries again");
    rule("BoundedRate: one request before the poll", () => expect(window.prompts("BW_POLL_TASK")).toHaveLength(1));
    await window.pane((pane) => pane.includes("BW_POLLED"), "Heals: the poll sends the request again, with no answer");
    rule("Heals: the poll sent the request once more", () => expect(window.prompts("BW_POLL_TASK")).toHaveLength(2));
  } catch (err) {
    await window.stop(true);
    throw err;
  }
  await window.stop();
}, TIMEOUT * 2);

test("BillingWait: Esc ends a plan limit's wait, and its reset sends nothing", async () => {
  const helpers = await targetHelpers();
  const window = new Window(helpers, (body) => (body.includes("BW_NEXT") ? reply("BW_NEXT_DONE") : usageLimit(2)), 1_000);
  try {
    await window.start();
    await window.session!.sendText("BW_CANCELLED fix the failing test");
    await window.pane((pane) => joined(pane).includes("fx continues by itself then"), "the plan limit's picker shows");
    await window.session!.sendKeys("Escape");
    await window.session!.waitForComposer(TIMEOUT);
    // A later prompt goes out and ends after the reset passed; the cancelled
    // request never went out again.
    await window.session!.sendText("BW_NEXT one more");
    await window.pane((pane) => pane.includes("BW_NEXT_DONE"), "the next prompt runs");
    rule("NoCancelledResend: the cancelled request went out once", () => {
      expect(window.seen.filter((request) => request.body.includes("BW_CANCELLED") && !request.body.includes("BW_NEXT"))).toHaveLength(1);
    });
  } catch (err) {
    await window.stop(true);
    throw err;
  }
  await window.stop();
}, TIMEOUT * 2);

const KEY = "bw-gateway-key";
const OTHER_KEY = "bw-other-gateway-key";
const creditsQuestion = "Out of credits. What should fx do?";

/** AI Gateway's refusal of a request on an account out of credits. */
function creditsRefusal(): Response {
  return Response.json({ error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." } }, { status: 402 });
}

/** fx windows of one person on AI Gateway with an API key: one home, so one
 * billing signal per key, and one gateway fake whose account has no credits
 * until `funded`. Then it answers each task with its marker and `_DONE`. */
class GatewayWindows {
  home = "";
  workspace = "";
  funded = false;
  /** Markers whose requests the account refuses even while funded, as for a
   * model it may not use. */
  refused: string[] = [];
  windows: Array<Awaited<ReturnType<Helpers["TmuxSession"]["create"]>>> = [];
  gateway: ReturnType<Helpers["startDynamicFakeGateway"]> | null = null;

  constructor(readonly helpers: Helpers, readonly markers: string[]) {}

  async start() {
    const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
    this.gateway = this.helpers.startDynamicFakeGateway((body: string) => {
      if (!this.funded || this.refused.some((word) => body.includes(word))) return creditsRefusal();
      // The newest prompt's marker: a later prompt's body holds the earlier ones.
      let marker = "BW";
      let at = -1;
      for (const word of this.markers) {
        const found = body.lastIndexOf(word);
        if (found > at) [marker, at] = [word, found];
      }
      return this.helpers.fakeGatewaySse([
        { type: "text-delta", id: "done", delta: `${marker}_DONE` },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]);
    }, { models: [{ id: this.helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    this.home = evals.createIsolatedTestHome();
    this.workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-billing-ws-")));
  }

  async open(key: string) {
    const gateway = this.gateway!;
    const window = await this.helpers.TmuxSession.create({
      cmd: binary,
      cwd: this.workspace,
      env: {
        HOME: this.home,
        AI_GATEWAY_API_KEY: key,
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: this.helpers.FAKE_GATEWAY_MODEL,
        // No poll comes during a run: only signals send a wait again.
        FX_TEST_BILLING_POLL_MS: "600000",
        FX_AUTO_UPGRADE: "0",
        FX_NO_OPEN_BROWSER: "1",
        FX_SOUND: "0",
      },
      width: 120,
      height: 40,
    });
    this.windows.push(window);
    await window.waitForComposer(30_000);
    return window;
  }

  async stop(bodyFailed = false) {
    const { windows, gateway, home, workspace } = this;
    await runTeardown(
      [
        ...windows.map((window, index) => [`window ${index}.kill`, () => window.kill()] as [string, () => unknown]),
        ["gateway.stop", () => gateway?.stop()],
        [
          "cleanupIsolatedTestHome",
          async () => {
            if (!home) return;
            const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
            evals.cleanupIsolatedTestHome(home);
          },
        ],
        ["rmSync(workspace)", () => { if (workspace) rmSync(workspace, { recursive: true, force: true }); }],
      ],
      bodyFailed,
    );
  }

  async pane(window: GatewayWindows["windows"][number], predicate: (pane: string) => boolean, what: string): Promise<string> {
    try {
      return await window.waitForPane(predicate, TIMEOUT);
    } catch (err) {
      console.log(`\n===== ${what} =====\n${await window.capturePane().catch(() => "")}\n===== end =====\n`);
      throw new Error(`${what}: ${(err as Error).message}`, { cause: err });
    }
  }

  /** The signal counts of the keys that ever raised one (`generation` under
   * `~/.fx/billing/<key>/`). */
  signals(): number[] {
    const root = join(this.home, ".fx", "billing");
    if (!existsSync(root)) return [];
    return readdirSync(root)
      .map((key) => join(root, key, "generation"))
      .filter((path) => existsSync(path))
      .map((path) => Number(readFileSync(path, "utf8").trim()));
  }

  /** The completion requests that carried `marker`, with their keys. */
  prompts(marker: string): Array<{ body: string; authorization: string | null }> {
    return this.gateway!.requests
      .filter((request: { body: string }) => request.body.includes(marker))
      .map((request: { body: string; headers: Headers }) => ({ body: request.body, authorization: request.headers.get("authorization") }));
  }
}

test("BillingWait: a request that works sends each other wait on its key again once, and no wait on another key or a cancelled one", async () => {
  const helpers = await targetHelpers();
  const bench = new GatewayWindows(helpers, ["BW_SIG_A", "BW_SIG_B", "BW_SIG_C", "BW_SIG_D"]);
  try {
    await bench.start();
    const [a, b, c, d] = await Promise.all([bench.open(KEY), bench.open(KEY), bench.open(OTHER_KEY), bench.open(KEY)]);
    await b.sendText("BW_SIG_B fix the failing test");
    await bench.pane(b, (pane) => pane.includes(creditsQuestion), "window B waits for credits");
    await c.sendText("BW_SIG_C fix the failing test");
    await bench.pane(c, (pane) => pane.includes(creditsQuestion), "window C, on another key, waits for credits");
    await d.sendText("BW_SIG_D fix the failing test");
    await bench.pane(d, (pane) => pane.includes(creditsQuestion), "window D waits for credits");
    await d.sendKeys("Escape");
    await d.waitForComposer(TIMEOUT);
    await a.sendText("BW_SIG_A fix the failing test");
    const asked = await bench.pane(a, (pane) => pane.includes("Retry all affected (2)"),
      "OnlyMatching, NoCancelledResend: window A counts the live waits of its key only, its own and B's");
    bench.funded = true;
    const digit = /(\d)\)\s+I added credits, retry/.exec(asked)?.[1];
    expect(digit).toBeDefined();
    await a.sendKeys(digit!);
    await bench.pane(a, (pane) => pane.includes("BW_SIG_A_DONE"), "window A's own retry works");
    await bench.pane(b, (pane) => pane.includes("BW_SIG_B_DONE") && joined(pane).includes("Credits work again · fx sent the request again"),
      "SignalSeen: window B sends again by itself and says why");
    rule("OncePerSignal: B's request went out twice, the refusal and one try", () => expect(bench.prompts("BW_SIG_B")).toHaveLength(2));
    const paneC = await c.capturePane();
    rule("OnlyMatching: C, on another key, still waits with nothing sent again", () => {
      expect(paneC).toContain(creditsQuestion);
      expect(bench.prompts("BW_SIG_C")).toHaveLength(1);
    });
    rule("NoCancelledResend: D's cancelled request went out once", () => expect(bench.prompts("BW_SIG_D")).toHaveLength(1));
    rule("SameAccount: each try sent its own window's key", () => {
      for (const marker of ["BW_SIG_A", "BW_SIG_B", "BW_SIG_D"]) {
        for (const request of bench.prompts(marker)) expect(request.authorization).toBe(`Bearer ${KEY}`);
      }
      for (const request of bench.prompts("BW_SIG_C")) expect(request.authorization).toBe(`Bearer ${OTHER_KEY}`);
    });
  } catch (err) {
    await bench.stop(true);
    throw err;
  }
  await bench.stop();
}, TIMEOUT * 3);

test("BillingWait: Retry all affected (2) sends each wait on its key again once, in every fx window", async () => {
  const helpers = await targetHelpers();
  const bench = new GatewayWindows(helpers, ["BW_ALL_A", "BW_ALL_B"]);
  try {
    await bench.start();
    const [a, b] = await Promise.all([bench.open(KEY), bench.open(KEY)]);
    await b.sendText("BW_ALL_B fix the failing test");
    await bench.pane(b, (pane) => pane.includes(creditsQuestion), "window B waits for credits");
    await a.sendText("BW_ALL_A fix the failing test");
    const asked = await bench.pane(a, (pane) => pane.includes("Retry all affected (2)"), "window A offers Retry all affected (2)");
    bench.funded = true;
    const digit = /(\d)\)\s+Retry all affected \(2\)/.exec(asked)?.[1];
    expect(digit).toBeDefined();
    await a.sendKeys(digit!);
    await bench.pane(a, (pane) => pane.includes("BW_ALL_A_DONE"), "PersonRetryAll: window A's request goes out again");
    await bench.pane(b, (pane) => pane.includes("BW_ALL_B_DONE"), "PersonRetryAll: window B's request goes out again");
    rule("OncePerSignal: each request went out twice, the refusal and one try", () => {
      expect(bench.prompts("BW_ALL_A")).toHaveLength(2);
      expect(bench.prompts("BW_ALL_B")).toHaveLength(2);
    });
  } catch (err) {
    await bench.stop(true);
    throw err;
  }
  await bench.stop();
}, TIMEOUT * 3);

test("BillingWait: a subagent's plan limit that stays tells main once, however often fx sends it again by itself", async () => {
  const helpers = await targetHelpers();
  let childCalls = 0;
  let notes = 0;
  const window = new Window(helpers, (body) => {
    if (!body.includes("BW_TOLD_MAIN")) {
      childCalls += 1;
      return usageLimit(1);
    }
    if (!body.includes('"bw_main_call"')) {
      return toolCall("bw_main_call", "subagent", { request: { action: "message", agent: "payer", message: "BW_TOLD_CHILD fix the failing test" } });
    }
    if (body.includes("my last request failed and waits for the user")) notes += 1;
    return reply("BW_TOLD_MAIN_REPLY");
  }, 1_000, { FX_PERMISSION_MODE: "full-access" });
  try {
    await window.start();
    await window.session!.sendText("BW_TOLD_MAIN fix the failing test");
    await window.pane((pane) => joined(pane).includes(`Usage limit reached for ${MODEL}`), "the subagent's plan limit picker shows");
    await until(() => childCalls >= 4, "three resends of the subagent's request at its resets, each refused");
    rule("ParentToldOnce: main heard of the subagent's wait once", () => expect(notes).toBe(1));
  } catch (err) {
    await window.stop(true);
    throw err;
  }
  await window.stop();
}, TIMEOUT * 2);

test("BillingWait: a wait whose signal's try is refused again takes no signal from the requests that work after it", async () => {
  const helpers = await targetHelpers();
  const bench = new GatewayWindows(helpers, ["BW_GUARD_A1", "BW_GUARD_A2", "BW_GUARD_B"]);
  bench.funded = true;
  bench.refused = ["BW_GUARD_B"];
  try {
    await bench.start();
    const [a, b] = await Promise.all([bench.open(KEY), bench.open(KEY)]);
    await b.sendText("BW_GUARD_B fix the failing test");
    await bench.pane(b, (pane) => pane.includes(creditsQuestion), "window B waits for credits");
    // A request on the key works: B's wait sends again once, and is refused again.
    await a.sendText("BW_GUARD_A1 fix the failing test");
    await a.waitForReplyAndTurnEnd("BW_GUARD_A1_DONE", TIMEOUT);
    await until(() => bench.prompts("BW_GUARD_B").length === 2, "window B's signal's try");
    await bench.pane(b, (pane) => pane.includes(creditsQuestion), "window B waits again");
    // Another request on the key works; B's wait takes no signal from it.
    await a.sendText("BW_GUARD_A2 fix the failing test");
    await a.waitForReplyAndTurnEnd("BW_GUARD_A2_DONE", TIMEOUT);
    rule("SignalTriesBounded: the second request raised no signal for B, and B sent nothing more", () => {
      expect(bench.signals()).toEqual([1]);
      expect(bench.prompts("BW_GUARD_B")).toHaveLength(2);
    });
  } catch (err) {
    await bench.stop(true);
    throw err;
  }
  await bench.stop();
}, TIMEOUT * 3);
