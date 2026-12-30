// Runs the built fx along tests/tla/subagent/ViewWaits.tla for the paths a
// person drives from the view: a hidden kind-E wait lent as a card and
// answered, kind B's model switch (the picker that stands where the card
// would), a stop while the card is lent, the alternate screen over the card,
// and an instance's child.
//
// fx runs in tmux against a local gateway with its trace on. The driver reads
// fx's pane, its trace and the gateway's requests, and checks each against the
// rule the model states for it: ShownWhenFree (the card is the tree's oldest
// live item while the view is free), OneAtATime (the sign-in a card's Sign in
// or a subagent's expired login opens is the view's own prompt, so no card is
// lent while it shows), CardYieldsToPicker (no card from the answer that asks
// for a picker until that picker closes, for its child or another), ActionReachesOwner and ModelChosen (the choice
// reaches the child and its request continues on the model it took),
// NoStaleShown (a stop never lends the card again), HeldUnderAltScreen, and
// InstanceScope. A step the model does not allow fails with the rule's name.
// The model has no trace spec, so the rules are asserted here by name rather
// than replayed through TLC.
//
//   bun test ./tests/tla/drivers/subagent/view-waits.test.ts
//   FX_TLA_BIN=<binary>   drives another build (the fail-before run points it at a
//                         scratch copy of b205b3bfd4)
import { expect, test } from "bun:test";
import { existsSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs";
import { waitForCondition } from "../../../e2e/fixtures/shared-helpers";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { runTeardown } from "../../../evals/eval-helpers";
import { binary, targetHelpers, worktree } from "../lib/context";

const TIMEOUT = 120_000;
const SECOND_MODEL = "openai/gpt-5-mini";
const CARD_LENT = "event=wait_card_lent";
const CARD_ANSWERED = "event=wait_card_answered";
/// The trace file in the isolated home; its writes are the signal `watch` waits on.
const TRACE_FILE_NAME = "fx-trace.log";
/// The scopes the driver reads: `host` carries the card's lend and answer,
/// `subagent` and `mailbox` the child's turns. `fx` filters the trace by this,
/// so every scope the driver watches must be named here.
const TRACE_SCOPES = "host,subagent,worker,mailbox,input";

type Helpers = Awaited<ReturnType<typeof targetHelpers>>;
type Session = Awaited<ReturnType<Helpers["TmuxSession"]["create"]>>;
type Gateway = ReturnType<Helpers["startDynamicFakeGateway"]>;
type Obs = { event: string; line: string };
/** One request the gateway answered, as fx sent it. `role` is the subagent
 * the request is for, from fx's own system message, and null for main's. */
type Seen = { body: string; model: string; role: string | null; users: string[] };

function sse(helpers: Helpers, events: object[]): Response {
  return helpers.fakeGatewaySse(events);
}

function text(helpers: Helpers, id: string, delta: string): Response {
  return sse(helpers, [
    { type: "text-delta", id, delta },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

function spawnTool(helpers: Helpers, id: string, agent: string, message: string): Response {
  return sse(helpers, [
    { type: "tool-call", toolCallId: id, toolName: "subagent", input: { request: { action: "message", agent, message } } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

function refused(): Response {
  return new Response(JSON.stringify({
    error: {
      type: "invalid_request_error",
      message: "Gateway-executed tool(s) are not available for this team: gateway.exa_search.",
    },
  }), { status: 400, headers: { "content-type": "application/json" } });
}

function outOfCredits(): Response {
  return new Response(JSON.stringify({
    error: { code: "credit_card_required", message: "Buy credits to use AI Gateway." },
  }), { status: 402, headers: { "content-type": "application/json" } });
}

/** The subagent a request is for, from fx's own system message. The body is
 * JSON, so the name's quotes are escaped. */
function roleOf(body: string): string | null {
  const match = /You are the subagent \\?"([^"\\]+)\\?"/.exec(body);
  return match ? match[1]! : null;
}

/** A request's user messages, in order. */
function usersOf(body: string): string[] {
  const parsed = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (parsed.prompt ?? [])
    .filter((message) => message.role === "user")
    .map((message) => {
      if (typeof message.content === "string") return message.content;
      if (!Array.isArray(message.content)) return "";
      return message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
    });
}

/** Whether a request is one of main's own, by the marker in its user text. */
function isMain(body: string): boolean {
  return roleOf(body) === null && usersOf(body).some((text) => text.includes("VW_MAIN"));
}

/** Every request the gateway answered, with its model from the header fx
 * sends (`ai-language-model-id`) and the subagent it is for. The body holds
 * only `prompt`, so the model is never read from it. */
function seenRequests(gateway: Gateway): Seen[] {
  return (gateway.requests ?? []).map((entry) => ({
    body: entry.body,
    model: entry.headers.get("ai-language-model-id") ?? "",
    role: roleOf(entry.body),
    users: usersOf(entry.body),
  }));
}

function cardDigit(pane: string, label: string): string {
  const row = pane.split("\n").find((line) => line.includes(label));
  const digit = row ? /([1-9])/.exec(row) : null;
  if (!digit) throw new Error(`no choice "${label}" in:\n${pane}`);
  return digit[1]!;
}

function unauthorized(): Response {
  return new Response(JSON.stringify({ error: { type: "authentication_error", message: "token expired" } }), {
    status: 401,
    headers: { "content-type": "application/json" },
  });
}

/** A Vercel sign-in for the view: the fx login it starts from, and a sign-in
 * server whose device sign-in stays pending, so its code stays on screen. */
async function signInSetup() {
  const fakes = await import(join(worktree, "tests", "e2e", "fx-login-fakes.ts"));
  const issuer = fakes.startFakeIssuer({ pendingDeviceSignIn: true, refresh: () => Response.json({ error: "invalid_grant" }, { status: 400 }) });
  return {
    issuer,
    extra: {
      setupHome: (home: string) => fakes.writeFxLogin(home, issuer.issuerUrl, "seeded-token"),
      env: { AI_GATEWAY_API_KEY: undefined, FX_DISABLE_KEYCHAIN: "1", FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl },
    },
  };
}

/** The title of the wait card a refused request draws. */
const REFUSED_CARD_TITLE = "The provider rejected this request. What should fx do?";

/** A card drawn for `name` with the refused reason. */
const cardShows = (pane: string, name: string) =>
  pane.includes(REFUSED_CARD_TITLE) && pane.includes(`Open ${name}'s screen`);

/** The refused card for `name`, as a pattern for `matches`. */
const refusedCard = (name: string) => new RegExp(`The provider rejected this request\\. What should fx do\\?[\\s\\S]*Open ${name}'s screen`);

/** Runs the check a rule stands for, so a failure starts with the rule's name
 * (`tests/tla/subagent/ViewWaits.tla`). The check itself is unchanged. */
function rule(name: string, check: () => void): void {
  try {
    check();
  } catch (err) {
    throw new Error(`${name}: ${(err as Error).message}`, { cause: err });
  }
}

/** One fx under tmux with its own profile, workspace, gateway and trace. */
class View {
  home = "";
  workspace = "";
  tracePath = "";
  session: Session | null = null;
  gateway: Gateway | null = null;
  mark = 0;

  constructor(
    readonly helpers: Helpers,
    readonly respond: (body: string) => Response | Promise<Response>,
    readonly instances = 1,
    readonly extra: { env?: Record<string, string | undefined>; setupHome?: (home: string) => void } = {},
  ) {}

  async start() {
    const helpers = this.helpers;
    const evals = await import(join(worktree, "tests", "evals", "eval-helpers.ts"));
    try {
      // fx's own profile, as the E2E helpers and the agents_menu driver make it.
      this.home = evals.createIsolatedTestHome();
      this.workspace = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-view-ws-")));
      this.tracePath = join(this.home, TRACE_FILE_NAME);
      this.extra.setupHome?.(this.home);
      // The catalog the picker lists: main's model first, the payer's second.
      this.gateway = helpers.startDynamicFakeGateway((body: string) => this.respond(body), {
        models: [
          { id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
          { id: SECOND_MODEL, type: "language", tags: ["tool-use"] },
        ],
      });
      this.session = await helpers.TmuxSession.create({
        cmd: binary,
        cwd: this.workspace,
        env: {
          HOME: this.home,
          AI_GATEWAY_API_KEY: "fake-view-waits-key",
          VERCEL_OIDC_TOKEN: undefined,
          FX_GATEWAY_BASE_URL: this.gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
          FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
          FX_PERMISSION_MODE: "auto",
          FX_AUTO_UPGRADE: "0",
          FX_SOUND: "0",
          FX_TRACE_LOG: this.tracePath,
          FX_TRACE_SCOPES: TRACE_SCOPES,
          ...(this.instances > 1 ? { FX_TEST_INSTANCES: String(this.instances) } : {}),
          ...this.extra.env,
        },
        width: 120,
        height: 40,
      });
      await this.session.waitForComposer(30_000);
    } catch (err) {
      await this.stop(true);
      throw err;
    }
  }

  async stop(bodyFailed = false) {
    const session = this.session;
    const gateway = this.gateway;
    const home = this.home;
    const workspace = this.workspace;
    this.session = undefined;
    this.gateway = undefined;
    this.home = "";
    this.workspace = "";
    await runTeardown(
      [
        ["session.kill", () => session?.kill()],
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

  seen(): Seen[] {
    return this.gateway ? seenRequests(this.gateway) : [];
  }

  /** The models of the requests for subagent `name`, in order. */
  modelsOfChild(name: string): string[] {
    return this.seen().filter((request) => request.role === name).map((request) => request.model);
  }

  /** The models of main's own requests, in order. */
  mainModels(): string[] {
    return this.seen().filter((request) => isMain(request.body)).map((request) => request.model);
  }

  /** The trace's lines. The text after the last newline is no line yet, so
   * a mark never counts it and skips the line it becomes. */
  lines(): string[] {
    if (!existsSync(this.tracePath)) return [];
    const lines = readFileSync(this.tracePath, "utf8").split("\n");
    lines.pop();
    return lines;
  }

  /** Lines written since `newMark`, for a check that something must not happen. */
  sinceMark(): string[] {
    return this.lines().slice(this.mark);
  }

  /** The events of `names` written since `newMark`, in order, under `label`,
   * the rule they check. It polls fx's trace file for them rather than watch
   * the folder, because Bun can report a file's creation and no event for a
   * write right after it. */
  async watch(names: string[], label = names.join(", "), ms = 30_000): Promise<Obs[]> {
    const found = () => this.sinceMark().flatMap((line) =>
      names.filter((name) => line.includes(name)).map((event) => ({ event, line })),
    );
    let seen: Obs[] = [];
    if (await waitForCondition(() => (seen = found()).length > 0, ms)) return seen;
    await this.dump(`${label}: none of ${names.join(", ")} appeared in the trace`);
    throw new Error(`${label}: none of ${names.join(", ")} appeared in the trace`);
  }

  newMark() {
    this.mark = this.lines().length;
  }

  async pane(ms = 30_000): Promise<string> {
    return await this.session!.capturePane();
  }

  /** Waits for the pane to show `value`, under `label`, the rule it checks. */
  async text(value: string, ms = 30_000, label = value): Promise<string> {
    try {
      return await this.session!.waitForText(value, ms);
    } catch (err) {
      throw new Error(`${label}: ${(err as Error).message}`, { cause: err });
    }
  }

  /** Waits for a pane that matches `pattern`, under `what`, the rule it
   * checks, dumping the pane first. */
  async matches(pattern: RegExp, what: string, ms = 30_000): Promise<string> {
    try {
      return await this.session!.waitForPane((pane) => pattern.test(pane), ms);
    } catch (err) {
      await this.dump(`the pane never showed ${what}`);
      throw new Error(`${what}: ${(err as Error).message}`, { cause: err });
    }
  }

  async keys(...keys: string[]) {
    for (const key of keys) await this.session!.sendKeys(key);
  }

  /** Prints the pane and the last trace lines, for a failure's evidence. */
  async dump(why: string) {
    const pane = await this.session?.capturePane().catch(() => "");
    const tail = this.lines().slice(-60).join("\n");
    console.log(`\n===== ${why} =====\n--- pane ---\n${pane ?? ""}\n--- trace tail ---\n${tail}\n===== end =====\n`);
  }
}

test("ViewWaits: a hidden wait is lent as a card, and its answer reaches that subagent", async () => {
  const helpers = await targetHelpers();
  let childCalls = 0;
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "reviewer") {
      childCalls += 1;
      return childCalls === 1 ? refused() : text(helpers, "child_done", "VW_RETRY_DONE");
    }
    if (!body.includes('"vw_spawn"')) {
      return spawnTool(helpers, "vw_spawn", "reviewer", "VW_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    view.newMark();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    // ShownWhenFree: the refused wait is the tree's oldest live item, so the
    // view shows it as a card named for the subagent.
    const pane = await view.matches(refusedCard("reviewer"), "ShownWhenFree: the refused wait is shown as its card");
    rule("FooterQuietForShown: no needs you for the shown card", () => expect(pane).not.toContain("reviewer needs you"));
    const lent = await view.watch([CARD_LENT], "ShownWhenFree: the card's lend in the trace");
    rule("ShownWhenFree: the lend names the child", () => expect(lent.some((obs) => obs.line.includes("agent="))).toBe(true));
    // ActionReachesOwner: the card's answer reaches the child, and its request
    // runs again.
    await view.keys(cardDigit(pane, "Retry"));
    const answered = await view.watch([CARD_ANSWERED], "ActionReachesOwner: the card's answer reaches the child");
    rule("ActionReachesOwner: the answer is the card's retry", () => expect(answered.some((obs) => obs.line.includes("choice=retry"))).toBe(true));
    // The child's reply reaches main as its report; the view says it finished.
    await view.matches(/reviewer finished/, "ActionReachesOwner: the child's request runs again");
    rule("ActionReachesOwner: the child asked twice", () => expect(childCalls).toBe(2));
  } catch (err) {
    await view.dump("ShownWhenFree and ActionReachesOwner: a hidden wait is lent as a card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: the picker a subagent's answer opens holds its card, and the choice continues its request", async () => {
  const helpers = await targetHelpers();
  let childCalls = 0;
  // Main's next request, as the gateway sees it: the promise the fake gateway
  // resolves is the signal that main's turn reached the wire.
  let resolveAfterMain: () => void = () => {};
  const afterMain = new Promise<void>((resolve) => {
    resolveAfterMain = resolve;
  });
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "payer") {
      childCalls += 1;
      return childCalls === 1 ? outOfCredits() : text(helpers, "child_done", "VW_PAYER_DONE");
    }
    if (isMain(body) && usersOf(body).some((message) => message.includes("VW_MAIN after it"))) {
      resolveAfterMain();
    }
    if (!body.includes('"vw_payer"')) {
      return spawnTool(helpers, "vw_payer", "payer", "VW_PAYER_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const question = await view.matches(/Switch to another model/, "ShownWhenFree: the out-of-credits picker is shown");
    rule("FooterQuietForShown: no needs you for the shown picker", () => expect(question).not.toContain("payer needs you"));
    // CardYieldsToPicker: from the answer on, before the child's worker has
    // even queued the picker (PickerAnswered), the card is not lent for the
    // child whose picker comes.
    view.newMark();
    await view.keys(cardDigit(question, "Switch to another model"));
    // The out-of-credits picker is the child's own question prompt, lent, so
    // its answer is recorded there and what opens is the model picker.
    const picker = await view.text("/model", 30_000, "CardYieldsToPicker: the model picker opens");
    rule("CardYieldsToPicker: no card under the picker", () => {
      expect(picker).not.toContain("Out of credits. What should fx do?");
      expect(picker).not.toContain("Open payer's screen");
    });
    // The picker's own list is drawn, so the frame that could have lent the
    // card has run with the picker holding the item.
    await view.matches(/openai\/gpt-5-mini/, "CardYieldsToPicker: the picker's own list is drawn", 25_000);
    rule("CardYieldsToPicker: no card lent while the picker holds the item", () =>
      expect(view.sinceMark().some((line) => line.includes(CARD_LENT))).toBe(false));
    // The picker lists main's model first: the second is the payer's.
    await view.keys("Down", "Enter");
    await view.matches(new RegExp(`payer continues with ${SECOND_MODEL}`), "ModelChosen: the payer continues with the model the picker took", 25_000);
    // ModelChosen: the wait continued with the model the picker took.
    await view.matches(/payer finished/, "ModelChosen: the payer's request runs again");
    rule("ActionReachesOwner: the payer asked twice", () => expect(childCalls).toBe(2));
    const childModels = view.modelsOfChild("payer");
    rule("ModelChosen: the payer asked again on a model", () => expect(childModels.length).toBeGreaterThanOrEqual(2));
    rule("ModelChosen: the payer's last request names the picked model", () => expect(childModels.at(-1)).toBe(SECOND_MODEL));
    rule("ModelChosen: the payer's request changed model", () => expect(childModels.at(-1)).not.toBe(childModels[0]!));
    // And the screen's own model is untouched: main's next turn keeps it.
    const mainBefore = view.mainModels().length;
    await view.session!.sendText("VW_MAIN after it");
    await afterMain;
    rule("ModelChosen: main's next turn runs", () => expect(view.mainModels().length).toBeGreaterThan(mainBefore));
    rule("ModelChosen: main's own model is untouched", () => expect(view.mainModels().at(-1)).toBe(helpers.FAKE_GATEWAY_MODEL));
  } catch (err) {
    await view.dump("CardYieldsToPicker: the picker holds the card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

/** A view with two waits: `payer` asks what to do about its credits, and then
 * `later`'s refused request waits behind that question. */
function twoWaits(helpers: Helpers) {
  let refuseLater!: () => void;
  const laterRefused = new Promise<void>((resolve) => (refuseLater = resolve));
  const view = new View(helpers, async (body) => {
    if (roleOf(body) === "payer") return outOfCredits();
    if (roleOf(body) === "later") {
      await laterRefused;
      return refused();
    }
    if (!body.includes('"vw_two_payer"')) return spawnTool(helpers, "vw_two_payer", "payer", "VW_TWO_PAYER_TASK");
    if (!body.includes('"vw_two_later"')) return spawnTool(helpers, "vw_two_later", "later", "VW_TWO_LATER_TASK");
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  const ask = async (): Promise<string> => {
    await view.start();
    await view.session!.sendText("VW_MAIN start both");
    await view.text("VW_MAIN_DONE");
    await view.matches(/Switch to another model/, "ShownWhenFree: payer's question is shown");
    refuseLater();
    return await view.matches(/Message from later[\s\S]*Switch to another model/, "OldestFirst: later waits behind payer's question");
  };
  return { view, ask, refuseLater };
}

test("ViewWaits: from the answer until its picker closes the view lends no subagent's card, and then the oldest comes back", async () => {
  const helpers = await targetHelpers();
  const { view, ask, refuseLater } = twoWaits(helpers);
  try {
    const question = await ask();
    view.newMark();
    await view.keys(cardDigit(question, "Switch to another model"));
    const picker = await view.matches(/openai\/gpt-5-mini/, "CardYieldsToPicker: the picker's own list is drawn");
    rule("CardYieldsToPicker: no card beside the picker", () => expect(picker).not.toMatch(/Open (payer|later)'s screen/));
    rule("CardYieldsToPicker, OneAtATime: no card lent from the answer until the picker is open", () =>
      expect(view.sinceMark().filter((line) => line.includes(CARD_LENT))).toEqual([]));
    // PickerCloses, then OldestFirst: payer still waits, and its wait is older.
    await view.keys("Escape");
    await view.matches(/Out of credits\. What should fx do\?[\s\S]*payer asks/, "OldestFirst: payer's card comes back once its picker closes");
    const lent = await view.watch([CARD_LENT], "OldestFirst: the lend after the picker");
    rule("OldestFirst: one card is lent", () => expect(lent.length).toBe(1));
  } catch (err) {
    await view.dump("CardYieldsToPicker: two waits and a picker");
    throw err;
  } finally {
    refuseLater();
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: an answer that ends the subagent's turn lends its old wait no more, and the next wait shows", async () => {
  const helpers = await targetHelpers();
  const { view, ask, refuseLater } = twoWaits(helpers);
  try {
    const question = await ask();
    view.newMark();
    await view.keys(cardDigit(question, "Cancel this turn"));
    // ChildEnds: payer's turn ends on its failure, and later's card is next.
    await view.matches(/The provider rejected this request\. What should fx do\?[\s\S]*later asks/, "ShownWhenFree: later's card shows once payer's turn ended");
    const lent = await view.watch([CARD_LENT], "ShownWhenFree: later's lend");
    rule("NoStaleShown: the ended wait's card was never lent", () => expect(lent.length).toBe(1));
  } catch (err) {
    await view.dump("NoStaleShown: an answer that ends the turn");
    throw err;
  } finally {
    refuseLater();
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: a stop while the card is lent takes it away for good", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "stuck") return refused();
    if (!body.includes('"vw_stuck"')) {
      return spawnTool(helpers, "vw_stuck", "stuck", "VW_STUCK_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const pane = await view.matches(refusedCard("stuck"), "ShownWhenFree: stuck's card is shown");
    view.newMark();
    await view.keys(cardDigit(pane, "Stop stuck"));
    // NoStaleShown: the card's stop closes the child, and the card is gone and
    // never lent again for it.
    const after = await view.matches(
      /^(?!.*The provider rejected this request\. What should fx do\?)(?!.*Open stuck's screen).*$/s,
      "NoStaleShown: the card leaves after the stop",
    );
    rule("NoStaleShown: the stopped child's card is gone", () => expect(cardShows(after, "stuck")).toBe(false));
    // Main's transcript carries the cancellation the stop wrote, so the pass
    // that closed the child has run and nothing lends that child's card again.
    await view.text("stuck was cancelled", 30_000, "NoStaleShown: the pass that closed the child has run");
    rule("NoStaleShown: no card lent again for the stopped child", () =>
      expect(view.sinceMark().some((line) => line.includes(CARD_LENT))).toBe(false));
    rule("NoStaleShown: no needs you for the stopped child", () => expect(after).not.toContain("stuck needs you"));
  } catch (err) {
    await view.dump("NoStaleShown: a stop while the card is lent");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: the alternate screen hides the card, and it comes back", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "hidden") return refused();
    if (!body.includes('"vw_hidden"')) {
      return spawnTool(helpers, "vw_hidden", "hidden", "VW_HIDDEN_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    await view.matches(refusedCard("hidden"), "ShownWhenFree: hidden's card is shown");
    // HeldUnderAltScreen: Ctrl+O draws the transcript with no card.
    await view.keys("C-o");
    const transcript = await view.text("esc close · pgup/pgdn scroll", 30_000, "HeldUnderAltScreen: the transcript owns the alternate screen");
    rule("HeldUnderAltScreen: no card under the transcript", () => expect(transcript).not.toContain("Open hidden's screen"));
    rule("HeldUnderAltScreen: no card's stop under the transcript", () => expect(transcript).not.toContain("Stop hidden"));
    await view.keys("C-o");
    // And the card returns once the alternate screen closes.
    await view.matches(refusedCard("hidden"), "HeldUnderAltScreen: the card returns when the alternate screen closes");
  } catch (err) {
    await view.dump("HeldUnderAltScreen: the alternate screen over the card");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: an instance's child shows in that instance's view only", async () => {
  const helpers = await targetHelpers();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "scoped") return refused();
    if (!body.includes('"vw_scoped"')) {
      return spawnTool(helpers, "vw_scoped", "scoped", "VW_SCOPED_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 2);
  try {
    await view.start();
    // The second instance starts the subagent, so the wait is fx 2's.
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Down", "Enter");
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    await view.matches(refusedCard("scoped"), "InstanceScope: fx 2 shows its child's card");
    // Back on fx 1: InstanceScope, nothing of fx 2's item shows there.
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Up", "Enter");
    const first = await view.pane();
    rule("InstanceScope: fx 1 shows nothing of fx 2's item", () => expect(cardShows(first, "scoped")).toBe(false));
    // fx 2 shows its card.
    await view.keys("C-x");
    await view.text("enter switch", 10_000);
    await view.keys("Down", "Enter");
    await view.matches(refusedCard("scoped"), "InstanceScope: fx 2 shows its card again");
  } catch (err) {
    await view.dump("InstanceScope: an instance's child");
    throw err;
  } finally {
    await view.stop();
  }
}, TIMEOUT);

test("ViewWaits: Sign in on a card opens the view's own sign-in over it, and the card comes back after it", async () => {
  const helpers = await targetHelpers();
  const signIn = await signInSetup();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "signer") return refused();
    if (!body.includes('"vw_signer"')) {
      return spawnTool(helpers, "vw_signer", "signer", "VW_SIGNER_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 1, signIn.extra);
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    const card = await view.matches(refusedCard("signer"), "ShownWhenFree: signer's card is shown");
    view.newMark();
    await view.keys(cardDigit(card, "Sign in"));
    // OneAtATime: the sign-in is the view's own prompt, so it shows alone.
    const own = await view.matches(/TEST-CODE|sign-in is unavailable/, "OneAtATime: the card's Sign in opens the sign-in");
    rule("OneAtATime: the sign-in opens, not a refusal", () => expect(own).not.toContain("sign-in is unavailable"));
    rule("OneAtATime: no card beside the sign-in", () => expect(own).not.toContain("Open signer's screen"));
    // A frame later the card is still not lent over the open sign-in.
    await view.matches(/Waiting for authorization/, "OneAtATime: the sign-in stays drawn");
    rule("OneAtATime: no card lent while the sign-in shows", () =>
      expect(view.sinceMark().filter((line) => line.includes(CARD_LENT)).length).toBeLessThanOrEqual(0));
    // OwnPromptDone, then ShownWhenFree: Esc closes the sign-in, and the
    // next pass lends the still-waiting card again.
    await view.keys("Escape");
    const back = await view.matches(/Open signer's screen/, "ShownWhenFree: the card comes back after the sign-in closes");
    rule("ShownWhenFree: the code is gone with its sign-in", () => expect(back).not.toContain("TEST-CODE"));
  } catch (err) {
    await view.dump("OneAtATime: Sign in on a card");
    throw err;
  } finally {
    await view.stop();
    signIn.issuer.stop();
  }
}, TIMEOUT);

test("ViewWaits: a subagent's expired login opens the sign-in first, and its card shows after it", async () => {
  const helpers = await targetHelpers();
  const signIn = await signInSetup();
  const view = new View(helpers, (body) => {
    if (roleOf(body) === "expired") return unauthorized();
    if (!body.includes('"vw_expired"')) {
      return spawnTool(helpers, "vw_expired", "expired", "VW_EXPIRED_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 1, signIn.extra);
  try {
    await view.start();
    view.newMark();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    // OneAtATime: fx opens the sign-in for the child's expired login as the
    // view's own prompt, so it shows alone and no card is lent over it.
    const own = await view.matches(/TEST-CODE/, "OneAtATime: the expired login opens the sign-in");
    rule("OneAtATime: no card beside the sign-in", () => expect(own).not.toContain("Open expired's screen"));
    await view.matches(/expired needs you/, "FooterQuietForShown: the footer names the wait the screen does not show");
    rule("OneAtATime: no card lent while the sign-in shows", () =>
      expect(view.sinceMark().filter((line) => line.includes(CARD_LENT)).length).toBeLessThanOrEqual(0));
    // Esc closes the sign-in only: the child still waits, so its card is lent.
    await view.keys("Escape");
    const back = await view.matches(/Sign-in expired\. What should fx do\?[\s\S]*Open expired's screen/, "ShownWhenFree: the card shows after the sign-in closes");
    rule("ShownWhenFree: the child was not stopped", () => expect(back).not.toContain("expired was cancelled"));
  } catch (err) {
    await view.dump("OneAtATime: a subagent's expired login");
    throw err;
  } finally {
    await view.stop();
    signIn.issuer.stop();
  }
}, TIMEOUT);

/** A Vercel sign-in whose device code the test approves, as a person does in
 * the browser, for a login that lists two teams, so the team pick follows. */
async function approvableSignIn() {
  const fakes = await import(join(worktree, "tests", "e2e", "fx-login-fakes.ts"));
  let approved = false;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const issuer = `http://127.0.0.1:${server.port}`;
      switch (url.pathname) {
        case "/.well-known/openid-configuration":
          return Response.json({
            issuer,
            device_authorization_endpoint: `${issuer}/oauth/device`,
            token_endpoint: `${issuer}/oauth/token`,
            revocation_endpoint: `${issuer}/oauth/revoke`,
          });
        case "/oauth/device":
          return Response.json({
            device_code: "device-code",
            user_code: "TEST-CODE",
            verification_uri: `${issuer}/verify`,
            verification_uri_complete: `${issuer}/verify?code=TEST-CODE`,
            expires_in: 300,
            interval: 1,
          });
        case "/oauth/token": {
          const form = await request.formData();
          if (form.get("grant_type") === "urn:ietf:params:oauth:grant-type:device_code" && !approved) {
            return Response.json({ error: "authorization_pending" }, { status: 400 });
          }
          return Response.json({
            access_token: "approved-token",
            refresh_token: "approved-token-refresh",
            expires_in: 3600,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
          });
        }
        case "/v2/teams":
          return Response.json({
            teams: [
              { id: "team_alpha", slug: "alpha-team", name: "Alpha Team" },
              { id: "team_beta", slug: "beta-team", name: "Beta Team" },
            ],
          });
        case "/oauth/revoke":
          return Response.json({ revoked: true });
      }
      return new Response("not found", { status: 404 });
    },
  });
  const issuerUrl = `http://127.0.0.1:${server.port}`;
  return {
    approve() {
      approved = true;
    },
    stop() {
      server.stop(true);
    },
    extra: {
      setupHome: (home: string) => fakes.writeFxLogin(home, issuerUrl, "seeded-token"),
      env: { AI_GATEWAY_API_KEY: undefined, FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1", FX_TEST_OAUTH_ISSUER_URL: issuerUrl },
    },
  };
}

/** Holds main's reply after it starts the subagent, so main's turn runs while
 * the subagent waits, until `release`. */
function heldMainReply() {
  let release!: () => void;
  const released = new Promise<void>((resolve) => (release = resolve));
  return { released, release };
}

test("ViewWaits: Sign in on a card while main's turn runs shows the sign-in over that turn, and Esc closes only the sign-in", async () => {
  const helpers = await targetHelpers();
  const signIn = await signInSetup();
  const mainReply = heldMainReply();
  const view = new View(helpers, async (body) => {
    if (roleOf(body) === "signer") return refused();
    if (!body.includes('"vw_run_signer"')) {
      return spawnTool(helpers, "vw_run_signer", "signer", "VW_RUN_SIGNER_TASK");
    }
    await mainReply.released;
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 1, signIn.extra);
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    const card = await view.matches(refusedCard("signer"), "ShownWhenFree: signer's card shows while main's turn runs");
    view.newMark();
    await view.keys(cardDigit(card, "Sign in"));
    // OneAtATime: the sign-in is the view's own prompt, over main's turn too.
    const own = await view.matches(/TEST-CODE|sign-in is unavailable/, "OneAtATime: the card's Sign in shows its sign-in over main's turn");
    rule("OneAtATime: the sign-in opens, not a refusal", () => expect(own).not.toContain("sign-in is unavailable"));
    rule("OneAtATime: no card beside the sign-in", () => expect(own).not.toContain("Open signer's screen"));
    // Esc closes the sign-in only: main's turn is not armed to stop, and the
    // card is lent again.
    await view.keys("Escape");
    const back = await view.matches(/Open signer's screen/, "ShownWhenFree: the card comes back after the sign-in closes");
    rule("ShownWhenFree: the code is gone with its sign-in", () => expect(back).not.toContain("TEST-CODE"));
    rule("ActionReachesOwner: Esc on the sign-in does not arm main's stop", () =>
      expect(view.sinceMark().filter((line) => line.includes("esc_interrupt_armed")).length).toBe(0));
    mainReply.release();
    await view.text("VW_MAIN_DONE", 30_000, "main's turn goes on after the sign-in");
  } catch (err) {
    await view.dump("OneAtATime: Sign in on a card while main's turn runs");
    throw err;
  } finally {
    mainReply.release();
    await view.stop();
    signIn.issuer.stop();
  }
}, TIMEOUT);

for (const mainRuns of [false, true]) {
  const when = mainRuns ? "while main's turn runs" : "with main idle";
  test(`ViewWaits: Sign in on a card through the team pick ${when}: the first Enter picks the team, and Retry continues the subagent`, async () => {
    const helpers = await targetHelpers();
    const signIn = await approvableSignIn();
    const mainReply = heldMainReply();
    if (!mainRuns) mainReply.release();
    let signerCalls = 0;
    const view = new View(helpers, async (body) => {
      if (roleOf(body) === "signer") {
        signerCalls += 1;
        return signerCalls === 1 ? refused() : text(helpers, "signer_done", "VW_SIGNER_DONE");
      }
      if (!body.includes('"vw_team_signer"')) {
        return spawnTool(helpers, "vw_team_signer", "signer", "VW_TEAM_SIGNER_TASK");
      }
      await mainReply.released;
      return text(helpers, "main_done", "VW_MAIN_DONE");
    }, 1, signIn.extra);
    try {
      await view.start();
      await view.session!.sendText("VW_MAIN start it");
      if (!mainRuns) await view.text("VW_MAIN_DONE");
      const card = await view.matches(refusedCard("signer"), "ShownWhenFree: signer's card is shown");
      view.newMark();
      await view.keys(cardDigit(card, "Sign in"));
      await view.matches(/TEST-CODE/, "OneAtATime: the card's Sign in shows its sign-in");
      // The person approves the code in the browser: the team pick follows.
      signIn.approve();
      await view.matches(/Alpha Team/, "OneAtATime: the team pick follows the sign-in");
      // The first Enter picks the highlighted team; the card's guard spends
      // no key of the person's.
      await view.keys("Enter");
      const back = await view.matches(/Open signer's screen/, "ShownWhenFree: the card comes back once the team is chosen");
      rule("ActionReachesOwner: the team pick is gone after one Enter", () => expect(back).not.toContain("Beta Team"));
      rule("ActionReachesOwner: no Enter was dropped", () =>
        expect(view.sinceMark().filter((line) => line.includes("wait card enter dropped")).length).toBe(0));
      rule("ActionReachesOwner: the team choice was not refused as busy", () => expect(back).not.toContain("unavailable until active and queued work finishes"));
      // Retry continues the subagent's request with the renewed login.
      // Its report joins main's running turn, so the trace, not a note on
      // the pane, says it ended.
      await view.keys(cardDigit(back, "Retry"));
      const ended = await view.watch(["event=child_run_ended"], "ActionReachesOwner: the subagent's request runs again");
      rule("ActionReachesOwner: the subagent's work completed", () =>
        expect(ended.some((obs) => obs.line.includes("outcome=completed"))).toBe(true));
      rule("ActionReachesOwner: the subagent asked twice", () => expect(signerCalls).toBe(2));
      mainReply.release();
      if (mainRuns) await view.text("VW_MAIN_DONE", 30_000, "main's turn goes on after the team pick");
    } catch (err) {
      await view.dump(`ActionReachesOwner: the team pick after a card's Sign in ${when}`);
      throw err;
    } finally {
      mainReply.release();
      await view.stop();
      signIn.stop();
    }
  }, TIMEOUT);
}

test("ViewWaits: a card's Sign in that opens no sign-in leaves the card over main's own sign-in", async () => {
  const helpers = await targetHelpers();
  const signIn = await signInSetup();
  let releaseChild!: () => void;
  const childReleased = new Promise<void>((resolve) => (releaseChild = resolve));
  // AI Gateway's key is the credential in use, so a card's Sign in opens no
  // sign-in, and no fx login is saved, so `/provider vercel oauth` opens
  // main's own.
  const view = new View(helpers, async (body) => {
    if (roleOf(body) === "signer") {
      await childReleased;
      return refused();
    }
    if (!body.includes('"vw_key_signer"')) {
      return spawnTool(helpers, "vw_key_signer", "signer", "VW_KEY_SIGNER_TASK");
    }
    return text(helpers, "main_done", "VW_MAIN_DONE");
  }, 1, { env: { FX_DISABLE_KEYCHAIN: "1", FX_NO_OPEN_BROWSER: "1", FX_TEST_OAUTH_ISSUER_URL: signIn.issuer.issuerUrl } });
  try {
    await view.start();
    await view.session!.sendText("VW_MAIN start it");
    await view.text("VW_MAIN_DONE");
    await view.session!.sendText("/provider vercel oauth");
    await view.matches(/TEST-CODE/, "main's own sign-in opens");
    // The refused card covers main's sign-in, as a card covers any picker
    // main opened for itself.
    releaseChild();
    const card = await view.matches(/Open signer's screen/, "ShownWhenFree: signer's card covers main's sign-in");
    view.newMark();
    await view.keys(cardDigit(card, "Sign in"));
    await view.watch([CARD_ANSWERED], "ActionReachesOwner: the card's Sign in reaches signer");
    // No sign-in opened for signer, so the open one is still main's, and the
    // still-waiting card is lent over it again.
    await view.watch([CARD_LENT], "ShownWhenFree: the card is lent again over main's sign-in");
    await view.matches(/Open signer's screen/, "ShownWhenFree: the card is drawn over main's sign-in again");
  } catch (err) {
    await view.dump("ShownWhenFree: a card's Sign in that opens no sign-in");
    throw err;
  } finally {
    releaseChild();
    await view.stop();
    signIn.issuer.stop();
  }
}, TIMEOUT);
