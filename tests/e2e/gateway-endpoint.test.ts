// A saved gateway endpoint, end to end: fx reads `gateway_endpoint` and its
// key file from a temp HOME and talks only to a strict fake gateway on
// loopback. The fake answers only the requests each run plans and records
// every other one; the egress test gate (`FX_TEST_EGRESS_ALLOW`, in
// src/core/shared/net_connect.zig) refuses and logs every connection and
// host lookup to anywhere else. Each run checks both, so a request that
// leaves for the public gateway, or for a wrong path on the endpoint, fails
// the test.

import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { fakeGatewayFinalText } from "./tmux-helpers";
import { ipv6LoopbackAvailable } from "./fixtures/shared-helpers";

const TIMEOUT = 30_000;
const MODEL = "openai/gpt-5.5";
const KEY = "vck_gateway_endpoint_e2e";
const KEY_FILE = "local-gateway.key";
const ANSWER = "ANSWER_FROM_LOCAL_GATEWAY";

const MODELS = "GET /coding-agent/v1/models";
const CHAT = "POST /v4/ai/language-model";
const CREDITS = "GET /coding-agent/v1/credits";

type Seen = { route: string; authorized: boolean };

/** A fake gateway that answers only the routes a run plans. */
class StrictGateway {
  readonly seen: Seen[] = [];
  readonly unplanned: string[] = [];
  private planned = new Set<string>();
  private server: ReturnType<typeof Bun.serve>;

  constructor(hostname: "127.0.0.1" | "::1") {
    this.server = Bun.serve({
      hostname,
      port: 0,
      idleTimeout: 0,
      fetch: async (req) => {
        const url = new URL(req.url);
        const route = `${req.method} ${url.pathname}`;
        await req.text();
        const authorized = req.headers.get("authorization") === `Bearer ${KEY}`;
        this.seen.push({ route, authorized });
        if (!this.planned.has(route)) {
          this.unplanned.push(route);
          return new Response("unplanned request", { status: 418 });
        }
        if (route === MODELS) {
          return Response.json({ data: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        }
        if (route === CREDITS) return Response.json({ balance: "5.00", token_pass: null });
        if (route === CHAT) {
          // A title request also goes to chat; it gets the same short answer.
          return fakeGatewayFinalText(ANSWER);
        }
        return new Response("no answer for a planned route", { status: 500 });
      },
    });
  }

  get port(): number {
    return this.server.port!;
  }

  /** What the egress gate's allow list and the settings call this server. */
  get address(): string {
    return this.server.hostname === "::1" ? `[::1]:${this.port}` : `127.0.0.1:${this.port}`;
  }

  get baseUrl(): string {
    return `http://${this.address}`;
  }

  plan(...routes: string[]): void {
    this.planned = new Set(routes);
    this.seen.length = 0;
    this.unplanned.length = 0;
  }

  routes(): string[] {
    return this.seen.map((entry) => entry.route);
  }

  stop(): void {
    this.server.stop(true);
  }
}

type Fixture = {
  home: string;
  egressLog: string;
  gateways: StrictGateway[];
};

const fixtures: Fixture[] = [];

afterEach(() => {
  for (const fixture of fixtures.splice(0)) {
    for (const gateway of fixture.gateways) gateway.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
});

function setUp(options: { hostname?: "127.0.0.1" | "::1"; keyMode?: number; writeKey?: boolean } = {}) {
  const gateway = new StrictGateway(options.hostname ?? "127.0.0.1");
  const home = createIsolatedTestHome();
  const fixture: Fixture = { home, egressLog: join(home, "egress.log"), gateways: [gateway] };
  fixtures.push(fixture);
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  writeFileSync(
    join(home, ".fx", "settings.json"),
    JSON.stringify({
      credential_source: "gateway_endpoint",
      gateway_endpoint: { base_url: gateway.baseUrl, key_file: KEY_FILE },
      models: { gateway: MODEL },
    }) + "\n",
    { mode: 0o600 },
  );
  if (options.writeKey ?? true) {
    const keyPath = join(home, ".fx", KEY_FILE);
    writeFileSync(keyPath, `${KEY}\n`, { mode: 0o600 });
    chmodSync(keyPath, options.keyMode ?? 0o600);
  }
  return { fixture, gateway };
}

async function fx(fixture: Fixture, args: string[], env: Record<string, string | undefined> = {}) {
  rmSync(fixture.egressLog, { force: true });
  const result = await runFx(args, {
    cwd: fixture.home,
    timeoutMs: 20_000,
    env: {
      HOME: fixture.home,
      AI_GATEWAY_API_KEY: undefined,
      VERCEL_OIDC_TOKEN: undefined,
      VERCEL_TOKEN: undefined,
      FX_GATEWAY_BASE_URL: undefined,
      FX_GATEWAY_CHAT_URL: undefined,
      FX_DISABLE_KEYCHAIN: "1",
      FX_AUTO_UPGRADE: "0",
      FX_HERDR: "0",
      FX_TEST_EGRESS_ALLOW: fixture.gateways.map((gateway) => gateway.address).join(","),
      FX_TEST_EGRESS_LOG: fixture.egressLog,
      ...env,
    },
  });
  const egress = existsSync(fixture.egressLog)
    ? readFileSync(fixture.egressLog, "utf8").split("\n").filter((line) => line.length > 0)
    : [];
  return { ...result, egress };
}

/** Every connection went to a planned server, and none was refused. */
function expectOnlyPlannedEgress(egress: string[], fixture: Fixture) {
  const allowed = new Set(fixture.gateways.map((gateway) => `connect ${gateway.address}`));
  expect(egress.filter((line) => !allowed.has(line))).toEqual([]);
}

function expectNoUnplanned(gateway: StrictGateway) {
  expect(gateway.unplanned).toEqual([]);
  expect(gateway.seen.filter((entry) => !entry.authorized)).toEqual([]);
}

describe("gateway endpoint", () => {
  test("fx status reports the saved address and the source, and connects nowhere", async () => {
    const { fixture, gateway } = setUp();
    gateway.plan();
    const result = await fx(fixture, ["status"]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain(`[status] provider_endpoint=${gateway.baseUrl}\n`);
    expect(result.stdout).toContain("[status] auth=gateway endpoint\n");
    expect(result.egress).toEqual([]);
    expect(gateway.seen).toEqual([]);
  }, TIMEOUT);

  test("fx models fetches the catalog from the endpoint with the saved key", async () => {
    const { fixture, gateway } = setUp();
    gateway.plan(MODELS);
    const result = await fx(fixture, ["models"]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain(MODEL);
    expect(gateway.routes()).toContain(MODELS);
    expectNoUnplanned(gateway);
    expectOnlyPlannedEgress(result.egress, fixture);
  }, TIMEOUT);

  test("fx ask streams its answer from the endpoint and sends nothing anywhere else", async () => {
    const { fixture, gateway } = setUp();
    gateway.plan(MODELS, CHAT, CREDITS);
    const result = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain(ANSWER);
    expect(gateway.routes()).toContain(CHAT);
    expectNoUnplanned(gateway);
    expectOnlyPlannedEgress(result.egress, fixture);
  }, TIMEOUT);

  test("FX_GATEWAY_BASE_URL moves every request, chat included, to its address", async () => {
    const { fixture, gateway: saved } = setUp();
    const override = new StrictGateway("127.0.0.1");
    fixture.gateways.push(override);
    saved.plan();
    override.plan(MODELS, CHAT, CREDITS);
    const result = await fx(fixture, ["ask", "--auto", "Say the answer."], { FX_GATEWAY_BASE_URL: override.baseUrl });
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout).toContain(ANSWER);
    expect(override.routes()).toContain(CHAT);
    expect(saved.seen).toEqual([]);
    expectNoUnplanned(override);
    expectOnlyPlannedEgress(result.egress, fixture);
  }, TIMEOUT);

  test.skipIf(!ipv6LoopbackAvailable())("an endpoint on [::1] serves models and ask", async () => {
    const { fixture, gateway } = setUp({ hostname: "::1" });
    gateway.plan(MODELS);
    const models = await fx(fixture, ["models"]);
    expect(models.code, models.stderr).toBe(0);
    expect(models.stdout).toContain(MODEL);
    expectNoUnplanned(gateway);
    expectOnlyPlannedEgress(models.egress, fixture);

    gateway.plan(MODELS, CHAT, CREDITS);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expect(gateway.routes()).toContain(CHAT);
    expectNoUnplanned(gateway);
    expectOnlyPlannedEgress(ask.egress, fixture);
  }, TIMEOUT);

  test("a key file other users can read is refused before any connection", async () => {
    const { fixture, gateway } = setUp({ keyMode: 0o644 });
    gateway.plan();
    const result = await fx(fixture, ["models"]);
    expect(result.code).not.toBe(0);
    expect(result.stdout + result.stderr).toContain("Other users can read the gateway endpoint key file");
    expect(result.egress).toEqual([]);
    expect(gateway.seen).toEqual([]);
  }, TIMEOUT);

  test("with the key file missing, models, credits and ask say so and connect nowhere", async () => {
    const { fixture, gateway } = setUp({ writeKey: false });
    gateway.plan();
    for (const args of [["models"], ["credits"], ["ask", "--auto", "Say the answer."]]) {
      const result = await fx(fixture, args);
      expect(result.code, args.join(" ")).not.toBe(0);
      expect(result.stdout + result.stderr).toContain("The gateway endpoint key file is missing");
      expect(result.egress).toEqual([]);
    }
    expect(gateway.seen).toEqual([]);
  }, TIMEOUT);

  test("fx ask and fx models name an endpoint that is not running by its address, and fx ask gives up after its retry budget", async () => {
    const { fixture, gateway } = setUp();
    // Nothing listens on the saved address now, as when the program that
    // serves the endpoint is closed. A stopped server reports port 0, so the
    // address is read first.
    const baseUrl = gateway.baseUrl;
    const address = gateway.address;
    gateway.stop();
    // The connection is refused by the system, not by the egress gate.
    const allow = { FX_TEST_EGRESS_ALLOW: address };
    const onlyTheEndpoint = (egress: string[]) => expect(egress.filter((line) => line !== `connect ${address}`)).toEqual([]);
    const detail = `the gateway endpoint at ${baseUrl} is not answering`;

    const ask = await fx(fixture, ["ask", "Say the answer."], { ...allow, FX_TEST_RECOVERY_RETRY_BUDGET_MS: "3000" });
    expect(ask.code).not.toBe(0);
    expect(ask.stdout + ask.stderr).toContain(`Gateway endpoint ${baseUrl} is not answering · next try in`);
    expect(ask.stdout + ask.stderr).toContain(detail);
    expect(ask.stdout + ask.stderr).not.toContain("Offline");
    expect(ask.egress).toContain(`connect ${address}`);
    onlyTheEndpoint(ask.egress);

    const models = await fx(fixture, ["models"], allow);
    expect(models.code).not.toBe(0);
    expect(models.stderr).toContain(`could not list models: ${detail}`);
    onlyTheEndpoint(models.egress);
  }, TIMEOUT);

  test("fx teams refuses while the endpoint is selected", async () => {
    const { fixture, gateway } = setUp();
    gateway.plan();
    const result = await fx(fixture, ["teams"]);
    expect(result.code).not.toBe(0);
    expect(result.stderr).toContain("fx teams: the gateway endpoint chooses the team");
    expect(result.egress).toEqual([]);
    expect(gateway.seen).toEqual([]);
  }, TIMEOUT);

  test("fx logout removes the saved endpoint and leaves its key file", async () => {
    const { fixture, gateway } = setUp();
    gateway.plan();
    const result = await fx(fixture, ["logout"]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout + result.stderr).toContain(
      "Removed the saved gateway endpoint. Its key file is still in ~/.fx; delete it if nothing else uses it.",
    );
    const settings = JSON.parse(readFileSync(join(fixture.home, ".fx", "settings.json"), "utf8"));
    expect(settings.gateway_endpoint).toBeUndefined();
    expect(readFileSync(join(fixture.home, ".fx", KEY_FILE), "utf8")).toBe(`${KEY}\n`);
    expect(result.egress).toEqual([]);
    expect(gateway.seen).toEqual([]);
  }, TIMEOUT);
});
