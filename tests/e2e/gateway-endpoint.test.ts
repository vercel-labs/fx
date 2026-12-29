// The gateway_endpoint setting, end to end: fx reads it and its key file from
// a temp HOME and sends every Gateway request to a strict fake gateway on
// loopback, with the file's key, while a saved fx login and
// AI_GATEWAY_API_KEY are there too. The fake answers only the requests a
// run plans and records every bearer it sees. A proxy that forwards nothing
// stands in for the network: fx sends every request to a host that is not
// loopback through HTTPS_PROXY, so each line it logs is a request that tried
// to leave the machine.

import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readFileSync, statSync, writeFileSync } from "node:fs";
import { createServer, type AddressInfo, type Server } from "node:net";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, fxChildEnv, plainEnv, runFx } from "../evals/eval-helpers";
import { writeFxLogin } from "./fx-login-fakes";
import { fxLoginCredentialPath, storedKeyedFxLogin } from "./fx-login-store";
import { fakeGatewayFinalText, TITLE_GENERATION_MARKER } from "./tmux-helpers";
import { ipv6LoopbackAvailable } from "./fixtures/shared-helpers";

const TIMEOUT = 30_000;
const MODEL = "openai/gpt-5.5";
const KEY = "vck_gateway_endpoint_e2e";
const ROTATED_KEY = "vck_gateway_endpoint_e2e_rotated";
const KEY_FILE = "local-gateway.key";
const ENV_KEY = "env-key-must-not-be-sent";
const LOGIN_TOKEN = "fx-login-token-must-not-be-sent";
const ANSWER = "ANSWER_FROM_LOCAL_GATEWAY";

const MODELS = "GET /coding-agent/v1/models";
const CHAT = "POST /v4/ai/language-model";
const CREDITS = "GET /coding-agent/v1/credits";

/** A fake gateway that answers only the routes a run plans. */
class StrictGateway {
  readonly routes: string[] = [];
  readonly unplanned: string[] = [];
  /** Every bearer that is not one the key file held, by value. */
  readonly otherBearers: string[] = [];
  /** The bearer of each agent chat request, titles left out, in order. */
  readonly agentChatBearers: string[] = [];
  /** The key the gateway takes; any other gets a 401. */
  accepted = KEY;
  private fileKeys = new Set([KEY]);
  private rotation: { keyPath: string; key: string; route: string } | null = null;
  private planned = new Set<string>();
  private server: ReturnType<typeof Bun.serve>;

  constructor(hostname: "127.0.0.1" | "::1") {
    this.server = Bun.serve({
      hostname,
      port: 0,
      idleTimeout: 0,
      fetch: async (req) => {
        const route = `${req.method} ${new URL(req.url).pathname}`;
        const body = await req.text();
        this.routes.push(route);
        const authorization = req.headers.get("authorization");
        if (authorization !== null && !this.fileKeys.has(authorization.replace(/^Bearer /, ""))) this.otherBearers.push(authorization);
        if (!this.planned.has(route)) {
          this.unplanned.push(route);
          return new Response("unplanned request", { status: 418 });
        }
        const agentChat = route === CHAT && !body.includes(TITLE_GENERATION_MARKER);
        if (agentChat) this.agentChatBearers.push(authorization ?? "");
        if (this.rotation?.route === route && (route !== CHAT || agentChat)) {
          // The gateway's owner writes a new key, and the gateway takes only
          // that one from now on.
          writeFileSync(this.rotation.keyPath, `${this.rotation.key}\n`, { mode: 0o600 });
          this.accepted = this.rotation.key;
          this.fileKeys.add(this.rotation.key);
          this.rotation = null;
        }
        if (authorization !== `Bearer ${this.accepted}`) {
          return Response.json({ error: { message: "Invalid API key", type: "authentication_error" } }, { status: 401 });
        }
        if (route === MODELS) return Response.json({ data: [{ id: MODEL, type: "language", tags: ["tool-use"] }] });
        if (route === CREDITS) return Response.json({ balance: "5.00", token_pass: null });
        if (route === "GET /v1/report") return Response.json({ results: [] });
        // A title request also goes to chat; it gets the same short answer.
        return fakeGatewayFinalText(ANSWER);
      },
    });
  }

  get baseUrl(): string {
    const host = this.server.hostname === "::1" ? "[::1]" : "127.0.0.1";
    return `http://${host}:${this.server.port}`;
  }

  plan(...routes: string[]): void {
    this.planned = new Set(routes);
    this.routes.length = 0;
    this.unplanned.length = 0;
    this.otherBearers.length = 0;
    this.agentChatBearers.length = 0;
  }

  /** At the next agent chat request, writes `key` to the key file and refuses every other key. */
  rotateKeyAtNextChat(keyPath: string, key: string): void {
    this.rotation = { keyPath, key, route: CHAT };
  }

  rotateKeyAtNextGet(keyPath: string, key: string, route: string): void {
    this.rotation = { keyPath, key, route };
  }

  stop(): void {
    this.server.stop(true);
  }
}

/** A proxy that forwards nothing and logs each request's first line. */
class WatchProxy {
  readonly tried: string[] = [];
  private server: Server;

  private constructor(server: Server) {
    this.server = server;
  }

  static async start(): Promise<WatchProxy> {
    const proxy = new WatchProxy(createServer());
    proxy.server.on("connection", (socket) => {
      let head = "";
      socket.on("data", (chunk) => {
        head += chunk.toString("latin1");
        const end = head.indexOf("\r\n");
        if (end < 0) return;
        proxy.tried.push(head.slice(0, end).split(" ").slice(0, 2).join(" "));
        socket.end("HTTP/1.1 403 Forbidden\r\nContent-Length: 0\r\nConnection: close\r\n\r\n");
      });
      socket.on("error", () => {});
    });
    await new Promise<void>((resolve) => proxy.server.listen(0, "127.0.0.1", resolve));
    return proxy;
  }

  get url(): string {
    return `http://127.0.0.1:${(this.server.address() as AddressInfo).port}`;
  }

  stop(): void {
    this.server.close();
  }
}

/** A loopback port nothing listens on: one the system just gave out and took back. */
async function closedLoopbackPort(): Promise<number> {
  const server = createServer();
  await new Promise<void>((resolve) => server.listen(0, "127.0.0.1", resolve));
  const port = (server.address() as AddressInfo).port;
  await new Promise<void>((resolve) => server.close(() => resolve()));
  return port;
}

type Fixture = { home: string; gateways: StrictGateway[]; proxy: WatchProxy };
const fixtures: Fixture[] = [];

afterEach(() => {
  for (const fixture of fixtures.splice(0)) {
    for (const gateway of fixture.gateways) gateway.stop();
    fixture.proxy.stop();
    cleanupIsolatedTestHome(fixture.home);
  }
});

function settingsPath(home: string): string {
  return join(home, ".fx", "settings.json");
}

/** A temp HOME with the setting, its key file, and a saved fx login it selects. */
async function setUp(
  options: { hostname?: "127.0.0.1" | "::1"; keyMode?: number; baseUrl?: string; provider?: string; issuer?: string } = {},
) {
  const gateway = new StrictGateway(options.hostname ?? "127.0.0.1");
  const home = createIsolatedTestHome();
  const fixture: Fixture = { home, gateways: [gateway], proxy: await WatchProxy.start() };
  fixtures.push(fixture);
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  writeFxLogin(home, options.issuer ?? "https://vercel.com", LOGIN_TOKEN);
  writeFileSync(
    settingsPath(home),
    JSON.stringify({
      ...(options.provider ? { provider: options.provider } : {}),
      credential_source: "fx_login",
      gateway_endpoint: { base_url: options.baseUrl ?? gateway.baseUrl, key_file: KEY_FILE },
      models: { gateway: MODEL },
    }) + "\n",
    { mode: 0o600 },
  );
  const keyPath = join(home, ".fx", KEY_FILE);
  writeFileSync(keyPath, `${KEY}\n`, { mode: 0o600 });
  chmodSync(keyPath, options.keyMode ?? 0o600);
  return { fixture, gateway };
}

function fxEnv(fixture: Fixture, env: Record<string, string | undefined> = {}): Record<string, string | undefined> {
  return {
    HOME: fixture.home,
    AI_GATEWAY_API_KEY: ENV_KEY,
    VERCEL_OIDC_TOKEN: undefined,
    VERCEL_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: undefined,
    FX_GATEWAY_CHAT_URL: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_AUTO_UPGRADE: "0",
    FX_HERDR: "0",
    HTTPS_PROXY: fixture.proxy.url,
    HTTP_PROXY: fixture.proxy.url,
    https_proxy: undefined,
    http_proxy: undefined,
    all_proxy: undefined,
    ALL_PROXY: undefined,
    NO_PROXY: undefined,
    no_proxy: undefined,
    ...env,
  };
}

async function fx(fixture: Fixture, args: string[], env: Record<string, string | undefined> = {}, timeoutMs = 20_000) {
  fixture.proxy.tried.length = 0;
  return runFx(args, { cwd: fixture.home, timeoutMs, env: fxEnv(fixture, env) });
}

/** Only the key file's key reached the fake, only on planned routes, and nothing tried to leave. */
function expectOnlyTheEndpoint(fixture: Fixture) {
  for (const gateway of fixture.gateways) {
    expect(gateway.unplanned).toEqual([]);
    expect(gateway.otherBearers).toEqual([]);
  }
  expect(fixture.proxy.tried).toEqual([]);
}

/// Runs fx on a pseudo-terminal, types `line` at the hidden-input prompt, and
/// returns what fx wrote and its exit code.
const PASTE_DRIVER = [
  "import os, pty, select, sys, time",
  "line, argv = sys.argv[1], sys.argv[2:]",
  "pid, fd = pty.fork()",
  "if pid == 0:",
  "    os.execv(argv[0], argv)",
  "out, typed, deadline = b'', False, time.time() + 20",
  "while time.time() < deadline:",
  "    if select.select([fd], [], [], 0.2)[0]:",
  "        try: chunk = os.read(fd, 4096)",
  "        except OSError: break",
  "        if not chunk: break",
  "        out += chunk",
  "    if not typed and b'input hidden' in out:",
  "        time.sleep(0.3); os.write(fd, line.encode() + b'\\r'); typed = True",
  "_, status = os.waitpid(pid, 0)",
  "sys.stdout.write(out.decode('utf-8', 'replace').replace('\\r', ''))",
  "sys.exit(os.waitstatus_to_exitcode(status))",
].join("\n");

describe("gateway endpoint setting", () => {
  function useBearerFile(fixture: Fixture, base_url: string) {
    const path = settingsPath(fixture.home);
    const settings = JSON.parse(readFileSync(path, "utf8"));
    settings.gateway_endpoint = { base_url, auth: { type: "bearer", file: KEY_FILE } };
    writeFileSync(path, JSON.stringify(settings));
  }

  test("bearer token file works for models and chat and rotates after a 401", async () => {
    const { fixture, gateway } = await setUp();
    useBearerFile(fixture, gateway.baseUrl);
    gateway.plan(MODELS, CHAT, CREDITS);
    const models = await fx(fixture, ["models"]);
    expect(models.code, models.stderr).toBe(0);
    expect(models.stdout).toContain(MODEL);
    gateway.rotateKeyAtNextChat(join(fixture.home, ".fx", KEY_FILE), ROTATED_KEY);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expect(gateway.agentChatBearers).toEqual([`Bearer ${KEY}`, `Bearer ${ROTATED_KEY}`]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  for (const [command, route] of [["models", MODELS], ["credits", CREDITS]]) {
    test(`bearer token file rotates once for fx ${command}`, async () => {
      const { fixture, gateway } = await setUp();
      useBearerFile(fixture, gateway.baseUrl);
      gateway.plan(route);
      gateway.rotateKeyAtNextGet(join(fixture.home, ".fx", KEY_FILE), ROTATED_KEY, route);
      const result = await fx(fixture, [command]);
      expect(gateway.routes).toEqual([route, route]);
      expect(result.code, result.stderr).toBe(0);
      expect(result.stdout + result.stderr).not.toContain(KEY);
      expectOnlyTheEndpoint(fixture);
    }, TIMEOUT);
  }

  test("bearer token file rotates during an fx usage report", async () => {
    const { fixture, gateway } = await setUp();
    useBearerFile(fixture, gateway.baseUrl);
    const report = "GET /v1/report";
    gateway.plan(CREDITS, report);
    gateway.rotateKeyAtNextGet(join(fixture.home, ".fx", KEY_FILE), ROTATED_KEY, report);
    const result = await fx(fixture, ["usage", "--json"]);
    // The refused report sends the fetch again with the rotated key, its
    // Token Pass request first.
    expect(gateway.routes.slice(0, 4)).toEqual([CREDITS, report, CREDITS, report]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.stdout + result.stderr).not.toContain(KEY);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("bearer token file accepts the public Gateway without a network probe", async () => {
    const { fixture, gateway } = await setUp();
    useBearerFile(fixture, "https://ai-gateway.vercel.sh");
    gateway.plan();
    const status = await fx(fixture, ["status", "--json"]);
    expect(status.code, status.stderr).toBe(0);
    expect(JSON.parse(status.stdout).provider_endpoint).toBe("https://ai-gateway.vercel.sh");
    expect(status.stdout + status.stderr).not.toContain(KEY);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  for (const variable of ["FX_GATEWAY_BASE_URL", "FX_GATEWAY_CHAT_URL"]) {
    test(`bearer token file refuses a conflicting ${variable}`, async () => {
      const { fixture, gateway } = await setUp();
      useBearerFile(fixture, gateway.baseUrl);
      const other = new StrictGateway("127.0.0.1");
      fixture.gateways.push(other);
      const ask = await fx(fixture, ["ask", "answer"], { [variable]: other.baseUrl });
      expect(ask.code).not.toBe(0);
      expect(ask.stderr).toContain("conflict");
      expect(gateway.routes).toEqual([]);
      expect(other.routes).toEqual([]);
      expectOnlyTheEndpoint(fixture);
    }, TIMEOUT);
  }
  test("fx status reports the endpoint as the Gateway credential and its address", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan();
    const text = await fx(fixture, ["status"]);
    expect(text.code, text.stderr).toBe(0);
    expect(text.stdout).toContain(`[status] provider_endpoint=${gateway.baseUrl}\n`);
    expect(text.stdout).toContain("[status] auth=gateway endpoint\n");
    const json = await fx(fixture, ["status", "--json"]);
    expect(json.code, json.stderr).toBe(0);
    const parsed = JSON.parse(json.stdout);
    expect(parsed.auth).toBe("gateway endpoint");
    expect(parsed.provider_endpoint).toBe(gateway.baseUrl);
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("fx models and fx ask go to the endpoint with the key file's key, over every other credential", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan(MODELS);
    const models = await fx(fixture, ["models"]);
    expect(models.code, models.stderr).toBe(0);
    expect(models.stdout).toContain(MODEL);
    expect(gateway.routes).toContain(MODELS);
    expectOnlyTheEndpoint(fixture);

    gateway.plan(MODELS, CHAT, CREDITS);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expect(gateway.routes).toContain(CHAT);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("FX_GATEWAY_BASE_URL moves every request, chat included, for one process", async () => {
    const { fixture, gateway: saved } = await setUp();
    const override = new StrictGateway("127.0.0.1");
    fixture.gateways.push(override);
    saved.plan();
    override.plan(MODELS, CHAT, CREDITS);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."], { FX_GATEWAY_BASE_URL: override.baseUrl });
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expect(override.routes).toContain(CHAT);
    expect(saved.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("a key the endpoint refuses is read again from the key file, and the request goes once more with the new key", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan(MODELS, CHAT, CREDITS);
    gateway.rotateKeyAtNextChat(join(fixture.home, ".fx", KEY_FILE), ROTATED_KEY);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expect(gateway.agentChatBearers).toEqual([`Bearer ${KEY}`, `Bearer ${ROTATED_KEY}`]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("a key the endpoint refuses while the key file still holds it is not sent again", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan(MODELS, CHAT, CREDITS);
    gateway.accepted = "a-key-fx-was-never-given";
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code).not.toBe(0);
    expect(ask.stdout).not.toContain(ANSWER);
    expect(gateway.agentChatBearers).toEqual([`Bearer ${KEY}`]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("an endpoint that is not running is named as such, and nothing goes anywhere else", async () => {
    const closed = await closedLoopbackPort();
    const { fixture, gateway } = await setUp({ baseUrl: `http://127.0.0.1:${closed}` });
    gateway.plan();
    const named = `Gateway endpoint at http://127.0.0.1:${closed} is not answering`;
    const models = await fx(fixture, ["models"]);
    expect(models.code).not.toBe(0);
    expect(models.stderr).toContain(`could not list models: ${named}`);
    // The request waits for the endpoint to come back, and says so, until it is stopped.
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."], {}, 4_000);
    expect(ask.code).not.toBe(0);
    expect(ask.stderr).toContain(`[notice] ${named} · retrying`);
    expect(ask.stderr).not.toContain("Offline");
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("an FX_GATEWAY_BASE_URL with a secret after its address is shown by its address only", async () => {
    const closed = await closedLoopbackPort();
    const { fixture, gateway } = await setUp();
    gateway.plan();
    const override = { FX_GATEWAY_BASE_URL: `http://127.0.0.1:${closed}/p/tok_path?token=tok_query#tok_fragment` };
    const status = await fx(fixture, ["status"], override);
    expect(status.code, status.stderr).toBe(0);
    expect(status.stdout).toContain(`[status] provider_endpoint=http://127.0.0.1:${closed}\n`);
    for (const args of [["models"], ["models", "--json"]]) {
      const models = await fx(fixture, args, override);
      expect(models.code).not.toBe(0);
      expect(models.stdout + models.stderr).toContain(`Gateway endpoint at http://127.0.0.1:${closed} is not answering`);
      expect(models.stdout + models.stderr).not.toContain("tok_");
    }
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."], override, 4_000);
    expect(ask.stderr).toContain(`[notice] Gateway endpoint at http://127.0.0.1:${closed} is not answering · retrying`);
    expect(ask.stdout + ask.stderr).not.toContain("tok_");
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test.skipIf(!ipv6LoopbackAvailable())("an endpoint on [::1] serves models and ask", async () => {
    const { fixture, gateway } = await setUp({ hostname: "::1" });
    gateway.plan(MODELS, CHAT, CREDITS);
    const models = await fx(fixture, ["models"]);
    expect(models.code, models.stderr).toBe(0);
    expect(models.stdout).toContain(MODEL);
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code, ask.stderr).toBe(0);
    expect(ask.stdout).toContain(ANSWER);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("a key file other users can read is refused, and no other credential stands in", async () => {
    const { fixture, gateway } = await setUp({ keyMode: 0o644 });
    gateway.plan();
    const refusal = "Other users can read the gateway endpoint key file; run chmod 600.";
    for (const args of [["models"], ["credits"], ["ask", "--auto", "Say the answer."]]) {
      const result = await fx(fixture, args);
      expect(result.code, args.join(" ")).not.toBe(0);
      expect(result.stderr).toContain(refusal);
    }
    const status = await fx(fixture, ["status"]);
    expect(status.stdout).toContain("[status] auth=missing\n");
    expect(status.stdout).toContain(`[status] auth_help=${refusal}\n`);
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("fx usage says why the key file cannot be used, in text and JSON", async () => {
    const { fixture, gateway } = await setUp({ keyMode: 0o644 });
    gateway.plan();
    const refusal = "Other users can read the gateway endpoint key file; run chmod 600.";
    const text = await fx(fixture, ["usage"]);
    expect(text.code).not.toBe(0);
    expect(text.stderr).toContain(`fx usage: ${refusal}`);
    expect(text.stdout + text.stderr).not.toContain("needs an AI Gateway sign-in");
    const json = await fx(fixture, ["usage", "--json"]);
    expect(json.code).not.toBe(0);
    expect(json.stdout + json.stderr).toContain(refusal);
    expect(json.stdout + json.stderr).not.toContain("no_gateway_sign_in");
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  for (const provider of ["gateway", "codex"]) {
    test(`fx teams on ${provider} keeps the picked team for when the setting is removed and sends the login to no Gateway address`, async () => {
      const vercel = Bun.serve({
        hostname: "127.0.0.1",
        port: 0,
        fetch(request) {
          if (new URL(request.url).pathname === "/v2/teams") {
            return Response.json({ teams: [{ id: "team_new", slug: "team-new", name: "Team New" }] });
          }
          return new Response("not found", { status: 404 });
        },
      });
      try {
        const issuer = `http://127.0.0.1:${vercel.port}`;
        const { fixture, gateway } = await setUp({ provider, issuer });
        gateway.plan();
        const teams = await fx(fixture, ["teams"], { FX_TEST_OAUTH_ISSUER_URL: issuer, AI_GATEWAY_API_KEY: undefined });
        expect(teams.code, teams.stderr).toBe(0);
        expect(teams.stdout).toContain("Selected Vercel team: Team New (team-new).");
        expect(teams.stdout).toContain("A gateway endpoint in ~/.fx/settings.json is in use; this sign-in applies once it is removed.");
        expect(teams.stderr).not.toContain("could not reach AI Gateway");
        // The pick is the last chosen login in the login store. Its entry
        // names the old record, which stays where an old fx reads it.
        expect(storedKeyedFxLogin(fixture.home)?.team_id).toBe("team_new");
        expect(fxLoginCredentialPath(fixture.home)).toBe(join(fixture.home, ".fx", "auth.json"));
        expect(existsSync(join(fixture.home, ".fx", "auth.json"))).toBe(true);
        const settings = JSON.parse(readFileSync(settingsPath(fixture.home), "utf8"));
        expect(settings.credential_source).toBe("fx_login");
        expect(settings.provider).toBe(provider);
        expect(gateway.routes).toEqual([]);
        expectOnlyTheEndpoint(fixture);
      } finally {
        vercel.stop(true);
      }
    }, TIMEOUT);
  }

  test("a setting fx cannot use says why, and no other credential stands in", async () => {
    const { fixture, gateway } = await setUp({ baseUrl: "http://localhost:8787" });
    gateway.plan();
    const ask = await fx(fixture, ["ask", "--auto", "Say the answer."]);
    expect(ask.code).not.toBe(0);
    expect(ask.stderr).toContain("gateway_endpoint.base_url must be http://127.0.0.1:<port> or http://[::1]:<port>.");
    expect(gateway.routes).toEqual([]);
    expect(gateway.otherBearers).toEqual([]);
    // With no usable address, fx may still ask the public gateway for its
    // public model list. No credential loaded, so none goes with it.
    for (const tried of fixture.proxy.tried) expect(tried).toBe("CONNECT ai-gateway.vercel.sh:443");
  }, TIMEOUT);

  test("fx login saves the new sign-in, sends it nowhere, and says the endpoint is in use", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan();
    const before = readFileSync(settingsPath(fixture.home), "utf8");
    // Only the names the test sets reach fx, so a name on
    // DEFAULT_UNSET_ENV_KEYS in this shell, such as FX_AUTH_MODE, cannot
    // change the sign-in.
    const env = plainEnv(fxChildEnv({ ...fxEnv(fixture), AI_GATEWAY_API_KEY: undefined }));
    const login = Bun.spawnSync(["python3", "-c", PASTE_DRIVER, "vck_saved_for_later", FX_BIN, "login", "vercel", "--api-key"], { env, cwd: fixture.home });
    const out = login.stdout.toString();
    expect(login.exitCode, out).toBe(0);
    expect(out).toContain("A gateway endpoint in ~/.fx/settings.json is in use; this sign-in applies once it is removed.");
    expect(JSON.parse(readFileSync(settingsPath(fixture.home), "utf8")).gateway_endpoint).toEqual(JSON.parse(before).gateway_endpoint);
    expect(gateway.routes).toEqual([]);
    expectOnlyTheEndpoint(fixture);
  }, TIMEOUT);

  test("fx logout leaves the setting and its key file in place", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan();
    const before = readFileSync(settingsPath(fixture.home), "utf8");
    const logout = await fx(fixture, ["logout"]);
    expect(logout.code, logout.stderr).toBe(0);
    expect(logout.stdout).toContain("The gateway endpoint in ~/.fx/settings.json is still in use; signing out leaves it and its key file.");
    expect(JSON.parse(readFileSync(settingsPath(fixture.home), "utf8")).gateway_endpoint).toEqual(JSON.parse(before).gateway_endpoint);
    expect(readFileSync(join(fixture.home, ".fx", KEY_FILE), "utf8")).toBe(`${KEY}\n`);
    expect(existsSync(join(fixture.home, ".fx", "auth.json"))).toBe(false);
    expect(gateway.routes).toEqual([]);
    // The saved fx login's sign-out goes to its issuer, not to the Gateway.
    for (const tried of fixture.proxy.tried) expect(tried).toBe("CONNECT vercel.com:443");
  }, TIMEOUT);

  test("with the setting removed, fx is back to its own credentials and the public gateway", async () => {
    const { fixture, gateway } = await setUp();
    gateway.plan();
    const settings = JSON.parse(readFileSync(settingsPath(fixture.home), "utf8"));
    delete settings.gateway_endpoint;
    delete settings.credential_source;
    writeFileSync(settingsPath(fixture.home), JSON.stringify(settings) + "\n", { mode: 0o600 });
    const status = await fx(fixture, ["status"]);
    expect(status.code, status.stderr).toBe(0);
    expect(status.stdout).toContain("[status] auth=AI_GATEWAY_API_KEY\n");
    expect(status.stdout).not.toContain("provider_endpoint=");
    const models = await fx(fixture, ["models"]);
    expect(models.code).not.toBe(0);
    expect(fixture.proxy.tried).toEqual(["CONNECT ai-gateway.vercel.sh:443"]);
    expect(gateway.routes).toEqual([]);
  }, TIMEOUT);
});

describe("FX_CREDENTIAL_SOURCE", () => {
  const RULE = "FX_CREDENTIAL_SOURCE accepts vercel_oidc_token, ai_gateway_api_key, fx_login, stored_key, chatgpt_subscription, grok_subscription, gemini_api_key, or google_subscription", DIAG = RULE.replace(" accepts ", " has a value fx can't use; it accepts ");
  const TAGS = ["vercel_oidc_token", "ai_gateway_api_key", "fx_login", "stored_key", "chatgpt_subscription", "grok_subscription", "gemini_api_key", "google_subscription"] as const, GW_MISSING = new Set<string>(["ai_gateway_api_key", "vercel_oidc_token", "stored_key"]), trimAscii = (s: string) => s.replace(/^[ \t\r\n]+|[ \t\r\n]+$/g, "");
  async function makeCred(settings: Record<string, unknown>) {
    const gateway = new StrictGateway("127.0.0.1"), home = createIsolatedTestHome(), fixture: Fixture = { home, gateways: [gateway], proxy: await WatchProxy.start() };
    fixtures.push(fixture); mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 }); chmodSync(join(home, ".fx"), 0o700); writeFxLogin(home, "https://vercel.com", LOGIN_TOKEN);
    const sp = settingsPath(home), raw = JSON.stringify({ models: { gateway: MODEL }, ...settings }) + "\n"; writeFileSync(sp, raw, { mode: 0o600 }); chmodSync(sp, 0o600);
    const ino = statSync(sp).ino; let seq = 0;
    const run = async (args: string[], env: Record<string, string | undefined> = {}) => {
      const trace = join(home, `t${seq++}.log`), res = await fx(fixture, args, { AI_GATEWAY_API_KEY: undefined, GEMINI_API_KEY: undefined, FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: `${gateway.baseUrl}/v4/ai/language-model`, FX_TEST_SKIP_ONBOARDING: "1", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "config,auth", ...env });
      expect(readFileSync(sp, "utf8")).toBe(raw); expect(statSync(sp).ino).toBe(ino); return { ...res, log: existsSync(trace) ? readFileSync(trace, "utf8") : "" };
    };
    return { gateway, fixture, run };
  }
  test("[dev-experiment:credential-source-env] FX_CREDENTIAL_SOURCE overrides saved login with precedence", async () => {
    const c = await makeCred({ credential_source: "fx_login" });
    for (const [env, auth, yes, no] of [
      [{ FX_CREDENTIAL_SOURCE: "ai_gateway_api_key", AI_GATEWAY_API_KEY: ENV_KEY }, "AI_GATEWAY_API_KEY", ["outcome=applied source=ai_gateway_api_key", "origin=env"], []],
      [{ FX_CREDENTIAL_SOURCE: " ai_gateway_api_key \t", AI_GATEWAY_API_KEY: ENV_KEY }, "AI_GATEWAY_API_KEY", ["origin=env"], []],
      [{ FX_CREDENTIAL_SOURCE: "", AI_GATEWAY_API_KEY: ENV_KEY }, "fx login", ["origin=settings"], ["credential_source_override"]],
      [{ FX_CREDENTIAL_SOURCE: "   ", AI_GATEWAY_API_KEY: ENV_KEY }, "fx login", ["origin=settings"], ["credential_source_override"]],
      [{ FX_AUTH_MODE: "host-managed", FX_CREDENTIAL_SOURCE: "ai_gateway_api_key", AI_GATEWAY_API_KEY: ENV_KEY }, "host managed", ["origin=host_managed"], []],
    ] as const) {
      const r = await c.run(["status", "--json"], env);
      expect(r.code, r.stderr).toBe(0); expect(JSON.parse(r.stdout).auth).toBe(auth); yes.forEach((n) => expect(r.log).toContain(n)); no.forEach((n) => expect(r.log).not.toContain(n));
    }
    for (const [saved, ov, tok] of [["fx_login", "ai_gateway_api_key", ENV_KEY], ["ai_gateway_api_key", "fx_login", LOGIN_TOKEN]] as const) {
      const u = saved === "fx_login" ? c : await makeCred({ credential_source: saved }); u.gateway.accepted = tok; u.gateway.plan(MODELS, CHAT, CREDITS);
      const a = await u.run(["ask", "--json", "--no-save", "hi"], { FX_CREDENTIAL_SOURCE: ov, AI_GATEWAY_API_KEY: ENV_KEY }); expect(a.code, a.stderr).toBe(0);
      expect(u.gateway.agentChatBearers).toEqual([`Bearer ${tok}`]); expect(u.gateway.unplanned).toEqual([]); expect(u.fixture.proxy.tried).toEqual([]); expect(u.gateway.otherBearers.every((b) => b === `Bearer ${tok}`)).toBe(true); expect(a.log).toContain(`event=credential_source_override v=1 outcome=applied source=${ov}`); expect(a.log).toContain(`origin=env preferred=${ov} resolved=${ov}`);
    }
    const ep = await setUp(), epSp = settingsPath(ep.fixture.home), epRaw = readFileSync(epSp, "utf8"), epT1 = join(ep.fixture.home, "ep1.log"), epT2 = join(ep.fixture.home, "ep2.log");
    const epSt = await fx(ep.fixture, ["status", "--json"], { FX_CREDENTIAL_SOURCE: "ai_gateway_api_key", FX_TRACE_LOG: epT1, FX_TRACE_SCOPES: "config,auth" }), epL1 = readFileSync(epT1, "utf8");
    expect(epSt.code, epSt.stderr).toBe(0); expect(JSON.parse(epSt.stdout).auth).toBe("gateway endpoint"); expect(epL1).toContain("event=credential_source_override v=1 outcome=applied source=ai_gateway_api_key"); expect(epL1).toContain("origin=gateway_endpoint"); expect(epL1).toContain("resolved=gateway_endpoint");
    ep.gateway.plan(); const epBad = await fx(ep.fixture, ["ask", "--json", "--no-save", "hi"], { FX_CREDENTIAL_SOURCE: "bogus", FX_TRACE_LOG: epT2, FX_TRACE_SCOPES: "config,auth" }), epL2 = readFileSync(epT2, "utf8");
    expect(epBad.code).toBe(1); expect(JSON.parse(epBad.stdout).error).toBe("InvalidCredentialSourceOverride"); expect(ep.gateway.routes).toEqual([]); expect(epL2).toContain("outcome=refused"); expect(epL2).not.toContain("credential_source_selected"); expect(readFileSync(epSp, "utf8")).toBe(epRaw);
  }, TIMEOUT);
  test("[dev-experiment:credential-source-env] FX_CREDENTIAL_SOURCE fails closed on missing and invalid values", async () => {
    const c = await makeCred({ credential_source: "fx_login" });
    const ms = await c.run(["status", "--json"], { FX_CREDENTIAL_SOURCE: "ai_gateway_api_key" });
    expect(JSON.parse(ms.stdout).auth).toBe("missing"); expect(ms.log).toContain("origin=env preferred=ai_gateway_api_key resolved=none"); expect(ms.log).toContain("explicit source unavailable source=ai_gateway_api_key");
    c.gateway.plan(); const ma = await c.run(["ask", "hi"], { FX_CREDENTIAL_SOURCE: "ai_gateway_api_key" });
    expect(c.gateway.routes).toEqual([]); expect(ma.code).toBe(1); expect(ma.stderr).toContain("AI_GATEWAY_API_KEY"); expect(ma.log).toContain("event=credential_source_override v=1 outcome=applied source=ai_gateway_api_key"); expect(ma.log).toContain("origin=env preferred=ai_gateway_api_key resolved=none");
    for (const bad of ["bogus", "host_managed", "configured", "FX_LOGIN", "vck_test_SECRET_SENTINEL_999"]) {
      c.gateway.plan(); const r = await c.run(["ask", "hi"], { FX_CREDENTIAL_SOURCE: bad });
      expect(c.gateway.routes).toEqual([]); expect(r.code).toBe(1); expect(r.stderr).toContain(RULE); expect(r.log).toContain("outcome=refused"); expect(r.log).not.toContain("credential_source_selected"); expect(r.stdout + r.stderr + r.log).not.toContain("SECRET_SENTINEL_999");
    }
    const bs = await c.run(["status", "--json"], { FX_CREDENTIAL_SOURCE: "bogus" });
    expect(bs.code).toBe(0); expect(JSON.parse(bs.stdout).auth).toBe("fx login"); expect(bs.stderr).toContain(DIAG); expect(bs.log).toContain("outcome=refused"); expect(bs.log).toContain("origin=settings");
    c.gateway.plan(); const hm = await c.run(["ask", "hi"], { FX_AUTH_MODE: "host-managed", FX_CREDENTIAL_SOURCE: "bogus" });
    expect(hm.code).toBe(1); expect(hm.stderr).toContain(RULE); expect(c.gateway.routes).toEqual([]); expect(hm.log).toContain("event=credential_source_override v=1 outcome=refused"); expect(hm.log).not.toContain("credential_source_selected");
    c.gateway.plan(); const pv = await c.run(["provider", "gateway"], { FX_CREDENTIAL_SOURCE: "bogus" });
    expect(pv.code).toBe(1); expect(pv.stderr).toContain(RULE); expect(c.gateway.routes).toEqual([]); expect(pv.log).toContain("event=credential_source_override v=1 outcome=refused");
  }, TIMEOUT);
  test("[dev-experiment:credential-source-env] FX_CREDENTIAL_SOURCE outside fuzz across 4 fixed seeds", async () => {
    const c = await makeCred({ credential_source: "fx_login" });
    const pool = ["", " \t\r\n", "host_managed", "configured", "FX_LOGIN", "fx_log", "\x0bfx_login", "\x0c", "fx_login,stored_key", "fx login", "fx_login\x07", "\u00a0fx_login", "é", "a".repeat(65536)];
    const all = [...pool, ...TAGS.map((t, i) => (i % 2 ? ` ${t}\t` : t))];
    for (const [si, seed] of ([0x1001, 0x2002, 0x3003, 0x4004] as const).entries()) {
      let s = seed; const next = () => { s ^= s << 13; s ^= s >>> 17; s ^= s << 5; return s >>> 0; };
      const m = TAGS[next() % 8]!, items = [...all.filter((_, i) => i % 4 === si), `tok_SECRET_${seed}`, m.slice(0, 2) + String.fromCharCode(m.charCodeAt(2) ^ 0x20) + m.slice(3)];
      for (let i = items.length - 1; i > 0; i--) { const j = next() % (i + 1); [items[i], items[j]] = [items[j]!, items[i]!]; }
      for (const val of items) {
        const t = trimAscii(val), sec = `tok_SECRET_${seed}`;
        if (t === "" || (TAGS as readonly string[]).includes(t)) {
          const r = await c.run(["status", "--json"], { FX_CREDENTIAL_SOURCE: val }); expect(r.signal).toBeNull(); expect(r.code).toBe(0); expect(JSON.parse(r.stdout).auth).toBe(GW_MISSING.has(t) ? "missing" : "fx login"); expect(r.log.includes("outcome=applied")).toBe(t !== ""); expect(r.log).toContain(t === "" ? "origin=settings" : "origin=env"); expect(r.log).toContain(`preferred=${t || "fx_login"}`); expect(r.stdout + r.stderr + r.log).not.toContain(sec);
        } else {
          c.gateway.plan(); const r = await c.run(["ask", "--json", "--no-save", "hi"], { FX_CREDENTIAL_SOURCE: val }); expect(r.signal).toBeNull(); expect(c.gateway.routes).toEqual([]); expect(r.code).toBe(1); expect(JSON.parse(r.stdout).error).toBe("InvalidCredentialSourceOverride"); expect(r.log).toContain("outcome=refused"); expect(r.log).not.toContain("credential_source_selected"); expect(r.stdout + r.stderr + r.log).not.toContain(sec);
        }
      }
    }
  }, 60_000);
});
