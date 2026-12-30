import { afterEach, expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { createInterface } from "node:readline";
import { cpSync, existsSync, mkdirSync, readdirSync, readFileSync, watch, writeFileSync } from "node:fs";
import { join } from "node:path";
import {
  cleanupIsolatedTestHome,
  createIsolatedTestHome,
  FX_BIN,
  fxChildEnv,
  REPO_ROOT,
  runFx,
} from "../evals/eval-helpers";
import {
  functionCallReply,
  isPermissionReviewRequest,
  pendingCallSteps,
  textReply,
  unsignedFunctionCallError,
  unsignedFunctionCallResponse,
} from "./gemini-review-fake";
import {
  fakeGatewayFinalText,
  fakeGatewayToolCall,
  isComposerLine,
  startDynamicFakeGateway,
  startFakeGateway,
  TmuxSession,
  tmuxAvailable,
  shellQuote,
  type FakeGatewayOptions,
} from "./tmux-helpers";
import { endedLogLines } from "./saved-sessions";
import { spawnFx } from "./fx-spawn";
import { tapeHoldsText } from "./tape-writes";
import { PtySession } from "./pty-session";

const HAS_TMUX = tmuxAvailable();
if (process.env.FX_REQUIRE_TMUX === "1" && !HAS_TMUX) {
  throw new Error("tmux is required for google-sign-in.test.ts");
}

const tmuxTest = test.skipIf(!HAS_TMUX);
/** The composer's row: the last row that starts like one, below the sent prompts'. */
const composerRow = (pane: string) => pane.split("\n").filter(isComposerLine).at(-1)?.trim() ?? "";
const TIMEOUT = 30_000;
/**
 * Resolves once `path`, which grows as fx writes, holds `text` at or after
 * `fromByte`. Fails after `timeoutMs` with the end of the file and the OSC
 * 7501 reports in it.
 */
function fileHolds(path: string, text: string, fromByte = 0, timeoutMs = TIMEOUT): Promise<void> {
  const read = () => readFileSync(path, "latin1");
  const holds = () => read().slice(fromByte).includes(text);
  return new Promise((resolve, reject) => {
    let open = true;
    const close = () => {
      if (!open) return false;
      open = false;
      clearInterval(poll);
      clearTimeout(deadline);
      watcher.close();
      return true;
    };
    const stop = () => {
      if (close()) resolve();
    };
    const watcher = watch(path, () => {
      if (open && holds()) stop();
    });
    const poll = setInterval(() => {
      if (open && holds()) stop();
    }, 25);
    const deadline = setTimeout(() => {
      if (close()) reject(new Error(fileHoldsTimeout(read(), text, fromByte, timeoutMs)));
    }, timeoutMs);
    cleanups.push(() => {
      close();
    });
    if (holds()) stop();
  });
}
/** Why `fileHolds` gave up: what it waited for, the OSC 7501 reports in the file, and the file's end. */
function fileHoldsTimeout(content: string, text: string, fromByte: number, timeoutMs: number): string {
  const reports = [...content.matchAll(/\x1b\]7501;([^\x1b\x07]*)/g)].map((match) => `${match.index}:${match[1]}`);
  return [
    `${JSON.stringify(text)} not after byte ${fromByte} within ${timeoutMs} ms; the file has ${content.length} bytes`,
    `OSC 7501 reports (byte:report): ${reports.join(" ") || "none"}`,
    `last 2000 bytes: ${JSON.stringify(content.slice(-2000))}`,
  ].join("\n");
}

test("fileHoldsTimeout names each OSC 7501 report by its byte, ended by BEL or ST, and keeps the last 2000 bytes escaped", () => {
  expect(fileHoldsTimeout("", "done", 0, 50).split("\n")).toEqual([
    `"done" not after byte 0 within 50 ms; the file has 0 bytes`,
    "OSC 7501 reports (byte:report): none",
    `last 2000 bytes: ""`,
  ]);
  const reports = "\x1b]7501;state=working\x07mid\x1b]7501;state=done\x1b\\";
  const lines = fileHoldsTimeout(`${"h".repeat(2100)}${reports}`, "done", 7, 50).split("\n");
  expect(lines).toEqual([
    `"done" not after byte 7 within 50 ms; the file has 2143 bytes`,
    "OSC 7501 reports (byte:report): 2100:state=working 2124:state=done",
    `last 2000 bytes: ${JSON.stringify(`${"h".repeat(1957)}${reports}`)}`,
  ]);
  expect(lines.join("")).not.toMatch(/[\x00-\x1f\x7f]/);
});

test("fileHolds gives up at its deadline when the text is only before fromByte", async () => {
  const dir = createIsolatedTestHome();
  cleanups.push(() => cleanupIsolatedTestHome(dir));
  const path = join(dir, "capture");
  const before = "needle\x1b]7501;state=working\x07";
  writeFileSync(path, before);
  const failure = await fileHolds(path, "needle", before.length, 50).then(() => null, (error: Error) => error);
  expect(failure?.message.split("\n")).toEqual([
    `"needle" not after byte 27 within 50 ms; the file has 27 bytes`,
    "OSC 7501 reports (byte:report): 6:state=working",
    `last 2000 bytes: ${JSON.stringify(before)}`,
  ]);
}, 5_000);
/** The full transcript's footer, which shows only while it covers the screen. */
const FULL_TRANSCRIPT_FOOTER = "esc close · pgup/pgdn scroll";
const CLIENT_ID = "test-google-client-id";
const CLIENT_SECRET = "test-google-client-secret";
const REQUIRED_SCOPE = "https://www.googleapis.com/auth/generative-language.peruserquota";

type AuthParams = {
  redirectUri: string;
  state: string;
  nonce: string;
  codeChallenge: string;
  codeChallengeMethod: string;
  code: string;
};

type TokenCheck = {
  grantType: string;
  code: string | null;
  codeVerifier: string | null;
  pkceValid: boolean;
  dpopHeaderPresent: boolean;
  dpopJti: string | null;
  dpopJtiMatchesCodeHash: boolean;
  dpopHtm: string | null;
  dpopHtu: string | null;
};

type RevokeCall = {
  token: string | null;
  dpopHeaderPresent: boolean;
  statusReturned: number;
};

function base64Url(input: Buffer | Uint8Array | string): string {
  return Buffer.from(input)
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/g, "");
}

function sha256Base64Url(value: string): string {
  return base64Url(createHash("sha256").update(value, "utf8").digest());
}

function decodeJwtPayload(jwt: string): Record<string, unknown> {
  const parts = jwt.split(".");
  if (parts.length !== 3) throw new Error(`Expected 3-part JWT, got ${parts.length}`);
  const padded = parts[1]!.replace(/-/g, "+").replace(/_/g, "/");
  return JSON.parse(Buffer.from(padded, "base64").toString("utf8")) as Record<string, unknown>;
}

function buildIdToken(params: {
  aud: string;
  nonce: string;
  sub: string;
  email: string;
}): string {
  const header = base64Url(JSON.stringify({ alg: "RS256", typ: "JWT" }));
  const nowS = Math.floor(Date.now() / 1000);
  const payload = base64Url(
    JSON.stringify({
      iss: "https://accounts.google.com",
      aud: params.aud,
      iat: nowS,
      exp: nowS + 3600,
      nonce: params.nonce,
      sub: params.sub,
      email: params.email,
    }),
  );
  return `${header}.${payload}.fake-signature`;
}

function startFakeGoogleOAuth(options: {
  email?: string;
  sub?: string;
  accessDenied?: boolean;
  revokeStatus?: number;
} = {}) {
  let email = options.email ?? "ultra@example.com";
  let sub = options.sub ?? "google-sub-1";
  let accessDenied = options.accessDenied ?? false;
  let revokeStatus = options.revokeStatus ?? 200;
  let codeCounter = 0;

  const authByCode = new Map<string, AuthParams>();
  const tokenChecks: TokenCheck[] = [];
  const revokeCalls: RevokeCall[] = [];

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      if (url.pathname === "/o/oauth2/v2/auth") {
        const redirectUri = url.searchParams.get("redirect_uri") ?? "";
        const state = url.searchParams.get("state") ?? "";
        const nonce = url.searchParams.get("nonce") ?? "";
        const codeChallenge = url.searchParams.get("code_challenge") ?? "";
        const codeChallengeMethod = url.searchParams.get("code_challenge_method") ?? "";
        if (!redirectUri || !state) {
          return new Response("missing redirect_uri or state", { status: 400 });
        }
        const target = new URL(redirectUri);
        if (accessDenied) {
          target.searchParams.set("error", "access_denied");
          target.searchParams.set("state", state);
          return Response.redirect(target.toString(), 302);
        }
        codeCounter += 1;
        const code = `4/fake-code-${codeCounter}`;
        authByCode.set(code, {
          redirectUri,
          state,
          nonce,
          codeChallenge,
          codeChallengeMethod,
          code,
        });
        target.searchParams.set("code", code);
        target.searchParams.set("state", state);
        return Response.redirect(target.toString(), 302);
      }

      if (url.pathname === "/token") {
        const form = new URLSearchParams(await request.text());
        const grantType = form.get("grant_type") ?? "";
        const code = form.get("code");
        const codeVerifier = form.get("code_verifier");
        const dpop = request.headers.get("dpop");
        let dpopJti: string | null = null;
        let dpopHtm: string | null = null;
        let dpopHtu: string | null = null;
        if (dpop) {
          const payload = decodeJwtPayload(dpop);
          dpopJti = typeof payload.jti === "string" ? payload.jti : null;
          dpopHtm = typeof payload.htm === "string" ? payload.htm : null;
          dpopHtu = typeof payload.htu === "string" ? payload.htu : null;
        }
        if (grantType === "authorization_code" && code) {
          const auth = authByCode.get(code);
          if (!auth) {
            return Response.json({ error: "invalid_grant" }, { status: 400 });
          }
          const pkceValid =
            auth.codeChallengeMethod === "S256" &&
            codeVerifier !== null &&
            sha256Base64Url(codeVerifier) === auth.codeChallenge;
          const expectedJti = sha256Base64Url(code);
          const dpopJtiMatchesCodeHash = dpopJti === expectedJti;
          tokenChecks.push({
            grantType,
            code,
            codeVerifier,
            pkceValid,
            dpopHeaderPresent: dpop !== null,
            dpopJti,
            dpopJtiMatchesCodeHash,
            dpopHtm,
            dpopHtu,
          });
          if (!pkceValid || !dpopJtiMatchesCodeHash) {
            return Response.json({ error: "invalid_request" }, { status: 400 });
          }
          return Response.json({
            access_token: `ya29.fake-access-${codeCounter}`,
            refresh_token: `1//fake-refresh-${codeCounter}`,
            expires_in: 3599,
            refresh_token_expires_in: 604800,
            token_type: "Bearer",
            scope: `openid email ${REQUIRED_SCOPE}`,
            id_token: buildIdToken({
              aud: CLIENT_ID,
              nonce: auth.nonce,
              sub,
              email,
            }),
          });
        }
        return Response.json({ error: "unsupported_grant_type" }, { status: 400 });
      }

      if (url.pathname === "/revoke") {
        const form = new URLSearchParams(await request.text());
        const dpop = request.headers.get("dpop");
        const statusReturned = revokeStatus;
        revokeCalls.push({
          token: form.get("token"),
          dpopHeaderPresent: dpop !== null,
          statusReturned,
        });
        if (statusReturned >= 400) {
          return Response.json({ error: "server_error" }, { status: statusReturned });
        }
        return new Response("", { status: 200 });
      }

      return new Response("not found", { status: 404 });
    },
  });

  const baseUrl = `http://127.0.0.1:${server.port}`;
  const env: Record<string, string> = {
    FX_TEST_GOOGLE_AUTH_URL: `${baseUrl}/o/oauth2/v2/auth`,
    FX_TEST_GOOGLE_TOKEN_URL: `${baseUrl}/token`,
    FX_TEST_GOOGLE_REVOKE_URL: `${baseUrl}/revoke`,
    FX_TEST_GOOGLE_CLIENT_ID: CLIENT_ID,
    FX_TEST_GOOGLE_CLIENT_SECRET: CLIENT_SECRET,
    FX_NO_OPEN_BROWSER: "1",
    FX_DISABLE_KEYCHAIN: "1",
  };

  return {
    baseUrl,
    env,
    tokenChecks,
    revokeCalls,
    setAccessDenied(value: boolean) {
      accessDenied = value;
    },
    setRevokeStatus(status: number) {
      revokeStatus = status;
    },
    setAccount(nextEmail: string, nextSub: string) {
      email = nextEmail;
      sub = nextSub;
    },
    stop() {
      server.stop(true);
    },
  };
}

function spawnFxLoginGoogle(
  env: Record<string, string | undefined>,
  options: { pipeStdin?: boolean; args?: string[] } = {},
) {
  const childEnv: NodeJS.ProcessEnv = fxChildEnv();
  for (const [k, v] of Object.entries(env)) {
    if (v === undefined) delete childEnv[k];
    else childEnv[k] = v;
  }
  const proc = spawnFx(options.args ?? ["login", "google"], {
    cwd: REPO_ROOT,
    env: childEnv,
    stdio: [options.pipeStdin ? "pipe" : "ignore", "pipe", "pipe"],
  });
  let stdout = "";
  let stderr = "";
  let resolveUrl: ((url: string) => void) | undefined;
  let rejectUrl: ((err: Error) => void) | undefined;

  const urlPromise = new Promise<string>((resolve, reject) => {
    resolveUrl = resolve;
    rejectUrl = reject;
  });

  const timer = setTimeout(() => {
    proc.kill("SIGTERM");
    rejectUrl?.(new Error(`Timed out waiting for Google authorize URL. stdout=${stdout} stderr=${stderr}`));
  }, TIMEOUT);

  proc.stdout!.on("data", (chunk: Buffer) => {
    stdout += chunk.toString();
    const match = stdout.match(/http:\/\/127\.0\.0\.1:\d+\/o\/oauth2\/v2\/auth\?\S+/);
    if (match && resolveUrl) {
      const cb = resolveUrl;
      resolveUrl = undefined;
      rejectUrl = undefined;
      cb(match[0]);
    }
  });
  proc.stderr!.on("data", (chunk: Buffer) => {
    stderr += chunk.toString();
  });
  proc.once("error", (err) => {
    clearTimeout(timer);
    rejectUrl?.(err);
  });
  const closePromise = new Promise<{ code: number; stdout: string; stderr: string }>((resolve) => {
    proc.once("close", (code) => {
      clearTimeout(timer);
      if (rejectUrl) {
        rejectUrl(new Error(`fx login google exited (${code}) before printing URL. stdout=${stdout} stderr=${stderr}`));
        resolveUrl = undefined;
        rejectUrl = undefined;
      }
      resolve({ code: code ?? 1, stdout, stderr });
    });
  });

  return { proc, urlPromise, closePromise };
}

const cleanups: Array<() => Promise<void> | void> = [];

afterEach(async () => {
  while (cleanups.length > 0) {
    await cleanups.pop()!();
  }
});

function googleEditor(home: string, env: Record<string, string | undefined>) {
  const args = ["acp", "--provider", "google"];
  const child = spawnFx(args, { cwd: home, env: fxChildEnv({ HOME: home, GEMINI_API_KEY: undefined, ...env }), stdio: ["pipe", "pipe", "pipe"] });
  const reader = createInterface({ input: child.stdout! })[Symbol.asyncIterator]();
  const exit = new Promise(resolve => child.on("close", resolve));
  cleanups.push(async () => {
    child.stdin!.end();
    await exit;
  });
  let sequence = 0;
  async function call(method: string, params: object) {
    const id = ++sequence;
    child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n");
    for (;;) {
      const next = await reader.next();
      if (next.done) throw new Error(`fx closed before ${method} returned`);
      const reply = JSON.parse(next.value);
      if (reply.id === id) return reply;
    }
  }
  return { args, call };
}

test("Google editor offers terminal sign-in only to a capable client and reads the new login without restarting ACP", async () => {
  const home = createIsolatedTestHome("fx-google-editor-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "editor@example.com", sub: "editor" });
  cleanups.push(() => google.stop());
  const open = { cwd: home, mcpServers: [] };
  const legacy = googleEditor(home, google.env);
  const legacyInit = await legacy.call("initialize", { protocolVersion: 1, clientCapabilities: { terminal: true } });
  expect(legacyInit.error).toBeUndefined();
  expect(legacyInit.result.authMethods).toEqual([]);
  expect((await legacy.call("session/new", open)).error.code).toBe(-32000);
  const expectedMethods = [
    { type: "terminal", id: "google", name: "Sign in with Google (AI Ultra)", args: ["login", "google"] },
    { type: "terminal", id: "google-api-key", name: "Gemini API key", args: ["login", "google", "--api-key"] },
  ];
  const editor = googleEditor(home, google.env);
  const init = await editor.call("initialize", { protocolVersion: 1, clientCapabilities: { auth: { terminal: true } } });
  expect(init.error).toBeUndefined();
  expect(init.result.authMethods).toEqual(expectedMethods);
  const metaEditor = googleEditor(home, google.env);
  const metaInit = await metaEditor.call("initialize", { protocolVersion: 1, clientCapabilities: { _meta: { "terminal-auth": true } } });
  expect(metaInit.error).toBeUndefined();
  expect(metaInit.result.authMethods).toEqual(expectedMethods);
  expect((await editor.call("session/new", open)).error.code).toBe(-32000);
  expect((await editor.call("authenticate", { methodId: "google" })).error.code).toBe(-32000);
  expect((await editor.call("authenticate", { methodId: "terminal-login" })).error.code).toBe(-32602);
  const login = spawnFxLoginGoogle({ HOME: home, ...google.env }, { args: [...editor.args, ...init.result.authMethods[0].args] });
  expect((await fetch(await login.urlPromise)).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);
  const session = await editor.call("session/new", open);
  expect(session.error).toBeUndefined();
  expect(session.result.configOptions).toContainEqual(expect.objectContaining({ id: "provider", currentValue: "google" }));
  expect(session.result.configOptions).toContainEqual(expect.objectContaining({ id: "model", currentValue: "gemini-helium" }));
  const authed = await metaEditor.call("authenticate", { methodId: "google" });
  expect(authed.error).toBeUndefined();
  expect(authed.result).toEqual({});
  const metaSession = await metaEditor.call("session/new", open);
  expect(metaSession.error).toBeUndefined();
  expect(metaSession.result.configOptions).toContainEqual(expect.objectContaining({ id: "provider", currentValue: "google" }));
}, TIMEOUT);

test("Google editor reads only the active session's monthly allowance on demand", async () => {
  const home = createIsolatedTestHome("fx-google-editor-usage-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "editor@example.com", sub: "editor" });
  cleanups.push(() => google.stop());
  const requests: string[] = [];
  const usage = Bun.serve({ hostname: "127.0.0.1", port: 0, fetch(req) {
    requests.push(`${req.method} ${new URL(req.url).pathname}`);
    return Response.json({ remainingPercentage: 75, modelUsages: [{ modelId: "gemini-4-hydrogen", usedPercentage: 100 }] });
  } });
  cleanups.push(() => usage.stop(true));
  const env = { HOME: home, ...google.env, FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${usage.port}` };
  const login = spawnFxLoginGoogle(env);
  expect((await fetch(await login.urlPromise)).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);
  const { call } = googleEditor(home, env);
  const init = await call("initialize", { protocolVersion: 1, clientCapabilities: {} });
  expect(init.result.authMethods).toEqual([]);
  const session = await call("session/new", { cwd: home, mcpServers: [] });
  const { sessionId } = session.result;
  expect((await call("_fx/session/usage", { sessionId: "unrelated" })).error).toBeDefined();
  expect(requests).toEqual([]);
  const report = await call("_fx/session/usage", { sessionId });
  expect(report.error).toBeUndefined();
  expect(requests).toEqual(["GET /v1alpha:getUsagePerUserQuota"]);
  expect(report.result.source).toBe("google");
  expect(report.result.google.remaining_percent).toBe(75);
  expect(report.result.google.used_percent).toBe(25);
  expect(report.result.google.models).toEqual([{ model_id: "gemini-4-hydrogen", used_percent: 100 }]);
  expect(init.result.agentCapabilities._meta.fx.sessionUsage).toBe(true);
  google.setAccount("other@example.com", "other");
  const other = spawnFxLoginGoogle(env);
  expect((await fetch(await other.urlPromise)).status).toBe(200);
  expect((await other.closePromise).code).toBe(0);
  expect((await call("_fx/session/usage", { sessionId })).error).toBeDefined();
  expect(requests).toHaveLength(1);
}, TIMEOUT);

test("fx login google completes via loopback callback, verifies PKCE and code-hash DPoP jti, and saves google-auth.json", async () => {
  const home = createIsolatedTestHome("fx-google-login-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "ultra@example.com", sub: "sub-ultra-1" });
  cleanups.push(() => google.stop());

  const { urlPromise, closePromise } = spawnFxLoginGoogle({
    HOME: home,
    ...google.env,
  });
  const authUrl = await urlPromise;
  const callbackResponse = await fetch(authUrl, { redirect: "follow" });
  expect(callbackResponse.status).toBe(200);

  const result = await closePromise;
  expect(result.code).toBe(0);
  expect(result.stderr).toBe("");
  expect(result.stdout).toContain("Open this URL to sign in with Google:");
  expect(result.stdout).toContain("Paste the full callback URL and press enter");
  expect(result.stdout).toContain("Google AI Ultra plan connected (ultra@example.com).");
  expect(result.stdout).toContain("https://ai.google.dev/gemini-api/terms#unpaid-services");

  expect(google.tokenChecks).toHaveLength(1);
  expect(google.tokenChecks[0]!.pkceValid).toBe(true);
  expect(google.tokenChecks[0]!.dpopHeaderPresent).toBe(true);
  expect(google.tokenChecks[0]!.dpopJtiMatchesCodeHash).toBe(true);
  expect(google.tokenChecks[0]!.dpopHtm).toBe("POST");
  expect(google.tokenChecks[0]!.dpopHtu).toBe(`${google.baseUrl}/token`);

  const authPath = join(home, ".fx", "google-auth.json");
  expect(existsSync(authPath)).toBe(true);
  const savedAuth = JSON.parse(readFileSync(authPath, "utf8")) as {
    active_account_sub: string;
    accounts: Record<string, { subject: string; email: string; refresh_token: string }>;
  };
  expect(savedAuth.active_account_sub).toBe("sub-ultra-1");
  expect(Object.keys(savedAuth.accounts)).toEqual(["sub-ultra-1"]);
  expect(savedAuth.accounts["sub-ultra-1"]!.email).toBe("ultra@example.com");
  expect(savedAuth.accounts["sub-ultra-1"]!.refresh_token).toBe("1//fake-refresh-1");

  const settings = JSON.parse(readFileSync(join(home, ".fx", "settings.json"), "utf8")) as {
    provider: string;
    models: { google: string };
  };
  expect(settings.provider).toBe("google");
  expect(settings.models.google).toBe("gemini-helium");
}, TIMEOUT);

tmuxTest(
  "TUI /provider google with Google accounts saved but none active says so and goes straight to sign-in",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-none-active-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "first@example.com", sub: "sub-first" });
    cleanups.push(() => google.stop());
    const signIn = async () => {
      const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
      expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
      expect((await login.closePromise).code).toBe(0);
    };
    // A, then B, which becomes active; signing out of B leaves none active.
    await signIn();
    google.setAccount("second@example.com", "sub-second");
    await signIn();
    expect((await runFx(["logout", "google"], { cwd: REPO_ROOT, env: { HOME: home, ...google.env }, timeoutMs: TIMEOUT })).code).toBe(0);

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 30,
    });
    cleanups.push(() => session.kill());
    await session.waitForComposer(TIMEOUT);

    await session.sendText("/provider");
    await session.waitForPane((pane) => /^\s*google\s*$/m.test(pane), TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    const menu = await session.waitForPane((pane) => pane.includes("api-key · Gemini API key"), TIMEOUT);
    expect(menu).toContain("plan    · No Google account active · Sign in with Google (AI Ultra)");
    expect(menu).not.toContain("Google AI Ultra plan");
    expect(menu).not.toContain("Sign out on this device");

    await session.sendKeys("Enter");
    const signInPane = await session.waitForPane(
      (pane) => pane.includes("Continue with Google") || pane.includes("That credential is no longer available"),
      TIMEOUT,
    );
    expect(signInPane).not.toContain("That credential is no longer available");
    expect(signInPane).toContain("Sign in with Google (AI Ultra)");
  },
  TIMEOUT * 2,
);

test("fx login google on access_denied prints Sign-in was canceled. and keeps an earlier account", async () => {
  const home = createIsolatedTestHome("fx-google-cancel-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "existing@example.com", sub: "sub-existing" });
  cleanups.push(() => google.stop());

  const first = spawnFxLoginGoogle({ HOME: home, ...google.env });
  const firstUrl = await first.urlPromise;
  expect((await fetch(firstUrl, { redirect: "follow" })).status).toBe(200);
  expect((await first.closePromise).code).toBe(0);

  const authPath = join(home, ".fx", "google-auth.json");
  const savedBefore = readFileSync(authPath, "utf8");

  google.setAccessDenied(true);
  const second = spawnFxLoginGoogle({ HOME: home, ...google.env });
  const secondUrl = await second.urlPromise;
  await fetch(secondUrl, { redirect: "follow" });

  const result = await second.closePromise;
  expect(result.code).toBe(1);
  expect(result.stderr).toContain("sign-in was canceled.");
  expect(readFileSync(authPath, "utf8")).toBe(savedBefore);
}, TIMEOUT);

test("fx login google refuses a callback with a mismatched state", async () => {
  const home = createIsolatedTestHome("fx-google-state-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth();
  cleanups.push(() => google.stop());

  const { proc, urlPromise, closePromise } = spawnFxLoginGoogle({
    HOME: home,
    ...google.env,
  });
  const authUrl = await urlPromise;
  const parsedAuth = new URL(authUrl);
  const redirectUri = parsedAuth.searchParams.get("redirect_uri")!;
  const badCallback = new URL(redirectUri);
  badCallback.searchParams.set("code", "4/tampered-code");
  badCallback.searchParams.set("state", "wrong-state-value");

  const badResponse = await fetch(badCallback.toString());
  expect(badResponse.status).toBe(404);

  proc.kill("SIGINT");
  const result = await closePromise;
  expect(result.code).not.toBe(0);
  expect(google.tokenChecks).toHaveLength(0);
  expect(existsSync(join(home, ".fx", "google-auth.json"))).toBe(false);
}, TIMEOUT);

/** Holds `google-auth.lock` from another process, as another fx would, until `release`. */
async function holdGoogleAuthLock(home: string): Promise<{ release: () => Promise<void> }> {
  const script = [
    "import fcntl, sys",
    "held = open(sys.argv[1], 'a+')",
    "fcntl.flock(held.fileno(), fcntl.LOCK_EX)",
    "print('locked', flush=True)",
    "sys.stdin.read()",
  ].join("\n");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  const lockPath = join(home, ".fx", "google-auth.lock");
  // fx uses only a private lock file, so the holder opens one fx would make.
  writeFileSync(lockPath, "", { mode: 0o600 });
  const holder = Bun.spawn(["python3", "-c", script, lockPath], {
    stdin: "pipe",
    stdout: "pipe",
    stderr: "pipe",
  });
  const { value } = await holder.stdout.getReader().read();
  if (!new TextDecoder().decode(value).includes("locked")) {
    throw new Error(`lock holder failed: ${await new Response(holder.stderr).text()}`);
  }
  let released = false;
  return {
    async release() {
      if (released) return;
      released = true;
      holder.stdin.end();
      await holder.exited;
    },
  };
}

/** Waits until fx's trace log at `path` has a line containing `text`. */
async function waitForTraceLine(path: string, text: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(text)) return;
    await Bun.sleep(10);
  }
  throw new Error(`timed out waiting for trace line: ${text}`);
}

/** How long fx may take to exit after Ctrl+C: its lock wait checks the cancel every 10 ms. */
const CANCEL_EXIT_BOUND_MS = 2_000;

for (const pressAfterMs of [500, 2_000]) {
  test(`fx login google Ctrl+C ${pressAfterMs} ms into the save's wait on google-auth.lock exits 130 at once and saves no login`, async () => {
    const home = createIsolatedTestHome("fx-google-lock-cancel-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const google = startFakeGoogleOAuth({ email: "lock-wait@example.com", sub: "sub-lock-wait" });
    cleanups.push(() => google.stop());
    const otherFx = await holdGoogleAuthLock(home);
    cleanups.push(() => otherFx.release());
    const tracePath = join(home, "trace.log");

    const { proc, urlPromise, closePromise } = spawnFxLoginGoogle({
      HOME: home,
      ...google.env,
      FX_TRACE_LOG: tracePath,
      FX_TRACE_SCOPES: "auth",
    });
    const authUrl = await urlPromise;
    // The callback page answers only after the save ends, so it is not awaited here.
    const callback = fetch(authUrl, { redirect: "follow" }).catch(() => null);
    await waitForTraceLine(tracePath, "Google login lock waiting");
    expect(google.tokenChecks).toHaveLength(1);

    // A person presses Ctrl+C some time after the save starts to wait; the other fx keeps the lock.
    await Bun.sleep(pressAfterMs);
    const pressedAt = Date.now();
    proc.kill("SIGINT");
    const result = await Promise.race([
      closePromise,
      Bun.sleep(CANCEL_EXIT_BOUND_MS).then(() => null),
    ]);
    const exitedAfterMs = Date.now() - pressedAt;
    expect(result, `fx did not exit within ${CANCEL_EXIT_BOUND_MS} ms of Ctrl+C`).not.toBeNull();
    await callback;
    expect(result!.code).toBe(130);
    expect(exitedAfterMs).toBeLessThan(CANCEL_EXIT_BOUND_MS);
    expect(result!.stdout).not.toContain("connected");
    expect(existsSync(join(home, ".fx", "google-auth.json"))).toBe(false);
    expect(readFileSync(tracePath, "utf8")).toContain("sign-in discarded session after cancel err=Cancelled");
    // The issuer granted the login, so fx keeps its refresh token to revoke at the next start.
    expect(readFileSync(join(home, ".fx", "google-revocations.json"), "utf8")).toContain("1//fake-refresh-1");
  }, TIMEOUT);
}

tmuxTest(
  "TUI Esc 500 ms into the Google save's wait on google-auth.lock closes the sign-in as cancelled and saves no login",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-lock-cancel-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-lock@example.com", sub: "sub-tui-lock" });
    cleanups.push(() => google.stop());
    const otherFx = await holdGoogleAuthLock(home);
    cleanups.push(() => otherFx.release());
    const tracePath = join(home, "trace.log");

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "auth",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 30,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("/provider");
    await session.waitForPane((pane) => /^\s*google\s*$/m.test(pane), TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("plan    · Sign in with Google (AI Ultra)"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("Continue with Google"), TIMEOUT);
    const escapes = await session.capturePaneEscapes();
    const urlStart = escapes.indexOf(`${google.baseUrl}/o/oauth2/v2/auth?`);
    const authUrl = escapes.slice(urlStart, escapes.indexOf("\x1b\\", urlStart));
    // The callback page answers only after the save ends, so it is not awaited here.
    const callback = fetch(authUrl, { redirect: "follow" }).catch(() => null);
    await waitForTraceLine(tracePath, "Google login lock waiting");

    // A person presses Esc some time after the save starts to wait; the other fx keeps the lock.
    await Bun.sleep(500);
    await session.sendKeys("Escape");
    await session.waitForComposer(CANCEL_EXIT_BOUND_MS);
    await callback;
    expect(readFileSync(tracePath, "utf8")).toContain("sign-in discarded session after cancel err=Cancelled");
    expect(existsSync(join(home, ".fx", "google-auth.json"))).toBe(false);
    // The TUI revokes the tokens Google granted to the dropped sign-in.
    const revokeDeadline = Date.now() + TIMEOUT;
    while (google.revokeCalls.length === 0 && Date.now() < revokeDeadline) await Bun.sleep(10);
    expect(google.revokeCalls.map((call) => call.token)).toContain("1//fake-refresh-1");
    expect(await session.captureFullScrollback()).not.toContain("plan connected");
  },
  TIMEOUT,
);

test("fx login google accepts manual paste of the full callback URL on stdin", async () => {
  const home = createIsolatedTestHome("fx-google-manual-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "ssh-user@example.com", sub: "sub-ssh-1" });
  cleanups.push(() => google.stop());

  const { proc, urlPromise, closePromise } = spawnFxLoginGoogle(
    { HOME: home, ...google.env },
    { pipeStdin: true },
  );
  const authUrl = await urlPromise;
  const redirectResponse = await fetch(authUrl, { redirect: "manual" });
  expect(redirectResponse.status).toBe(302);
  const callbackUrl = redirectResponse.headers.get("location")!;
  expect(callbackUrl).toContain("http://127.0.0.1:");

  proc.stdin!.write(`${callbackUrl}\n`);
  proc.stdin!.end();

  const result = await closePromise;
  expect(result.code).toBe(0);
  expect(result.stdout).toContain("Google AI Ultra plan connected (ssh-user@example.com).");
  expect(google.tokenChecks).toHaveLength(1);
  expect(google.tokenChecks[0]!.pkceValid).toBe(true);
  expect(google.tokenChecks[0]!.dpopJtiMatchesCodeHash).toBe(true);
}, TIMEOUT);

// On a terminal, fx login google holds
// bracketed paste mode from the sign-in's start to its end,
// so a paste during the sign-in has markers. What the sign-in reads
// goes through the same paste tracker, so fx never ends with a paste half
// read, and a pasted callback URL loses its markers before it is read.
const GOOGLE_AUTH_URL = /http:\/\/127\.0\.0\.1:\d+\/o\/oauth2\/v2\/auth\?[^\s\x1b]+/;

function googlePtyEnv(home: string, google: ReturnType<typeof startFakeGoogleOAuth>): Record<string, string> {
  return { HOME: home, PATH: "/usr/bin:/bin", TERM: "xterm-256color", FX_SOUND: "0", FX_AUTO_UPGRADE: "0", ...google.env };
}

async function waitUntil(check: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await Bun.sleep(25);
  }
  return check();
}

test("a paste during fx login google, with a closed first line and more lines in transit, reaches no shell", async () => {
  const home = createIsolatedTestHome("fx-google-paste-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ accessDenied: true });
  cleanups.push(() => google.stop());
  const dir = join(home, "pty");
  mkdirSync(dir, { recursive: true });
  const done = join(dir, "done");
  const read = join(dir, "read");
  // After fx ends, the shell waits for the test to send the paste's rest,
  // then reads what is left in the terminal's input, as its next command
  // would, and prints it as hex.
  const left = 'old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d " \\n"); stty "$old"';
  const script = `"$0" login google; status=$?; : > "$1"; while [ ! -e "$2" ]; do sleep 0.01; done; ${left}; printf '\\n__LEFT_[%s]__ __STATUS_[%s]__\\n' "$left" "$status"`;
  const session = await PtySession.launch({ bin: "/bin/sh", args: ["-c", script, FX_BIN, done, read], env: googlePtyEnv(home, google), cwd: home, dir });
  cleanups.push(() => session.dispose());
  expect(await session.waitForOutput((output) => GOOGLE_AUTH_URL.test(output), TIMEOUT)).toBe(true);
  // A terminal marks a paste only while paste mode is on.
  const marked = session.output().includes("\x1b[?2004h");
  session.write(marked ? "\x1b[200~echo A\r" : "echo A\r");
  // The sign-in reads the paste's first line as a callback URL and asks again.
  expect(await session.waitForOutput((output) => output.includes("Paste the full callback URL"), TIMEOUT)).toBe(true);
  // The browser cancels, so the sign-in ends while the paste's rest is still in transit.
  await fetch(session.output().match(GOOGLE_AUTH_URL)![0], { redirect: "follow" }).catch(() => {});
  expect(await waitUntil(() => existsSync(done) || session.output().includes("Waiting for the end of a paste"), TIMEOUT)).toBe(true);
  session.write(marked ? "echo PWNED\r\x1b[201~" : "echo PWNED\r");
  // The end marker may be forged, so fx reads the line after it to its end
  // too.
  expect(await session.waitForOutput((output) => output.includes("Waiting for the end of a line before fx exits. Press Enter to go on."), TIMEOUT)).toBe(true);
  session.write("\r");
  expect(await waitUntil(() => existsSync(done), TIMEOUT)).toBe(true);
  writeFileSync(read, "");
  expect(await session.waitForOutput((output) => /__STATUS_\[\d+\]__/.test(output), TIMEOUT)).toBe(true);
  const output = session.output();
  expect({
    marked,
    status: output.match(/__STATUS_\[(\d+)\]__/)?.[1],
    left: output.match(/__LEFT_\[([0-9a-f]*)\]__/)?.[1],
  }).toEqual({ marked: true, status: "1", left: "" });
  expect(output).not.toMatch(/^PWNED/m);
}, TIMEOUT);

test("fx login google on a terminal holds paste mode while it signs in, and a pasted callback URL still signs in", async () => {
  const home = createIsolatedTestHome("fx-google-paste-url-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "paste-user@example.com", sub: "sub-paste-1" });
  cleanups.push(() => google.stop());
  const dir = join(home, "pty");
  mkdirSync(dir, { recursive: true });
  const session = await PtySession.launch({ bin: FX_BIN, args: ["login", "google"], env: googlePtyEnv(home, google), cwd: home, dir });
  cleanups.push(() => session.dispose());
  expect(await session.waitForOutput((output) => GOOGLE_AUTH_URL.test(output), TIMEOUT)).toBe(true);
  expect(session.output()).toContain("\x1b[?2004h");
  const redirect = await fetch(session.output().match(GOOGLE_AUTH_URL)![0], { redirect: "manual" });
  const callbackUrl = redirect.headers.get("location")!;
  expect(callbackUrl).toContain("http://127.0.0.1:");
  // The terminal sends the paste between its markers, then the person presses Enter.
  session.write(`\x1b[200~${callbackUrl}\x1b[201~\r`);
  const exit = await session.waitForExit(TIMEOUT);
  expect(exit?.code).toBe(0);
  const output = session.output();
  expect(output).toContain("Google AI Ultra plan connected (paste-user@example.com).");
  expect(output.lastIndexOf("\x1b[?2004l")).toBeGreaterThan(output.lastIndexOf("\x1b[?2004h"));
  expect(google.tokenChecks).toHaveLength(1);
}, TIMEOUT);

test("fx login google without a terminal writes no paste mode bytes", async () => {
  const home = createIsolatedTestHome("fx-google-no-tty-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth();
  cleanups.push(() => google.stop());
  const { urlPromise, closePromise } = spawnFxLoginGoogle({ HOME: home, ...google.env });
  await fetch(await urlPromise, { redirect: "follow" });
  const result = await closePromise;
  expect(result.code).toBe(0);
  expect(result.stdout).not.toContain("\x1b[?2004");
  expect(result.stderr).not.toContain("\x1b[?2004");
}, TIMEOUT);

test("fx logout google --disconnect posts refresh token to /revoke with no DPoP header and queues failed revokes", async () => {
  const home = createIsolatedTestHome("fx-google-disconnect-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "disconnect@example.com", sub: "sub-disconnect" });
  cleanups.push(() => google.stop());

  const login1 = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login1.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login1.closePromise).code).toBe(0);

  const authPath = join(home, ".fx", "google-auth.json");
  expect(existsSync(authPath)).toBe(true);

  const disconnectOk = await runFx(["logout", "google", "--disconnect"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(disconnectOk.code).toBe(0);
  expect(disconnectOk.stdout).toContain("Disconnected your Google Account.");
  expect(existsSync(authPath)).toBe(false);
  expect(google.revokeCalls).toHaveLength(1);
  expect(google.revokeCalls[0]!.token).toBe("1//fake-refresh-1");
  expect(google.revokeCalls[0]!.dpopHeaderPresent).toBe(false);

  const login2 = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login2.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login2.closePromise).code).toBe(0);

  google.setRevokeStatus(503);
  const disconnectQueued = await runFx(["logout", "google", "--disconnect"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(disconnectQueued.code).toBe(0);
  expect(disconnectQueued.stderr).toContain("https://myaccount.google.com/connections");
  expect(existsSync(authPath)).toBe(false);
  const revocationsPath = join(home, ".fx", "google-revocations.json");
  expect(existsSync(revocationsPath)).toBe(true);

  google.setRevokeStatus(200);
  const login3 = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login3.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login3.closePromise).code).toBe(0);
  expect(google.revokeCalls.length).toBeGreaterThanOrEqual(3);
  expect(google.revokeCalls[2]!.token).toBe("1//fake-refresh-2");
  expect(google.revokeCalls[2]!.dpopHeaderPresent).toBe(false);
  expect(existsSync(revocationsPath)).toBe(false);
}, TIMEOUT);

test("fx logout google revokes the Google sign-outs that an earlier disconnect kept", async () => {
  const home = createIsolatedTestHome("fx-google-logout-kept-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "kept@example.com", sub: "sub-kept" });
  cleanups.push(() => google.stop());

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  google.setRevokeStatus(503);
  const disconnect = await runFx(["logout", "google", "--disconnect"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(disconnect.code).toBe(0);
  const revocationsPath = join(home, ".fx", "google-revocations.json");
  expect(existsSync(revocationsPath)).toBe(true);
  const failedCalls = google.revokeCalls.length;

  google.setRevokeStatus(200);
  const logout = await runFx(["logout", "google"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(logout.code).toBe(0);
  expect(logout.stdout).toContain("No Google API key found.");
  expect(google.revokeCalls.length).toBe(failedCalls + 1);
  expect(google.revokeCalls.at(-1)!.token).toBe("1//fake-refresh-1");
  expect(existsSync(revocationsPath)).toBe(false);
}, TIMEOUT);

test("fx logout google of the active account of two leaves no account active, and fx status and fx ask say so and use neither account", async () => {
  const home = createIsolatedTestHome("fx-google-sign-out-two-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "first@example.com", sub: "sub-first" });
  cleanups.push(() => google.stop());
  const geminiBearers: string[] = [];
  const gemini = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request) {
      geminiBearers.push(request.headers.get("authorization") ?? "");
      return Response.json({ error: { message: "unexpected" } }, { status: 500 });
    },
  });
  cleanups.push(() => gemini.stop(true));
  const env = { HOME: home, FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${gemini.port}`, ...google.env };
  const signIn = async () => {
    const login = spawnFxLoginGoogle(env);
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);
  };
  const saved = () => JSON.parse(readFileSync(join(home, ".fx", "google-auth.json"), "utf8")) as {
    active_account_sub: string | null;
    active_account_picked?: boolean;
    accounts: Record<string, unknown>;
  };

  // Sign in A, then B, which becomes active.
  await signIn();
  google.setAccount("second@example.com", "sub-second");
  await signIn();
  expect(saved().active_account_sub).toBe("sub-second");

  const logout = await runFx(["logout", "google"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(logout.code).toBe(0);
  expect(logout.stdout).toBe(
    "Signed out of Google AI Ultra plan on this device.\n" +
      "No Google account is active. Your other Google accounts stay saved on this device; run fx login google to choose one.\n",
  );
  // The file still names a saved account for an older fx, and says none is picked.
  expect(saved().active_account_sub).toBe("sub-first");
  expect(saved().active_account_picked).toBe(false);
  expect(Object.keys(saved().accounts)).toEqual(["sub-first"]);

  const status = await runFx(["status"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(status.code).toBe(0);
  expect(status.stdout).toContain("[status] auth=missing\n");
  expect(status.stdout).toContain("[status] auth_help=No Google account is active. Run fx login google to choose the Google account to use.\n");

  const tokenRequestsBefore = google.tokenChecks.length;
  const ask = await runFx(["ask", "--provider", "google", "--no-save", "hello"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(ask.code).toBe(1);
  expect(ask.stderr).toContain("fx ask: No Google account is active. Run fx login google to choose the Google account to use.");
  expect(geminiBearers).toEqual([]);
  expect(google.tokenChecks.length).toBe(tokenRequestsBefore);
  expect(Object.keys(saved().accounts)).toEqual(["sub-first"]);

  // A second sign-out has nothing to sign out of and keeps A.
  const again = await runFx(["logout", "google"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(again.code).toBe(0);
  expect(again.stdout).toBe("No Google account is active. Your other Google accounts stay saved on this device; run fx login google to choose one.\n");
  expect(Object.keys(saved().accounts)).toEqual(["sub-first"]);

  // Signing in picks the account to use.
  google.setAccount("first@example.com", "sub-first");
  await signIn();
  expect(saved().active_account_sub).toBe("sub-first");
  expect(saved().active_account_picked).toBeUndefined();
}, TIMEOUT * 2);

test("fx logout google --disconnect with no saved session revokes the Google sign-outs that an earlier disconnect kept", async () => {
  const home = createIsolatedTestHome("fx-google-disconnect-kept-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "kept-disconnect@example.com", sub: "sub-kept-disconnect" });
  cleanups.push(() => google.stop());

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  google.setRevokeStatus(503);
  const failed = await runFx(["logout", "google", "--disconnect"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(failed.code).toBe(0);
  const revocationsPath = join(home, ".fx", "google-revocations.json");
  expect(existsSync(revocationsPath)).toBe(true);
  const failedCalls = google.revokeCalls.length;

  google.setRevokeStatus(200);
  const again = await runFx(["logout", "google", "--disconnect"], {
    env: { HOME: home, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(again.code).toBe(0);
  expect(again.stdout).toContain("No Google Account session found.");
  expect(google.revokeCalls.length).toBe(failedCalls + 1);
  expect(google.revokeCalls.at(-1)!.token).toBe("1//fake-refresh-1");
  expect(existsSync(revocationsPath)).toBe(false);
}, TIMEOUT);

tmuxTest(
  "TUI /provider shows Sign in with Google (AI Ultra) before and Google AI Ultra plan with email after sign-in",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-ultra@example.com", sub: "sub-tui-1" });
    cleanups.push(() => google.stop());

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 30,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);

    await session.sendText("/provider");
    const providerList = await session.waitForPane((pane) => /^\s*google\s*$/m.test(pane), TIMEOUT);
    expect(providerList).not.toContain("Gemini API key");
    await session.sendKeys("Down");
    await session.sendKeys("Enter");

    const beforePane = await session.waitForPane(
      (pane) =>
        pane.includes("plan    · Sign in with Google (AI Ultra)") &&
        pane.includes("api-key · Gemini API key"),
      TIMEOUT,
    );
    expect(beforePane.indexOf("plan    · Sign in with Google (AI Ultra)")).toBeLessThan(
      beforePane.indexOf("api-key · Gemini API key"),
    );

    await session.sendKeys("Enter");
    await session.waitForPane(
      (pane) =>
        pane.includes("Sign in with Google (AI Ultra)") &&
        pane.includes("Continue with Google") &&
        pane.includes("Browser didn't return? press tab to paste the callback URL"),
      TIMEOUT,
    );

    const escapes = await session.capturePaneEscapes();
    const prefix = `${google.baseUrl}/o/oauth2/v2/auth?`;
    const urlStart = escapes.indexOf(prefix);
    const urlEnd = escapes.indexOf("\x1b\\", urlStart);
    expect(urlStart).toBeGreaterThanOrEqual(0);
    expect(urlEnd).toBeGreaterThan(urlStart);
    const authUrl = escapes.slice(urlStart, urlEnd);
    const callbackResponse = await fetch(authUrl, { redirect: "follow" });
    expect(callbackResponse.status).toBe(200);

    await session.waitForPane(
      (pane) =>
        pane.includes("Google AI Ultra plan connected (tui-ultra@example.com).") &&
        pane.includes("Switched to Google with gemini-helium."),
      TIMEOUT,
    );
    await session.waitForComposer(TIMEOUT);
    // The terms line links its URL under the host, so a wrapped row never splits it.
    const connectedScrollback = await session.captureFullScrollback();
    expect(connectedScrollback.replace(/\s+/g, " ")).toContain("Unpaid Services Terms: ai.google.dev");
    expect(connectedScrollback).not.toContain("https://ai.google.dev");
    expect(await session.capturePaneEscapes()).toContain("\x1b]8;;https://ai.google.dev/gemini-api/terms#unpaid-services\x1b\\");

    await session.sendText("/provider");
    await session.waitForPane(
      (pane) => pane.includes("google · Google AI Ultra plan · current"),
      TIMEOUT,
    );
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    const afterPane = await session.waitForPane(
      (pane) =>
        pane.includes("plan    · Google AI Ultra plan · tui-ultra@example.com · current") &&
        pane.includes("api-key · Gemini API key") &&
        pane.includes("Sign out on this device: /logout google") &&
        pane.includes("Disconnect Google Account: /logout google --disconnect") &&
        pane.includes("Manage access: https://myaccount.google.com/connections"),
      TIMEOUT,
    );
    expect(afterPane).toContain("plan    · Google AI Ultra plan · tui-ultra@example.com · current");
    expect(afterPane).toContain("Sign out on this device: /logout google");
    expect(afterPane).toContain("Disconnect Google Account: /logout google --disconnect");
    expect(afterPane).toContain("Manage access: https://myaccount.google.com/connections");
    await session.sendKeys("Escape");
    await session.sendKeys("C-u");
    await session.waitForPane((pane) => !pane.includes("plan    · Google AI Ultra plan"), TIMEOUT);

    await session.sendText("/model");
    await session.waitForPane(
      (pane) => pane.includes("Using your Google AI Ultra plan"),
      TIMEOUT,
    );
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("esc close"), TIMEOUT);

    await session.sendText("/logout google --disconnect");
    await session.waitForText("Disconnected your Google Account.", TIMEOUT);
    expect(existsSync(join(home, ".fx", "google-auth.json"))).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const monthlyAllowanceBody = {
  error: { code: "too_many_requests", message: "You have reached your monthly allowance." },
};

/// Answers every model request with the plan's monthly allowance 429 and
/// counts the requests that are not a title.
function startMonthlyAllowanceGemini(retryAfterSeconds: string) {
  let modelRequests = 0;
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      if (request.method === "POST") {
        const body = await request.json();
        const instruction = typeof body.system_instruction === "string" ? body.system_instruction : "";
        if (instruction.includes("Generate a short title")) return textReply(body.model, "int_monthly_title", "Monthly");
        modelRequests += 1;
      }
      return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": retryAfterSeconds } });
    },
  });
  return { server, modelRequests: () => modelRequests };
}

test("fx ask on the Google plan stops at the monthly allowance once, with its reset, the API key, and the help link", async () => {
  const home = createIsolatedTestHome("fx-google-plan-monthly-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "monthly@example.com", sub: "sub-monthly-1" });
  cleanups.push(() => google.stop());

  const gemini = startMonthlyAllowanceGemini("86400");
  const geminiServer = gemini.server;
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const result = await runFx(
    ["ask", "--provider", "google", "--no-save", "Trigger the monthly allowance"],
    {
      cwd: REPO_ROOT,
      env: {
        HOME: home,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        ...google.env,
      },
      timeoutMs: TIMEOUT,
    },
  );

  expect(result.code).not.toBe(0);
  const combined = `${result.stderr}\n${result.stdout}`;
  expect(combined).toContain(
    "Monthly Google AI Ultra plan allowance used up; resets in 1 d. All Gemini models share it. Use a Gemini API key: fx login google --api-key. Help: https://ai.dev/connect",
  );
  expect(combined).not.toContain("Rate limited");
  expect(combined).not.toContain("Switch models");
  expect(combined).not.toContain("one.google.com");
  expect(combined.toLowerCase()).not.toContain("upgrade");
  expect(gemini.modelRequests()).toBe(1);
}, TIMEOUT);

test("direct Google rejects a key-only model on the plan before sending", async () => {
  const home = createIsolatedTestHome("fx-google-plan-model-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "models@example.com", sub: "models" });
  cleanups.push(() => google.stop());
  const gemini = startScriptedGemini([], "unexpected");
  gemini.succeed();
  cleanups.push(() => gemini.stop());
  const env = { HOME: home, ...google.env, FX_TEST_GEMINI_BASE_URL: gemini.baseUrl };
  const login = spawnFxLoginGoogle(env);
  expect((await fetch(await login.urlPromise)).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);
  const result = await runFx(["ask", "--provider", "google", "--model", "gemini-3.8-flash", "--no-save", "hello"], { cwd: home, env, timeoutMs: TIMEOUT });
  expect(gemini.bodies).toHaveLength(0);
  expect(result.code).toBe(1);
  expect(result.stderr).toContain("not available on the Google AI Ultra plan");
}, TIMEOUT);

test("Google diagnostics distinguish the built-in plan list from a verified login", async () => {
  const home = createIsolatedTestHome("fx-google-plan-doctor-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "doctor@example.com", sub: "sub-doctor" });
  cleanups.push(() => google.stop());
  const env = { HOME: home, ...google.env };
  const login = spawnFxLoginGoogle(env);
  expect((await fetch(await login.urlPromise)).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);
  const result = await runFx(["doctor", "auth", "--json"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  const { checks } = JSON.parse(result.stdout);
  expect(checks).toContainEqual(expect.objectContaining({ name: "auth", status: "warn", detail: expect.stringContaining("not verified") }));
  expect(result.stdout).not.toContain("accepted the credential");
  expect(result.stdout).not.toContain("is available");
}, TIMEOUT);

test("fx usage and /usage on the Google plan read the monthly allowance and model shares", async () => {
  const home = createIsolatedTestHome("fx-google-plan-usage-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "usage@example.com", sub: "sub-usage-1" });
  cleanups.push(() => google.stop());

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const usageRequests: Array<{
    method: string;
    path: string;
    authorization: string | null;
    dpop: string | null;
    team: string | null;
    apiKey: string | null;
  }> = [];
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request) {
      const url = new URL(request.url);
      if (url.pathname === "/v1alpha:getUsagePerUserQuota") {
        usageRequests.push({
          method: request.method,
          path: url.pathname,
          authorization: request.headers.get("authorization"),
          dpop: request.headers.get("dpop"),
          team: request.headers.get("x-vercel-ai-gateway-team"),
          apiKey: request.headers.get("x-goog-api-key"),
        });
        return Response.json({
          remainingPercentage: 94.9,
          resetTime: "2027-01-01T08:00:00Z",
          modelUsages: [
            { modelId: "gemini-4-hydrogen", usedPercentage: 30.0 },
            { modelId: "gemini-4-neon", usedPercentage: 70.0 },
          ],
        });
      }
      if (url.pathname === "/v1beta/models") {
        return Response.json({
          models: [{ name: "models/gemini-4-hydrogen", supportedGenerationMethods: ["generateContent"], thinking: true }],
        });
      }
      return new Response("not found", { status: 404 });
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const gatewayHits: string[] = [];
  const gatewayTrap = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    fetch(request) {
      gatewayHits.push(new URL(request.url).pathname);
      return new Response("unexpected gateway hit", { status: 500 });
    },
  });
  cleanups.push(() => gatewayTrap.stop(true));

  const env = {
    HOME: home,
    TZ: "UTC",
    FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
    FX_GATEWAY_BASE_URL: `http://127.0.0.1:${gatewayTrap.port}`,
    FX_AUTO_UPGRADE: "0",
    ...google.env,
  };

  const text = await runFx(["usage"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(text.code).toBe(0);
  expect(text.stderr).toBe("");
  expect(text.stdout).toContain("Usage: Google AI Ultra plan");
  expect(text.stdout).toContain("5.1% used, 94.9% left this month, resets Jan 1, 2027 08:00 UTC");
  expect(text.stdout).toContain("Share of usage by model");
  expect(text.stdout).toContain("gemini-4-neon");
  expect(text.stdout).toContain("70%");
  expect(text.stdout).toContain("gemini-4-hydrogen");
  expect(text.stdout).toContain("30%");
  expect(text.stdout).not.toContain("AI Gateway");
  expect(usageRequests.length).toBeGreaterThanOrEqual(1);
  expect(usageRequests[0]).toEqual({
    method: "GET",
    path: "/v1alpha:getUsagePerUserQuota",
    authorization: "Bearer ya29.fake-access-1",
    dpop: null,
    team: null,
    apiKey: null,
  });
  expect(gatewayHits).toEqual([]);

  const json = await runFx(["usage", "--json"], { cwd: REPO_ROOT, env, timeoutMs: TIMEOUT });
  expect(json.code).toBe(0);
  expect(json.stderr).toBe("");
  const payload = JSON.parse(json.stdout) as Record<string, unknown>;
  expect(payload).toMatchObject({
    kind: "usage",
    schema_version: 2,
    source: "google",
    status: "ready",
    reason: null,
    codex: null,
    grok: null,
    google: {
      remaining_percent: 94.9,
      used_percent: 5.1,
      reset_time: "2027-01-01T08:00:00Z",
      models: [
        { model_id: "gemini-4-neon", used_percent: 70 },
        { model_id: "gemini-4-hydrogen", used_percent: 30 },
      ],
    },
  });
  expect(typeof payload.fetched_at_ms).toBe("number");
  expect(gatewayHits).toEqual([]);

  if (HAS_TMUX) {
    const session = await TmuxSession.create({ width: 120, height: 40, env });
    cleanups.push(() => session.kill());
    await session.waitForComposer(TIMEOUT);
    await session.sendText("/usage");
    const pane = await session.waitForText("5.1% used, 94.9% left this month", TIMEOUT);
    expect(pane).toContain("Usage: Google AI Ultra plan");
    expect(pane).toContain("Share of usage by model");
    expect(pane).toContain("gemini-4-neon");
    expect(pane).toContain("70%");
    expect(pane).toContain("gemini-4-hydrogen");
    expect(pane).toContain("30%");
    expect(pane).toContain("ctrl+r refresh");
    expect(pane).toContain("esc close");
    expect(pane).not.toContain("tab period");
    expect(pane).not.toContain("AI Gateway");
    await session.sendKeys("Escape");
    await session.waitForPane((p) => !p.includes("5.1% used, 94.9% left this month"), TIMEOUT);
    expect(gatewayHits).toEqual([]);
  }
}, TIMEOUT * 2);

test("the Google plan runs gemini-helium by default, at a named effort and with an image", async () => {
  const home = createIsolatedTestHome("fx-google-plan-helium-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "helium@example.com", sub: "sub-helium-1" });
  cleanups.push(() => google.stop());
  const turns: Array<{ path: string; authorization: string | null; body: any }> = [];
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const body = await request.json();
      turns.push({ path: new URL(request.url).pathname, authorization: request.headers.get("authorization"), body });
      return textReply(body.model, "int_plan_helium", "PLAN_HELIUM_OK");
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const png = readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png"));
  writeFileSync(join(home, "logo.png"), png);
  const result = await runFx(["ask", "--effort", "minimal", "--image", "logo.png", "--no-save", "whats this ?"], {
    cwd: home,
    env: { HOME: home, FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`, ...google.env },
    timeoutMs: TIMEOUT,
  });

  if (result.code !== 0) throw new Error(result.stdout + result.stderr);
  expect(result.stdout).toContain("PLAN_HELIUM_OK");
  expect(turns).toHaveLength(1);
  expect(turns[0]!.path).toBe("/v1beta/interactions:createPerUserQuota");
  expect(turns[0]!.authorization?.startsWith("Bearer ")).toBe(true);
  expect(turns[0]!.body.model).toBe("gemini-helium");
  expect(turns[0]!.body.generation_config.thinking_level).toBe("minimal");
  expect(turns[0]!.body.input.at(-1).content).toContainEqual({ type: "image", mime_type: "image/png", data: png.toString("base64") });
}, TIMEOUT);

test("a Google plan without gemini-helium gets an error that names a model it has and how to switch", async () => {
  const home = createIsolatedTestHome("fx-google-plan-no-helium-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "nohelium@example.com", sub: "sub-no-helium-1" });
  cleanups.push(() => google.stop());
  const turns: Array<{ path: string; authorization: string | null; body: any }> = [];
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const body = await request.json();
      turns.push({ path: new URL(request.url).pathname, authorization: request.headers.get("authorization"), body });
      return Response.json({ error: { code: "model_not_found", message: "The specified model was not found." } }, { status: 404 });
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const result = await runFx(["ask", "--no-save", "hello"], {
    cwd: home,
    env: { HOME: home, FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`, ...google.env },
    timeoutMs: TIMEOUT,
  });
  expect(result.code).toBe(1);
  expect(turns.map((turn) => turn.body.model)).toEqual(["gemini-helium"]);
  expect(result.stderr).toContain("The model gemini-helium is not available on this Google account (HTTP 404). Use gemini-4-hydrogen instead: type /model gemini-4-hydrogen,");
}, TIMEOUT);

test("auto-mode safety review on the Google plan route asks gemini-4-hydrogen without a synthetic pending function call", async () => {
  const home = createIsolatedTestHome("fx-google-plan-review-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "review@example.com", sub: "sub-review-1" });
  cleanups.push(() => google.stop());

  const unsignedCalls: string[] = [];
  const reviews: Array<{ path: string; authorization: string | null; body: any }> = [];
  let turn = 0;
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const path = new URL(request.url).pathname;
      if (request.method === "GET") {
        return Response.json({
          models: [{ name: "models/gemini-4-hydrogen", supportedGenerationMethods: ["generateContent"], thinking: true }],
        });
      }
      const body = await request.json();
      const unsigned = unsignedFunctionCallError(body);
      if (unsigned) {
        unsignedCalls.push(unsigned);
        return unsignedFunctionCallResponse(unsigned);
      }
      if (isPermissionReviewRequest(body)) {
        reviews.push({ path, authorization: request.headers.get("authorization"), body });
        return functionCallReply({
          model: body.model,
          id: "int_plan_review_1",
          callId: "call_plan_decision_1",
          name: "permission_decision",
          args: { decision: "clear", rationale: "The user asked for this file." },
        });
      }
      if (typeof body.system_instruction === "string" && body.system_instruction.includes("Generate a short title")) {
        return textReply(body.model, "int_plan_title", "Plan review");
      }
      turn += 1;
      if (turn === 1) {
        return functionCallReply({
          model: body.model,
          id: "int_plan_turn_1",
          callId: "call_plan_shell_1",
          name: "shell",
          args: { action: "run", command: "sh -c 'echo plan-reviewed > proof.txt'" },
          signature: "sig-plan-turn",
        });
      }
      return textReply(body.model, "int_plan_turn_2", "The plan review cleared the command.");
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const result = await runFx(
    ["ask", "--provider", "google", "--permission-mode", "auto", "--no-save", "Create proof.txt"],
    {
      cwd: home,
      env: {
        HOME: home,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        ...google.env,
      },
      timeoutMs: TIMEOUT,
    },
  );

  expect(unsignedCalls).toEqual([]);
  expect(result.code).toBe(0);
  expect(result.stdout).toContain("The plan review cleared the command.");
  expect(readFileSync(join(home, "proof.txt"), "utf8").trim()).toBe("plan-reviewed");

  expect(reviews).toHaveLength(1);
  const review = reviews[0]!;
  expect(review.path).toBe("/v1beta/interactions:createPerUserQuota");
  expect(review.authorization?.startsWith("Bearer ")).toBe(true);
  expect(review.body.model).toBe("gemini-4-hydrogen");
  const { before, call } = pendingCallSteps(review.body);
  expect(before).toBeUndefined();
  expect(call).toBeUndefined();
  expect(JSON.stringify(review.body)).not.toContain("skip_thought_signature_validator");
}, TIMEOUT);

test("after the safety review hits the plan's monthly allowance, fx sends Google no request of its own", async () => {
  const home = createIsolatedTestHome("fx-google-plan-pause-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "pause@example.com", sub: "sub-pause-1" });
  cleanups.push(() => google.stop());

  let reviews = 0;
  let turnRequests = 0;
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      if (request.method === "GET") {
        return Response.json({
          models: [{ name: "models/gemini-4-hydrogen", supportedGenerationMethods: ["generateContent"], thinking: true }],
        });
      }
      const body = await request.json();
      if (isPermissionReviewRequest(body)) {
        reviews += 1;
        return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": "86400" } });
      }
      if (typeof body.system_instruction === "string" && body.system_instruction.includes("Generate a short title")) {
        return textReply(body.model, "int_pause_title", "Pause");
      }
      turnRequests += 1;
      if (turnRequests === 1) {
        return functionCallReply({
          model: body.model,
          id: "int_pause_turn_1",
          callId: "call_pause_shell_1",
          name: "shell",
          args: { action: "run", command: "sh -c 'echo paused > proof.txt'" },
          signature: "sig-pause-turn",
        });
      }
      return textReply(body.model, "int_pause_turn_2", "This step should never reach Google.");
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const result = await runFx(
    ["ask", "--provider", "google", "--permission-mode", "auto", "--no-save", "Create proof.txt"],
    {
      cwd: home,
      env: {
        HOME: home,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        ...google.env,
      },
      timeoutMs: TIMEOUT,
    },
  );

  // The review's 429 pauses the plan, so the turn's next step fails in fx on
  // the same message, and only the person's first request and the review
  // reached Google.
  expect(reviews).toBe(1);
  expect(turnRequests).toBe(1);
  expect(result.code).not.toBe(0);
  const combined = `${result.stderr}\n${result.stdout}`;
  expect(combined).toContain("Monthly Google AI Ultra plan allowance used up; resets in");
  expect(combined).not.toContain("This step should never reach Google.");
  expect(existsSync(join(home, "proof.txt"))).toBe(false);
}, TIMEOUT);

test("fx ask on the Google plan resends a 503 or 504 twice, 2 s and then 4 s later, then stops on its error", async () => {
  const home = createIsolatedTestHome("fx-google-plan-unavailable-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "unavailable@example.com", sub: "sub-unavailable-1" });
  cleanups.push(() => google.stop());

  const sentAtMs: number[] = [];
  const statuses = [503, 504, 503, 503, 503, 503, 503, 503];
  const geminiServer = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      if (request.method === "GET") return Response.json({ models: [] });
      const body = await request.json();
      if (typeof body.system_instruction === "string" && body.system_instruction.includes("Generate a short title")) {
        return textReply(body.model, "int_unavailable_title", "Unavailable");
      }
      const status = statuses[Math.min(sentAtMs.length, statuses.length - 1)]!;
      sentAtMs.push(performance.now());
      const error =
        status === 503
          ? { code: "service_unavailable", message: "Unable to verify your Google AI subscription." }
          : { code: "deadline_exceeded", message: "Deadline exceeded." };
      // A short Retry-After never changes Google's own 2 s and 4 s waits.
      return Response.json({ error }, { status, headers: { "retry-after": "1" } });
    },
  });
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const result = await runFx(["ask", "--provider", "google", "--no-save", "Say hello"], {
    cwd: REPO_ROOT,
    env: {
      HOME: home,
      FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
      // Bounds a run of the old unbounded backoff, so a regression fails on
      // the count instead of the timeout.
      FX_TEST_RECOVERY_RETRY_BUDGET_MS: "20000",
      ...google.env,
    },
    timeoutMs: TIMEOUT,
  });

  expect(sentAtMs).toHaveLength(3);
  const firstWaitMs = sentAtMs[1]! - sentAtMs[0]!;
  const secondWaitMs = sentAtMs[2]! - sentAtMs[1]!;
  expect(firstWaitMs).toBeGreaterThanOrEqual(1_950);
  expect(firstWaitMs).toBeLessThan(3_500);
  expect(secondWaitMs).toBeGreaterThanOrEqual(3_950);
  expect(secondWaitMs).toBeLessThan(5_500);
  expect(result.code).not.toBe(0);
  expect(`${result.stderr}\n${result.stdout}`).toContain("Gemini service error (HTTP 503); please retry.");
}, TIMEOUT);

tmuxTest(
  "TUI on the Google plan stops at the monthly allowance with no retry, offers the API key and no other model, and opens /provider google api-key",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-monthly-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-monthly@example.com", sub: "sub-tui-monthly-1" });
    cleanups.push(() => google.stop());

    // A short Retry-After is Google's default wait, not when the allowance resets.
    const gemini = startMonthlyAllowanceGemini("30");
    const geminiServer = gemini.server;
    cleanups.push(() => geminiServer.stop(true));

    const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 30,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("Trigger the monthly allowance");
    const pane = await session.waitForPane(
      (value) =>
        value.includes("Monthly Google AI Ultra plan allowance used up. What should fx do?") &&
        value.includes("Use a Gemini API key"),
      TIMEOUT,
    );
    expect(pane).toContain("Cancel this turn");
    expect(pane).not.toContain("Switch to another model");
    expect(pane).not.toContain("resets in");
    expect(pane).not.toContain("Out of credits");
    expect(pane).not.toContain("I added credits, retry");
    expect(gemini.modelRequests()).toBe(1);

    // Notices wrap to the pane width, so join the wrapped rows before reading them.
    const scrollback = (await session.captureFullScrollback()).replace(/\n +/g, " ");
    const matches = scrollback.match(/Monthly Google AI Ultra plan allowance used up\. All Gemini models share it/g) ?? [];
    expect(matches).toHaveLength(1);
    expect(scrollback).not.toContain("/model");
    expect(scrollback).not.toContain("Rate limited");
    // The wrap can fall after the slash of /provider, which the join above turns into "/ provider".
    expect(scrollback).toMatch(/Use a Gemini API key: \/ ?provider google api-key/);

    await session.sendKeys("1");
    const keyPane = await session.waitForPane(
      (value) => value.includes("/provider google api-key") && value.includes("enter save"),
      TIMEOUT,
    );
    expect(keyPane).toContain("Paste or type a key");
    expect(gemini.modelRequests()).toBe(1);

    // The prompt went back to the composer for the person to send again, and
    // Esc on the key field gives it back. The composer is the last of the
    // rows that start like it, below the sent prompt's.
    await session.sendKeys("Escape");
    await session.waitForPane(
      (value) => !value.includes("enter save") && composerRow(value) === "┃ Trigger the monthly allowance",
      TIMEOUT,
    );
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const ALLOWANCE_PROMPT = "Answer after the allowance runs out";

/// Starts fx on the Google plan, sends a prompt that gets the monthly
/// allowance 429, and waits for the allowance question. `env` adds to fx's
/// environment, such as a second instance, `beforePrompt` runs on the
/// session before the prompt goes, and `gatewayOptions` shape the fake AI
/// Gateway, such as its model list.
async function startAtMonthlyAllowance(
  retryAfter: string,
  env: Record<string, string> = {},
  beforePrompt?: (session: TmuxSession) => Promise<void>,
  gatewayOptions: FakeGatewayOptions = {},
) {
  const home = createIsolatedTestHome("fx-google-allowance-switch-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const stderrPath = join(home, "stderr.log");
  writeFileSync(stderrPath, "");
  const gateway = startFakeGateway([fakeGatewayFinalText("GATEWAY_AFTER_ALLOWANCE")], gatewayOptions);
  cleanups.push(() => gateway.stop());
  const google = startFakeGoogleOAuth({ email: "allowance-switch@example.com", sub: "sub-allowance-switch-1" });
  cleanups.push(() => google.stop());
  const gemini = startMonthlyAllowanceGemini(retryAfter);
  const geminiServer = gemini.server;
  cleanups.push(() => geminiServer.stop(true));

  const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
  expect((await login.closePromise).code).toBe(0);

  const session = await TmuxSession.create({
    cmd: shellQuote(FX_BIN),
    env: {
      HOME: home,
      AI_GATEWAY_API_KEY: "test-gateway-key",
      VERCEL_OIDC_TOKEN: undefined,
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
      FX_AUTO_UPGRADE: "0",
      ...google.env,
      ...env,
    },
    stderrPath,
    width: 110,
    height: 30,
  });
  cleanups.push(() => session.kill());

  await session.waitForComposer(TIMEOUT);
  if (beforePrompt) await beforePrompt(session);
  await session.sendText(ALLOWANCE_PROMPT);
  const question = await session.waitForPane(
    (value) => value.includes("Monthly Google AI Ultra plan allowance used up. What should fx do?"),
    TIMEOUT,
  );
  expect(question).toContain("Switch provider");
  expect(question).not.toContain("Switch to another model");
  expect(gemini.modelRequests()).toBe(1);
  return { session, gateway, gemini, stderrPath };
}

/// Picks AI Gateway with the environment's key in the open provider picker,
/// then checks that the switch handed the waiting prompt back, that Enter
/// sends it to AI Gateway once, and that Google got nothing after the first.
async function switchToGatewayAndSendAgain(run: Awaited<ReturnType<typeof startAtMonthlyAllowance>>): Promise<void> {
  const { session, gateway, gemini, stderrPath } = run;
  await session.waitForPane((value) => value.includes("vercel") && value.includes("codex"), TIMEOUT);
  await session.sendLiteral("vercel api-key");
  await session.waitForText("/provider vercel api-key", TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("env · AI_GATEWAY_API_KEY", TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("Switched to", TIMEOUT);
  await session.waitForPane((value) => composerRow(value).includes(ALLOWANCE_PROMPT), TIMEOUT);
  await session.sendKeys("Enter");
  await session.waitForText("GATEWAY_AFTER_ALLOWANCE", TIMEOUT);

  const scrollback = await session.captureFullScrollback();
  expect(scrollback).not.toContain("Provider switching is unavailable");
  expect(gemini.modelRequests()).toBe(1);
  expect(gateway.requests.filter((request) => request.body.includes(ALLOWANCE_PROMPT))).toHaveLength(1);
  expect(readFileSync(stderrPath, "utf8")).toBe("");
}

// The plan's allowance covers every Gemini model, so the way out is another
// provider: "Switch provider" opens /provider while the request waits, and the
// switch ends the wait with the prompt back. Google gets nothing more.
for (const retryAfter of ["30", "86400"] as const) {
  tmuxTest(
    `TUI on the Google plan: Switch provider at the monthly allowance (Retry-After ${retryAfter}) sends the prompt to AI Gateway alone`,
    async () => {
      const run = await startAtMonthlyAllowance(retryAfter);
      // The second choice: API key, another provider, cancel.
      await run.session.sendKeys("2");
      await switchToGatewayAndSendAgain(run);
    },
    90_000,
  );
}

// Closing the picker leaves the wait as it was. Enter on the empty composer
// then has nothing to continue, since the allowance wait takes no resend, so
// /provider still opens and switches.
tmuxTest(
  "TUI on the Google plan: after the provider picker closes at the monthly allowance, Enter on an empty composer leaves /provider able to switch",
  async () => {
    const run = await startAtMonthlyAllowance("86400");
    await run.session.sendKeys("2");
    await run.session.waitForPane((value) => value.includes("vercel") && value.includes("codex"), TIMEOUT);
    await run.session.sendKeys("Escape");
    await run.session.sendKeys("C-u");
    await run.session.sendKeys("Enter");
    await run.session.sendText("/provider");
    await switchToGatewayAndSendAgain(run);
  },
  90_000,
);

// Esc ends the allowance wait, as it ends every wait for the user, and
// nothing goes to Google or to AI Gateway.
tmuxTest(
  "TUI on the Google plan: Esc on the allowance question ends the wait with no request to Google or AI Gateway",
  async () => {
    const run = await startAtMonthlyAllowance("86400");
    await run.session.sendKeys("Escape");
    await run.session.waitForPane((value) => !value.includes("Usage limit reached"), TIMEOUT);
    await run.session.waitForComposer(TIMEOUT);
    expect(run.gemini.modelRequests()).toBe(1);
    expect(run.gateway.requests).toHaveLength(0);
    expect(readFileSync(run.stderrPath, "utf8")).toBe("");
  },
  90_000,
);

// With the question answered by "Switch provider" and the picker closed, the
// wait stays, and Esc on the composer ends it.
tmuxTest(
  "TUI on the Google plan: after the provider picker closes at the monthly allowance, Esc on the composer ends the wait with no request",
  async () => {
    const run = await startAtMonthlyAllowance("86400");
    await run.session.sendKeys("2");
    await run.session.waitForPane((value) => value.includes("vercel") && value.includes("codex"), TIMEOUT);
    await run.session.sendKeys("Escape");
    await run.session.sendKeys("C-u");
    await run.session.waitForPane((value) => value.includes("Usage limit reached") && composerRow(value) === "┃", TIMEOUT);
    await run.session.sendKeys("Escape");
    await run.session.waitForPane((value) => !value.includes("Usage limit reached"), TIMEOUT);
    await run.session.waitForComposer(TIMEOUT);
    expect(run.gemini.modelRequests()).toBe(1);
    expect(run.gateway.requests).toHaveLength(0);
    expect(readFileSync(run.stderrPath, "utf8")).toBe("");
  },
  90_000,
);

// A composer of blanks sends nothing either, so its Enter leaves /provider
// open to a switch too.
tmuxTest(
  "TUI on the Google plan: Enter on a composer of blanks at the monthly allowance sends nothing, and /provider still switches after it",
  async () => {
    const run = await startAtMonthlyAllowance("86400");
    await run.session.sendKeys("2");
    await run.session.waitForPane((value) => value.includes("vercel") && value.includes("codex"), TIMEOUT);
    await run.session.sendKeys("Escape");
    await run.session.sendKeys("C-u");
    await run.session.sendLiteral("   ");
    await run.session.sendKeys("Enter");
    // No Ctrl+U: the Enter leaves no blanks in front of the command, so the
    // composer reads exactly "/provider".
    await run.session.sendLiteral("/provider");
    await run.session.waitForPane((value) => composerRow(value) === "┃ /provider", TIMEOUT);
    await run.session.sendKeys("Enter");
    await switchToGatewayAndSendAgain(run);
  },
  90_000,
);

// A second instance's request waits and ends on a switch as the first's does.
tmuxTest(
  "TUI on the Google plan: Switch provider at the monthly allowance in a second instance hands its prompt back and sends it to AI Gateway alone",
  async () => {
    const run = await startAtMonthlyAllowance("86400", { FX_TEST_INSTANCES: "2" }, async (session) => {
      // Ctrl+X lists the open instances; the second is below the first.
      await session.waitForText("fx 1/2", TIMEOUT);
      await session.sendKeys("C-x");
      await session.waitForPane((value) => value.includes("fx 2"), TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("fx 2/2", TIMEOUT);
    });
    await run.session.sendKeys("2");
    await switchToGatewayAndSendAgain(run);
  },
  90_000,
);

// A switch is for the instance that asked for it. One still preparing when
// the person moves to another instance is cancelled, with a notice on the
// screen that asked, and its wait stays open for another /provider; it never
// lands on the instance shown next.
tmuxTest(
  "TUI on the Google plan: a provider switch still preparing when the person leaves its instance is cancelled there, and the next /provider switches",
  async () => {
    const enterSecond = async (session: TmuxSession) => {
      await session.sendKeys("C-x");
      await session.waitForPane((value) => value.includes("fx 2"), TIMEOUT);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("fx 2/2", TIMEOUT);
    };
    // AI Gateway's model list, held once armed: the switch prepares until the
    // test lets it go.
    let armed = false;
    let listAsked!: () => void;
    const asked = new Promise<void>((resolve) => (listAsked = resolve));
    let releaseList!: () => void;
    const released = new Promise<void>((resolve) => (releaseList = resolve));
    const run = await startAtMonthlyAllowance(
      "86400",
      { FX_TEST_INSTANCES: "2" },
      async (session) => {
        await session.waitForText("fx 1/2", TIMEOUT);
        await enterSecond(session);
      },
      {
        models: async () => {
          if (armed) {
            armed = false;
            listAsked();
            await released;
          }
          return [{ id: "openai/gpt-5", type: "language", tags: ["tool-use"] }];
        },
      },
    );
    const { session } = run;
    try {
      await session.sendKeys("2");
      await session.waitForPane((value) => value.includes("vercel") && value.includes("codex"), TIMEOUT);
      await session.sendLiteral("vercel api-key");
      await session.waitForText("/provider vercel api-key", TIMEOUT);
      await session.sendKeys("Enter");
      await session.waitForText("env · AI_GATEWAY_API_KEY", TIMEOUT);
      armed = true;
      await session.sendKeys("Enter");
      await asked;
      // To the first instance while the second's switch still prepares.
      await session.sendKeys("C-x");
      await session.waitForPane((value) => value.includes("fx 2"), TIMEOUT);
      await session.sendKeys("Up");
      await session.sendKeys("Enter");
      await session.waitForText("fx 1/2", TIMEOUT);
      releaseList();
      await session.waitForComposer(TIMEOUT);
      await enterSecond(session);
      await session.waitForText("Provider not changed: you left this chat before the switch finished.", TIMEOUT);
      const firstLeft = await session.captureFullScrollback();
      expect(firstLeft).not.toContain("Switched to");
      // The second instance's request still waits, so /provider switches it.
      await session.sendText("/provider");
      await switchToGatewayAndSendAgain(run);
    } finally {
      releaseList();
    }
  },
  90_000,
);

// The last case's draft reads as a `/provider` line itself, so no image
// goes before it. Enter and Ctrl+U reach fx in one write, so the edit lands
// before the tick that sees the save end: a Gemini key save only writes the
// profile, and nothing else holds it.
for (const { close, draft, image: withImage } of [
  { close: "Esc", draft: "KEY_PROMPT_DRAFT keep me", image: true },
  { close: "a saved key", draft: "KEY_PROMPT_DRAFT keep me", image: true },
  { close: "an edit that removes the line while the key saves", draft: "/provider vercel", image: false },
] as const) {
  tmuxTest(
    `TUI: a subagent's Gemini API key prompt sets main's draft aside, ${withImage ? "text and image" : "a /provider line"}, and ${close} gives it back`,
    async () => {
      const home = createIsolatedTestHome("fx-google-tui-subagent-key-");
      cleanups.push(() => cleanupIsolatedTestHome(home));
      const stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const gateway = startFakeGateway([]);
      cleanups.push(() => gateway.stop());
      const google = startFakeGoogleOAuth({ email: "tui-subagent-key@example.com", sub: "sub-tui-subagent-key-1" });
      cleanups.push(() => google.stop());

      // Main starts the subagent, which hits the plan's monthly allowance
      // once the person's draft is in the composer.
      let releaseChild!: () => void;
      const childWaits = new Promise<void>((resolve) => (releaseChild = resolve));
      let childRequests = 0;
      const geminiServer = Bun.serve({
        port: 0,
        hostname: "127.0.0.1",
        async fetch(request) {
          if (request.method !== "POST") return Response.json({ models: [] });
          const body = await request.json();
          const instruction = typeof body.system_instruction === "string" ? body.system_instruction : "";
          if (instruction.includes("Generate a short title")) return textReply(body.model, "int_key_title", "Key");
          const sent = JSON.stringify(body);
          if (sent.includes("KEY_PROMPT_TASK")) {
            if (sent.includes("call_key_prompt")) return textReply(body.model, "int_key_main_done", "KEY_PROMPT_MAIN_DONE");
            return functionCallReply({
              model: body.model,
              id: "int_key_main",
              callId: "call_key_prompt",
              name: "subagent",
              args: { request: { action: "message", agent: "payer", message: "KEY_PROMPT_CHILD" } },
            });
          }
          childRequests += 1;
          await childWaits;
          return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": "30" } });
        },
      });
      cleanups.push(() => geminiServer.stop(true));

      const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
      expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
      expect((await login.closePromise).code).toBe(0);

      const session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "test-gateway-key",
          VERCEL_OIDC_TOKEN: undefined,
          // The saved key goes to the profile file, never a real keychain.
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
          FX_AUTO_UPGRADE: "0",
          ...google.env,
        },
        stderrPath,
        width: 110,
        height: 34,
      });
      cleanups.push(() => session.kill());

      await session.waitForComposer(TIMEOUT);
      await session.sendText("KEY_PROMPT_TASK start payer");
      await session.waitForText("KEY_PROMPT_MAIN_DONE", TIMEOUT);
      if (withImage) {
        const image = join(home, "key-draft.png");
        cpSync(join(import.meta.dir, "fixtures", "favicon.png"), image);
        await session.sendText(`/image ${image}`);
        await session.waitForText("attached image: key-draft.png", TIMEOUT);
      }
      await session.sendLiteralText(draft);
      await session.waitForPane((value) => composerRow(value).includes(draft) && (!withImage || value.includes("[Image 1]")), TIMEOUT);
      releaseChild();
      await session.waitForPane((value) => value.includes("payer asks"), TIMEOUT);
      await session.sendKeys("C-x");

      const card = await session.waitForPane((value) => value.includes("Use a Gemini API key"), TIMEOUT);
      // The option's description wraps, so join its rows before reading it.
      expect(card.replace(/\s+/g, " ")).toContain("with your message kept in the composer");
      await session.sendKeys(card.match(/(\d)\) Use a Gemini API key/)?.[1] ?? "1");
      // The prompt's line borrows the composer while the key field is open.
      const keyPane = await session.waitForPane(
        (value) => /^┃ \/provider google api-key\s*$/m.test(value) && value.includes("enter save"),
        TIMEOUT,
      );
      if (withImage) {
        expect(keyPane).not.toContain("KEY_PROMPT_DRAFT");
      } else {
        expect(keyPane).not.toContain(draft);
      }
      expect(keyPane).not.toContain("[Image 1]");

      if (close === "Esc") {
        await session.sendKeys("Escape");
      } else {
        await session.sendLiteralText("AIza-e2e-subagent-key-0001");
        if (close === "a saved key") await session.sendKeys("Enter");
        else await session.sendHexBytes(["0d", "15"]);
        await session.waitForText("Gemini API key saved.", TIMEOUT);
        expect(readFileSync(join(home, ".fx", "gemini-api-key"), "utf8")).toBe("AIza-e2e-subagent-key-0001");
      }
      const after = await session.waitForPane(
        (value) =>
          !value.includes("enter save") && (withImage ? composerRow(value).includes(draft) : composerRow(value) === `┃ ${draft}`),
        TIMEOUT,
      );
      expect(after).not.toContain("/provider google api-key");
      if (withImage) {
        expect(after).toContain("[Image 1]");
        expect(after.match(/KEY_PROMPT_DRAFT/g) ?? []).toHaveLength(1);
      } else {
        // The wait above starts once the save's notice shows, and the save's
        // end retires the key column in that tick, so the draft outlived it.
        expect(after.split(draft)).toHaveLength(2);
      }
      expect(childRequests).toBe(1);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

// The agent list's rows, main first, and which one is highlighted (bold).
function agentListRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const plain = line.replace(/\x1b\[[0-9;]*m/g, "");
    const row = /^ {2}(?:(main)|(?:[\u2502 ] )?[\u251c\u2514] (\S+)) {2,}\S/.exec(plain);
    if (row) rows.push({ name: (row[1] ?? row[2])!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

// Shows main again through the agent list: Ctrl+X opens it, each Up shows
// the row above, and Enter keeps main, whose row comes first.
async function showMainFromAgentList(session: TmuxSession, cardOpen = false) {
  await session.sendKeys("C-x");
  await session.waitForPane((value) => value.includes("enter switch"), TIMEOUT);
  const deadline = Date.now() + TIMEOUT;
  for (;;) {
    const rows = agentListRows(await session.capturePaneEscapes());
    const selected = rows.find((row) => row.selected)?.name;
    if (selected === "main") break;
    if (Date.now() > deadline) throw new Error(`the agent list never highlighted main: ${JSON.stringify(rows)}`);
    if (selected !== undefined) await session.sendKeys("Up");
    // Reads the list again once it has drawn the move.
    const before = JSON.stringify(rows);
    while (JSON.stringify(agentListRows(await session.capturePaneEscapes())) === before && Date.now() < deadline) await Bun.sleep(25);
  }
  await session.sendKeys("Enter");
  await session.waitForPane(
    (value) =>
      !value.includes("enter switch") &&
      (cardOpen
        ? // The card's hint row replaces the status row, so the agent label
          // is hidden while the card waits on main.
          value.includes("What should fx do?") &&
          value.includes("Open reviewer's screen") &&
          /reviewer asks\s*$/m.test(value)
        : /main · ctrl\+x\s*$/m.test(value)),
    TIMEOUT,
  );
}

// A second subagent's card covers a subagent's Gemini key field that still
// takes keys. Its "Open screen" switches agents and its "Change model" opens a
// picker over the composer: either closes the field as the sign-in picker's
// own close does, which traces it and drops a prompt that waits for the
// sign-in, and main gets back the draft the key prompt set aside.
for (const choice of ["Open reviewer's screen", "Change model"] as const) {
  tmuxTest(
    `TUI: a subagent's card over an open Gemini key field, then ${choice}, closes the field as the sign-in picker does and gives main's draft back`,
    async () => {
      const home = createIsolatedTestHome("fx-google-tui-key-card-");
      cleanups.push(() => cleanupIsolatedTestHome(home));
      const stderrPath = join(home, "stderr.log");
      writeFileSync(stderrPath, "");
      const tracePath = join(home, "trace.log");
      const gateway = startFakeGateway([]);
      cleanups.push(() => gateway.stop());
      const google = startFakeGoogleOAuth({ email: "tui-key-card@example.com", sub: "sub-tui-key-card-1" });
      cleanups.push(() => google.stop());

      // Main starts payer and reviewer, which each wait for the test: payer
      // hits the plan's monthly allowance, and reviewer's 400 shows its card.
      let releasePayer!: () => void;
      const payerWaits = new Promise<void>((resolve) => (releasePayer = resolve));
      let releaseReviewer!: () => void;
      const reviewerWaits = new Promise<void>((resolve) => (releaseReviewer = resolve));
      const childRequests: string[] = [];
      const geminiServer = Bun.serve({
        port: 0,
        hostname: "127.0.0.1",
        async fetch(request) {
          if (request.method !== "POST") return Response.json({ models: [] });
          const body = await request.json();
          const instruction = typeof body.system_instruction === "string" ? body.system_instruction : "";
          if (instruction.includes("Generate a short title")) return textReply(body.model, "int_card_title", "Key");
          const sent = JSON.stringify(body);
          if (sent.includes("KEY_CARD_TASK")) {
            if (sent.includes("call_card_reviewer")) return textReply(body.model, "int_card_done", "KEY_CARD_MAIN_DONE");
            const [id, callId, agent, message] = sent.includes("call_card_payer")
              ? ["int_card_reviewer", "call_card_reviewer", "reviewer", "KEY_CARD_REVIEWER"]
              : ["int_card_payer", "call_card_payer", "payer", "KEY_CARD_PAYER"];
            return functionCallReply({ model: body.model, id, callId, name: "subagent", args: { request: { action: "message", agent, message } } });
          }
          if (sent.includes("KEY_CARD_REVIEWER")) {
            childRequests.push("reviewer");
            await reviewerWaits;
            return Response.json(
              { error: { code: 400, message: "Request contains an invalid argument.", status: "INVALID_ARGUMENT" } },
              { status: 400 },
            );
          }
          childRequests.push("payer");
          await payerWaits;
          return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": "30" } });
        },
      });
      cleanups.push(() => geminiServer.stop(true));

      const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
      expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
      expect((await login.closePromise).code).toBe(0);

      const session = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        env: {
          HOME: home,
          AI_GATEWAY_API_KEY: "test-gateway-key",
          VERCEL_OIDC_TOKEN: undefined,
          // A key that saved by mistake goes to the profile file, never a real keychain.
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_PERMISSION_MODE: "full-access",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "input",
          FX_AUTO_UPGRADE: "0",
          ...google.env,
        },
        stderrPath,
        width: 120,
        height: 40,
      });
      cleanups.push(() => session.kill());
      const traceText = () => (existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "");
      const key = "AIza-e2e-key-card-0001";
      const draft = "KEY_CARD_DRAFT keep me";

      await session.waitForComposer(TIMEOUT);
      await session.sendText("KEY_CARD_TASK start payer and reviewer");
      await session.waitForText("KEY_CARD_MAIN_DONE", TIMEOUT);
      await session.waitForPane(() => childRequests.length === 2, TIMEOUT);
      await session.sendLiteralText(draft);
      await session.waitForPane((value) => composerRow(value) === `┃ ${draft}`, TIMEOUT);

      releasePayer();
      await session.waitForPane((value) => value.includes("payer asks"), TIMEOUT);
      await session.sendKeys("C-x");
      const payerCard = await session.waitForPane((value) => value.includes("Use a Gemini API key"), TIMEOUT);
      await session.sendKeys(payerCard.match(/(\d)\) Use a Gemini API key/)?.[1] ?? "1");
      await session.waitForPane((value) => /^┃ \/provider google api-key\s*$/m.test(value) && value.includes("enter save"), TIMEOUT);
      await session.sendLiteralText(key);
      await session.waitForPane((value) => value.includes("•".repeat(key.length)), TIMEOUT);

      releaseReviewer();
      await session.waitForPane((value) => value.includes("reviewer asks"), TIMEOUT);
      await session.sendKeys("C-x");
      const reviewerCard = await session.waitForPane(
        (value) => value.includes("Open reviewer's screen") && value.includes("Change model"),
        TIMEOUT,
      );
      const digit = reviewerCard.match(choice === "Change model" ? /(\d)\) Change model/ : /(\d)\) Open reviewer's screen/)?.[1];
      expect(digit).toBeDefined();
      await session.sendKeys(digit!);

      if (choice === "Open reviewer's screen") {
        // Reviewer's own screen: its prompt and its error, which Esc ends.
        await session.waitForPane(
          (value) => value.includes("┃ KEY_CARD_REVIEWER") && value.includes("rejected this request · press Esc"),
          TIMEOUT,
        );
        expect(traceText()).toContain("auth picker closed reason=agent_switched stage=api_key");
        // Keys typed on reviewer's screen reach its own composer.
        await session.sendLiteralText("Y");
        const reviewerPane = await session.waitForPane((value) => composerRow(value) === "┃ Y", TIMEOUT);
        expect(reviewerPane).not.toContain("enter save");
        await session.sendKeys("BSpace");
        await session.waitForPane((value) => composerRow(value) === "┃", TIMEOUT);
        await showMainFromAgentList(session, false);
      } else {
        await session.waitForPane((value) => /^┃ \/model\s*$/m.test(value), TIMEOUT);
        expect(traceText()).toContain("auth picker closed reason=card_model_picker stage=api_key");
        await session.sendKeys("Escape");
      }
      // Main's turn still waits on reviewer, held behind the restored draft
      // until Ctrl+X pulls it up; Esc ends the turn and keeps the draft.
      await session.waitForPane((value) => value.includes("reviewer asks") || value.includes("Open reviewer's screen"), TIMEOUT);
      if (!(await session.capturePane()).includes("Open reviewer's screen")) await session.sendKeys("C-x");
      await session.waitForPane((value) => value.includes("Open reviewer's screen"), TIMEOUT);
      await session.sendKeys("Escape");
      const after = await session.waitForPane(
        (value) => !value.includes("Open reviewer's screen") && composerRow(value) === `┃ ${draft}`,
        TIMEOUT,
      );
      expect(after).not.toContain("/provider google api-key");
      expect(traceText()).not.toContain("picker=google_api_key");
      expect(existsSync(join(home, ".fx", "gemini-api-key"))).toBe(false);
      expect(await session.captureFullScrollback()).not.toContain(key);
      expect(traceText()).not.toContain(key);
      expect(readFileSync(stderrPath, "utf8")).toBe("");
    },
    60_000,
  );
}

// The key field takes every key while the composer shows it, so it shows
// under main's running turn too, with the hint that names its keys.
tmuxTest(
  "TUI: a subagent's Gemini API key prompt shows its masked field under main's running turn, and Esc closes it without stopping the turn",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-held-turn-key-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    const tapePath = join(home, "held-turn-key.fxtape");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-held-turn-key@example.com", sub: "sub-tui-held-turn-key-1" });
    cleanups.push(() => google.stop());
    const typedKey = "AIza-held-turn-key-0001";

    // Main starts the subagent, then main's next request waits for the test,
    // so main's turn runs while the subagent hits the plan's allowance.
    let releaseMain!: () => void;
    const mainWaits = new Promise<void>((resolve) => (releaseMain = resolve));
    cleanups.push(() => releaseMain());
    let mainHeld!: () => void;
    const mainIsHeld = new Promise<void>((resolve) => (mainHeld = resolve));
    let childRequests = 0;
    const geminiServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        if (request.method !== "POST") return Response.json({ models: [] });
        const body = await request.json();
        const instruction = typeof body.system_instruction === "string" ? body.system_instruction : "";
        if (instruction.includes("Generate a short title")) return textReply(body.model, "int_held_title", "Held");
        const sent = JSON.stringify(body);
        if (sent.includes("HELD_TURN_TASK")) {
          if (sent.includes("call_held_turn")) {
            mainHeld();
            await mainWaits;
            return textReply(body.model, "int_held_main_done", "HELD_TURN_MAIN_DONE");
          }
          return functionCallReply({
            model: body.model,
            id: "int_held_main",
            callId: "call_held_turn",
            name: "subagent",
            args: { request: { action: "message", agent: "payer", message: "HELD_TURN_CHILD" } },
          });
        }
        childRequests += 1;
        await mainIsHeld;
        return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": "30" } });
      },
    });
    cleanups.push(() => geminiServer.stop(true));

    const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        // Esc on the field saves no key; a save would go to the profile file.
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        FX_AUTO_UPGRADE: "0",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "auth,input,prompt",
        // Output only: the tape holds what fx draws, never the typed key.
        FX_RECORD: tapePath,
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 34,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("HELD_TURN_TASK start payer");
    await mainIsHeld;

    const card = await session.waitForPane((value) => value.includes("Use a Gemini API key"), TIMEOUT);
    await session.sendKeys(card.match(/(\d)\) Use a Gemini API key/)?.[1] ?? "1");
    // The column draws the field under the line, and the hint row names its
    // keys, while main's turn still runs.
    const keyPane = await session.waitForPane(
      (value) => /^┃ \/provider google api-key\s*$/m.test(value) && value.includes("enter save"),
      TIMEOUT,
    );
    expect(keyPane).toContain("Paste or type a key");

    await session.sendLiteralText(typedKey);
    const typedPane = await session.waitForPane(
      (value) => value.includes("\u2022".repeat(typedKey.length)) && value.includes("enter save"),
      TIMEOUT,
    );
    expect(typedPane).not.toContain(typedKey);
    // The typed bytes went to the field, so the line above it is unchanged.
    expect(typedPane).toMatch(/^┃ \/provider google api-key\s*$/m);

    // One Esc closes the field, as its hint says, and leaves main's turn.
    await session.sendKeys("Escape");
    const closed = await session.waitForPane(
      (value) => !value.includes("enter save") && !value.includes("/provider google api-key"),
      TIMEOUT,
    );
    expect(closed).not.toContain("\u2022".repeat(typedKey.length));
    releaseMain();
    await session.waitForText("HELD_TURN_MAIN_DONE", TIMEOUT);
    expect(existsSync(join(home, ".fx", "gemini-api-key"))).toBe(false);
    expect(childRequests).toBe(1);

    const pane = await session.capturePane();
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    expect(pane).not.toContain(typedKey);
    expect(readFileSync(tracePath, "utf8")).not.toContain(typedKey);
    expect(tapeHoldsText(tapePath, typedKey)).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

const KEY_FIELD_TYPING_NOTE = "Typing not added while a sign-in field is open";
const KEY_FIELD_PASTE_NOTE = "Paste not added while a sign-in field is open; paste again";

// The full transcript hides a key field whose line holds the composer, so
// fx drops what is typed or pasted there and says so on the transcript's
// footer (RULES D9), never with the key's text (RULES S3).
tmuxTest(
  "TUI: keys and pastes a subagent's Gemini key field drops under the full transcript show their note on its footer",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-transcript-key-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    const tapePath = join(home, "transcript-key.fxtape");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-transcript-key@example.com", sub: "sub-tui-transcript-key-1" });
    cleanups.push(() => google.stop());
    const typedKey = "AIzaTRANSCRIPTTYPEDKEY";
    const pastedKey = "AIzaTRANSCRIPTPASTEDKEY";

    // Main starts the subagent, then main's next request waits for the test,
    // so the subagent asks for its key under main's running turn.
    let releaseMain!: () => void;
    const mainWaits = new Promise<void>((resolve) => (releaseMain = resolve));
    cleanups.push(() => releaseMain());
    let mainHeld!: () => void;
    const mainIsHeld = new Promise<void>((resolve) => (mainHeld = resolve));
    const geminiServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      async fetch(request) {
        if (request.method !== "POST") return Response.json({ models: [] });
        const body = await request.json();
        const instruction = typeof body.system_instruction === "string" ? body.system_instruction : "";
        if (instruction.includes("Generate a short title")) return textReply(body.model, "int_tk_title", "Key");
        const sent = JSON.stringify(body);
        if (sent.includes("TRANSCRIPT_KEY_TASK")) {
          if (sent.includes("call_transcript_key")) {
            mainHeld();
            await mainWaits;
            return textReply(body.model, "int_tk_main_done", "TRANSCRIPT_KEY_MAIN_DONE");
          }
          return functionCallReply({
            model: body.model,
            id: "int_tk_main",
            callId: "call_transcript_key",
            name: "subagent",
            args: { request: { action: "message", agent: "payer", message: "TRANSCRIPT_KEY_CHILD" } },
          });
        }
        await mainIsHeld;
        return Response.json(monthlyAllowanceBody, { status: 429, headers: { "retry-after": "30" } });
      },
    });
    cleanups.push(() => geminiServer.stop(true));

    const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        FX_AUTO_UPGRADE: "0",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "auth,input,ui",
        FX_RECORD: tapePath,
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 34,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("TRANSCRIPT_KEY_TASK start payer");
    await mainIsHeld;
    const card = await session.waitForPane((value) => value.includes("Use a Gemini API key"), TIMEOUT);
    const choice = card.match(/(\d)\) Use a Gemini API key/)?.[1] ?? "1";

    // A shown key field takes every key, Ctrl+O too. The field opens once
    // the child's worker reads the answer, so Ctrl+O right behind the
    // answer opens the full transcript first, and the field opens under it.
    await session.sendHexBytes([Buffer.from(choice).toString("hex"), "0f"]);
    await session.waitForPane((value) => value.includes(FULL_TRANSCRIPT_FOOTER), TIMEOUT);
    const footerRow = (pane: string) => pane.trimEnd().split("\n").at(-1) ?? "";
    const footerSays = (note: string) =>
      session.waitForPane((value) => {
        const row = footerRow(value);
        return row.includes(FULL_TRANSCRIPT_FOOTER) && row.includes(note);
      }, TIMEOUT);

    // Each typed key, edit, and paste that the hidden field drops says so on
    // the transcript's footer; a newer note takes the older one's place.
    await session.sendLiteralText(typedKey);
    await fileHolds(tracePath, "composer key dropped kind=byte reason=key_field_takes_keys");
    expect(await session.capturePane()).not.toContain("enter save");
    await footerSays(KEY_FIELD_TYPING_NOTE);
    await session.sendHexBytes(["16"]);
    await footerSays(KEY_FIELD_PASTE_NOTE);
    await session.sendHexBytes(["1b", "7f"]);
    await footerSays(KEY_FIELD_TYPING_NOTE);
    await session.pasteText(pastedKey);
    const pasted = await footerSays(KEY_FIELD_PASTE_NOTE);
    expect(pasted).not.toContain(typedKey);
    expect(pasted).not.toContain(pastedKey);

    // Ctrl+O closes the transcript, and the field shows again, empty.
    await session.sendHexBytes(["0f"]);
    const shownAgain = await session.waitForPane(
      (value) => !value.includes(FULL_TRANSCRIPT_FOOTER) && value.includes("enter save") && value.includes("Paste or type a key"),
      TIMEOUT,
    );
    expect(shownAgain).toMatch(/^┃ \/provider google api-key\s*$/m);
    expect(shownAgain).not.toContain("\u2022\u2022");

    await session.sendKeys("Escape");
    await session.waitForPane((value) => !value.includes("enter save"), TIMEOUT);
    releaseMain();
    await session.waitForText("TRANSCRIPT_KEY_MAIN_DONE", TIMEOUT);
    await session.sendText("/quit");
    await session.waitForSessionEnd(TIMEOUT);
    const trace = readFileSync(tracePath, "utf8");
    expect(trace).toContain("composer key dropped kind=byte reason=key_field_takes_keys");
    expect(trace).toContain("composer paste dropped");
    for (const secret of [typedKey, pastedKey]) {
      expect(trace).not.toContain(secret);
      expect(tapeHoldsText(tapePath, secret)).toBe(false);
    }
    expect(existsSync(join(home, ".fx", "gemini-api-key"))).toBe(false);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// A turn that does not wait for the sign-in hides the sign-in picker
// (`composer_menu.SignInPicker.place`), so a key typed under it goes to the
// composer, never to the hidden code entry, and the entry shows again with
// the turn's end.
tmuxTest(
  "TUI: a key typed under a turn that a child's report starts goes to the composer, not the hidden Google code entry, which shows again after the turn",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-hidden-code-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const google = startFakeGoogleOAuth({ email: "tui-hidden-code@example.com", sub: "sub-tui-hidden-code-1" });
    cleanups.push(() => google.stop());

    // Main starts a background child and ends its turn. The child's reply
    // waits for the test, and its report then starts a turn of main's,
    // whose reply waits for the test too.
    let releaseChild!: () => void;
    const childWaits = new Promise<void>((resolve) => (releaseChild = resolve));
    cleanups.push(() => releaseChild());
    let releaseReportTurn!: () => void;
    const reportTurnWaits = new Promise<void>((resolve) => (releaseReportTurn = resolve));
    cleanups.push(() => releaseReportTurn());
    let reportTurnStarted!: () => void;
    const reportTurnIsHeld = new Promise<void>((resolve) => (reportTurnStarted = resolve));
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("HIDDEN_CODE_TASK")) {
        if (body.includes("HIDDEN_CODE_CHILD_DONE")) {
          reportTurnStarted();
          await reportTurnWaits;
          return fakeGatewayFinalText("HIDDEN_CODE_REPORT_DONE");
        }
        if (body.includes("call_hidden_code")) return fakeGatewayFinalText("HIDDEN_CODE_FIRST_DONE");
        return fakeGatewayToolCall("call_hidden_code", "subagent", {
          request: { action: "message", agent: "worker", message: "HIDDEN_CODE_CHILD" },
        });
      }
      await childWaits;
      return fakeGatewayFinalText("HIDDEN_CODE_CHILD_DONE");
    });
    cleanups.push(() => gateway.stop());

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 34,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("HIDDEN_CODE_TASK start worker");
    await session.waitForText("HIDDEN_CODE_FIRST_DONE", TIMEOUT);

    // Main is idle and the child is held: open the Google sign-in and its
    // code entry.
    await session.sendText("/provider");
    await session.waitForPane((pane) => /^\s*google\s*$/m.test(pane), TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("plan    · Sign in with Google (AI Ultra)"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("Browser didn't return? press tab to paste the callback URL"), TIMEOUT);
    await session.sendKeys("Tab");
    const codeEntry = await session.waitForPane(
      (pane) => pane.includes("Paste the full callback URL from your browser") && pane.includes("enter submits URL"),
      TIMEOUT,
    );

    // The child's report starts main's turn, which hides the sign-in.
    releaseChild();
    await reportTurnIsHeld;
    await session.waitForPane((pane) => pane.includes("Working") && !pane.includes("Sign in with Google"), TIMEOUT);

    await session.sendLiteral("a");
    const typed = await session.waitForPane((pane) => composerRow(pane) === "┃ a", TIMEOUT);
    expect(typed).not.toContain("Sign in with Google");

    // The turn ends, and the code entry shows again with nothing typed in it.
    releaseReportTurn();
    await session.waitForText("HIDDEN_CODE_REPORT_DONE", TIMEOUT);
    const shownAgain = await session.waitForPane((pane) => pane.includes("enter submits URL"), TIMEOUT);
    const entryRows = (pane: string) => pane.slice(pane.indexOf("Sign in with Google")).trimEnd();
    expect(entryRows(shownAgain)).toBe(entryRows(codeEntry));
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

// The Ctrl+O full transcript covers the sign-in picker as a turn does
// (`composer_menu.SignInPicker.place`), so the transcript keeps its keys after
// the turn ends under it, and no typed key reaches the code entry it hides.
tmuxTest(
  "TUI: the full transcript keeps Ctrl+O and typed keys from the Google code entry it hides after a turn ends under it",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-transcript-code-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const outputPath = join(home, "pane-output.bin");
    writeFileSync(outputPath, "");
    const google = startFakeGoogleOAuth({ email: "tui-transcript-code@example.com", sub: "sub-tui-transcript-code-1" });
    cleanups.push(() => google.stop());

    // Main starts a background child and ends its turn. The child's reply
    // waits for the test, and its report then starts a turn of main's,
    // whose reply waits for the test too.
    let releaseChild!: () => void;
    const childWaits = new Promise<void>((resolve) => (releaseChild = resolve));
    cleanups.push(() => releaseChild());
    let releaseReportTurn!: () => void;
    const reportTurnWaits = new Promise<void>((resolve) => (releaseReportTurn = resolve));
    cleanups.push(() => releaseReportTurn());
    let reportTurnStarted!: () => void;
    const reportTurnIsHeld = new Promise<void>((resolve) => (reportTurnStarted = resolve));
    const gateway = startDynamicFakeGateway(async (body) => {
      if (body.includes("TRANSCRIPT_CODE_TASK")) {
        if (body.includes("TRANSCRIPT_CODE_CHILD_DONE")) {
          reportTurnStarted();
          await reportTurnWaits;
          return fakeGatewayFinalText("TRANSCRIPT_CODE_REPORT_DONE");
        }
        if (body.includes("call_transcript_code")) return fakeGatewayFinalText("TRANSCRIPT_CODE_FIRST_DONE");
        return fakeGatewayToolCall("call_transcript_code", "subagent", {
          request: { action: "message", agent: "worker", message: "TRANSCRIPT_CODE_CHILD" },
        });
      }
      await childWaits;
      return fakeGatewayFinalText("TRANSCRIPT_CODE_CHILD_DONE");
    });
    cleanups.push(() => gateway.stop());

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_PERMISSION_MODE: "full-access",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 34,
    });
    cleanups.push(() => session.kill());
    session.startPaneOutputCapture(outputPath);

    await session.waitForComposer(TIMEOUT);
    await session.sendText("TRANSCRIPT_CODE_TASK start worker");
    await session.waitForText("TRANSCRIPT_CODE_FIRST_DONE", TIMEOUT);

    // Main is idle and the child is held: open the Google sign-in and its
    // code entry.
    await session.sendText("/provider");
    await session.waitForPane((pane) => /^\s*google\s*$/m.test(pane), TIMEOUT);
    await session.sendKeys("Down");
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("plan    · Sign in with Google (AI Ultra)"), TIMEOUT);
    await session.sendKeys("Enter");
    await session.waitForPane((pane) => pane.includes("Browser didn't return? press tab to paste the callback URL"), TIMEOUT);
    await session.sendKeys("Tab");
    const codeEntry = await session.waitForPane(
      (pane) => pane.includes("Paste the full callback URL from your browser") && pane.includes("enter submits URL"),
      TIMEOUT,
    );

    // The child's report starts main's turn, which hides the sign-in, and
    // Ctrl+O opens the full transcript over it.
    releaseChild();
    await reportTurnIsHeld;
    await session.waitForPane((pane) => pane.includes("Working") && !pane.includes("Sign in with Google"), TIMEOUT);
    await session.sendHexBytes(["0f"]);
    await session.waitForPane((pane) => pane.includes(FULL_TRANSCRIPT_FOOTER), TIMEOUT);

    // The turn ends while the transcript shows. fx reports the settled
    // state (OSC 7501) in the step that ends the turn on screen. Wait until
    // the pipe-pane capture reflects the alternate-screen enter so earlier
    // turns' OSC 7501 bytes stay strictly before `beforeReportDone`.
    await fileHolds(outputPath, "\x1b[?1049h");
    const beforeReportDone = readFileSync(outputPath, "latin1").length;
    releaseReportTurn();
    await fileHolds(outputPath, "\x1b]7501;state=done:app=fx\x1b\\", beforeReportDone);
    await session.waitForText("TRANSCRIPT_CODE_REPORT_DONE", TIMEOUT);
    expect(await session.capturePane()).toContain(FULL_TRANSCRIPT_FOOTER);

    // A typed key goes past the hidden code entry, and Ctrl+O closes the
    // transcript.
    await session.sendLiteral("z");
    await session.sendHexBytes(["0f"]);
    const shownAgain = await session.waitForPane(
      (pane) => !pane.includes(FULL_TRANSCRIPT_FOOTER) && pane.includes("enter submits URL"),
      TIMEOUT,
    );
    const entryRows = (pane: string) => pane.slice(pane.indexOf("Sign in with Google")).trimEnd();
    expect(entryRows(shownAgain)).toBe(entryRows(codeEntry));

    // The key went to the composer behind the entry, which shows it once
    // Esc closes the sign-in.
    await session.sendKeys("Escape");
    await session.waitForPane((pane) => !pane.includes("Sign in with Google") && composerRow(pane) === "┃ z", TIMEOUT);
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

tmuxTest(
  "TUI plan 403 links the Google AI Ultra upgrade page, not the link Google's reply names",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-upgrade-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const stderrPath = join(home, "stderr.log");
    writeFileSync(stderrPath, "");
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({ email: "tui-upgrade@example.com", sub: "sub-tui-upgrade-1" });
    cleanups.push(() => google.stop());

    const upgradeUrl =
      "https://one.google.com/settings?expand=upgrade&g1_last_touchpoint=64&g1_landing_page=75&utm_source=ai_studio&utm_campaign=ais_gemini_api_upsell&utm_medium=web";
    const geminiServer = Bun.serve({
      port: 0,
      hostname: "127.0.0.1",
      fetch() {
        return Response.json(
          {
            error: {
              message: `Using your Google AI plan in third-party apps requires an active Google AI Pro or Google AI Ultra subscription: ${upgradeUrl}`,
              code: "permission_denied",
            },
          },
          { status: 403 },
        );
      },
    });
    cleanups.push(() => geminiServer.stop(true));

    const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);

    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "test-gateway-key",
        VERCEL_OIDC_TOKEN: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: `http://127.0.0.1:${geminiServer.port}`,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 80,
      height: 30,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("Trigger TUI plan upgrade");
    await session.waitForPane((value) => value.replace(/\s+/g, " ").includes("Upgrade to Google AI Ultra: https://ai.dev/ultra"), TIMEOUT);

    const scrollback = await session.captureFullScrollback();
    expect(scrollback.replace(/\s+/g, " ")).toContain(
      "Google AI Ultra subscription to use your plan in fx. Upgrade to Google AI Ultra: https://ai.dev/ultra",
    );
    expect(scrollback).not.toContain("one.google.com");
    for (const row of scrollback.split("\n")) {
      expect(row.trimEnd().endsWith("https://")).toBe(false);
    }
    const escapes = await session.capturePaneEscapes();
    expect(escapes).toContain("\x1b]8;;https://ai.dev/ultra\x1b\\");
    expect(escapes).not.toContain(upgradeUrl);

    // The turn ends on that one message: no request waits under it, so the
    // fix it names opens at once.
    await session.sendText("/provider google api-key");
    const keyPane = await session.waitForPane(
      (value) => value.includes("Paste or type a key") && value.includes("enter save"),
      TIMEOUT,
    );
    expect(keyPane).not.toContain("Provider switching is unavailable");
    expect(await session.captureFullScrollback()).not.toContain("The provider rejected this request");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);

test("fx login google announces provider switch when changing from gateway and stays silent when already google", async () => {
  const home = createIsolatedTestHome("fx-google-login-switch-notice-");
  cleanups.push(() => cleanupIsolatedTestHome(home));
  const google = startFakeGoogleOAuth({ email: "ultra@example.com", sub: "sub-switch-1" });
  cleanups.push(() => google.stop());

  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "gateway" }) + "\n", {
    mode: 0o600,
  });

  const first = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await first.urlPromise, { redirect: "follow" })).status).toBe(200);
  const firstResult = await first.closePromise;
  expect(firstResult.code).toBe(0);
  expect(firstResult.stderr).toBe("");
  expect(firstResult.stdout).toContain(
    "Google AI Ultra plan connected (ultra@example.com).\n" +
      "Requests follow the Gemini API Unpaid Services Terms: https://ai.google.dev/gemini-api/terms#unpaid-services\n" +
      "New chats now use Google with gemini-helium. To go back, run fx provider gateway.\n",
  );

  // Re-running while settings.provider is already google prints nothing extra.
  const second = spawnFxLoginGoogle({ HOME: home, ...google.env });
  expect((await fetch(await second.urlPromise, { redirect: "follow" })).status).toBe(200);
  const secondResult = await second.closePromise;
  expect(secondResult.code).toBe(0);
  expect(secondResult.stderr).toBe("");
  expect(secondResult.stdout).toContain("Google AI Ultra plan connected (ultra@example.com).\n");
  expect(secondResult.stdout).not.toContain("New chats now use");
  expect(secondResult.stdout).not.toContain("To go back, run fx provider");
}, TIMEOUT);

const notEntitledBody = {
  error: {
    message:
      "Using your Google AI plan in third-party apps requires an active Google AI Pro or Google AI Ultra subscription: https://one.google.com/settings?expand=upgrade",
    code: "permission_denied",
  },
};

const apiKeyInvalidBody = {
  error: {
    code: 400,
    message: "API key not valid. Please pass a valid API key.",
    status: "INVALID_ARGUMENT",
    details: [
      {
        "@type": "type.googleapis.com/google.rpc.ErrorInfo",
        reason: "API_KEY_INVALID",
        domain: "googleapis.com",
      },
    ],
  },
};

/// One Gemini reply that streams `text` and completes.
function geminiTextReply(text: string): Response {
  const id = "int_reply_1";
  const events: Array<[string, unknown]> = [
    ["interaction.created", {
      event_type: "interaction.created",
      interaction: { id, status: "in_progress", object: "interaction", model: "gemini-4-hydrogen" },
    }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["interaction.completed", {
      event_type: "interaction.completed",
      interaction: { id, status: "completed", usage: { total_input_tokens: 12, total_output_tokens: 6 } },
    }],
    ["done", "[DONE]"],
  ];
  const body = events
    .map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`)
    .join("");
  return new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } });
}

/// A Gemini server that answers each interaction with the next of
/// `failures` while it fails, and with `reply` once `succeed` is called.
/// It keeps every interaction body it was sent.
function startScriptedGemini(failures: Array<() => Response>, reply: string) {
  const bodies: string[] = [];
  let failing = true;
  const server = Bun.serve({
    port: 0,
    hostname: "127.0.0.1",
    async fetch(request) {
      const url = new URL(request.url);
      if (request.method === "GET" && url.pathname === "/v1beta/models") {
        return Response.json({ models: [{ name: "models/gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen" }] });
      }
      bodies.push(await request.text());
      if (!failing) return geminiTextReply(reply);
      const next = failures.length > 1 ? failures.shift()! : failures[0]!;
      return next();
    },
  });
  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    bodies,
    succeed() {
      failing = false;
    },
    stop() {
      server.stop(true);
    },
  };
}

type LogEntry = { kind: string; reason?: string };

/// Every saved root session's log lines. A home with no saved session has
/// none.
function rootSessionLogs(home: string): LogEntry[][] {
  const store = join(home, ".fx", "sessions", "v2");
  if (!existsSync(store)) return [];
  const logs: LogEntry[][] = [];
  for (const name of readdirSync(store)) {
    const path = join(store, name, "log.jsonl");
    if (!existsSync(path)) continue;
    const lines = endedLogLines(home, name) as (LogEntry & { role?: string })[];
    if (lines[0] && (lines[0] as { role?: string }).role === "child") continue;
    logs.push(lines);
  }
  return logs;
}

/// What `fx` and `fx -c` would call an unfinished turn in `home`: one still
/// open, or one a crash or a closed window ended.
function unfinishedTurns(home: string): string[] {
  const found: string[] = [];
  for (const lines of rootSessionLogs(home)) {
    const started = lines.filter((line) => line.kind === "turn_started").length;
    const ended = lines.filter((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted").length;
    if (started > ended) found.push("open");
    for (const line of lines) {
      if (line.kind === "turn_interrupted" && (line.reason === "closed" || line.reason === "crash")) found.push(line.reason);
    }
  }
  return found;
}

type AccountErrorCase = {
  name: string;
  /// Signs in to the Google plan, or uses a Gemini API key.
  route: "plan" | "api-key";
  failures: Array<() => Response>;
  /// Text the account error shows, once the turn has ended on it.
  notice: string;
};

const accountErrorCases: AccountErrorCase[] = [
  {
    name: "a plan 403",
    route: "plan",
    failures: [() => Response.json(notEntitledBody, { status: 403 })],
    notice: "Upgrade to Google AI Ultra: https://ai.dev/ultra",
  },
  {
    name: "an invalid Gemini API key",
    route: "api-key",
    failures: [() => Response.json(apiKeyInvalidBody, { status: 400 })],
    notice: "Google refused this Gemini API key",
  },
  {
    name: "a plan 403 after a 503 retry",
    route: "plan",
    failures: [
      () => Response.json({ error: { code: 503, message: "overloaded", status: "UNAVAILABLE" } }, { status: 503, headers: { "retry-after": "0" } }),
      () => Response.json(notEntitledBody, { status: 403 }),
    ],
    notice: "Upgrade to Google AI Ultra: https://ai.dev/ultra",
  },
];

for (const scenario of accountErrorCases) {
  tmuxTest(
    `a clean exit after ${scenario.name} leaves no interrupted turn, and fx -c sends nothing again`,
    async () => {
      const home = createIsolatedTestHome("fx-google-account-exit-");
      cleanups.push(() => cleanupIsolatedTestHome(home));
      const copiedHome = createIsolatedTestHome("fx-google-account-exit-copy-");
      cleanups.push(() => cleanupIsolatedTestHome(copiedHome));
      const gateway = startFakeGateway([]);
      cleanups.push(() => gateway.stop());
      const google = startFakeGoogleOAuth({ email: "account-exit@example.com", sub: "sub-account-exit-1" });
      cleanups.push(() => google.stop());
      const gemini = startScriptedGemini([...scenario.failures], "Hello from Gemini");
      cleanups.push(() => gemini.stop());

      if (scenario.route === "plan") {
        const login = spawnFxLoginGoogle({ HOME: home, ...google.env });
        expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
        expect((await login.closePromise).code).toBe(0);
      } else {
        mkdirSync(join(home, ".fx"), { recursive: true });
        writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ provider: "google", model: "gemini-4-hydrogen" }));
      }

      const launch = async (fxHome: string, args: string, label: string) => {
        const stderrPath = join(fxHome, `stderr-${label}.log`);
        writeFileSync(stderrPath, "");
        const session = await TmuxSession.create({
          cmd: args ? `${shellQuote(FX_BIN)} ${args}` : shellQuote(FX_BIN),
          env: {
            HOME: fxHome,
            AI_GATEWAY_API_KEY: "test-gateway-key",
            VERCEL_OIDC_TOKEN: undefined,
            GEMINI_API_KEY: scenario.route === "api-key" ? "AIzaSyFakeBadKey123456" : undefined,
            FX_TEST_SKIP_ONBOARDING: "1",
            FX_GATEWAY_BASE_URL: gateway.baseUrl,
            FX_GATEWAY_CHAT_URL: gateway.chatUrl,
            FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
            FX_TEST_GEMINI_BASE_URL: gemini.baseUrl,
            FX_AUTO_UPGRADE: "0",
            ...google.env,
          },
          stderrPath,
          width: 110,
          height: 30,
        });
        cleanups.push(() => session.kill());
        await session.waitForComposer(TIMEOUT);
        return { session, stderrPath };
      };

      const failedPrompt = "Trigger the account error";
      const first = await launch(home, "", "first");
      await first.session.sendText(failedPrompt);
      await first.session.waitForPane((pane) => pane.replace(/\s+/g, " ").includes(scenario.notice), TIMEOUT);
      await first.session.sendText("/exit");
      await first.session.waitForSessionEnd(TIMEOUT);
      expect(readFileSync(first.stderrPath, "utf8")).toBe("");

      // The turn ended on the error, so the log has no turn that a later
      // launch calls interrupted or sends again.
      expect(unfinishedTurns(home)).toEqual([]);
      cpSync(join(home, ".fx"), join(copiedHome, ".fx"), { recursive: true });
      gemini.succeed();
      const sentBefore = gemini.bodies.length;

      // Plain fx points at no interrupted turn: by the time its own reply
      // shows, the hint would have been written after the first frame.
      const plain = await launch(copiedHome, "", "plain");
      await plain.session.sendText("Say hello");
      await plain.session.waitForText("Hello from Gemini", TIMEOUT);
      expect(await plain.session.captureFullScrollback()).not.toContain("Interrupted turn");
      expect(gemini.bodies.slice(sentBefore).filter((body) => body.includes(failedPrompt))).toEqual([]);
      expect(readFileSync(plain.stderrPath, "utf8")).toBe("");
      await plain.session.kill();

      // fx -c opens the session with the failed message and sends nothing
      // on its own: a resend would go out at launch, before the message
      // typed after it.
      const sentBeforeContinue = gemini.bodies.length;
      const continued = await launch(home, "-c", "continue");
      await continued.session.sendText("Say hello again");
      await continued.session.waitForText("Hello from Gemini", TIMEOUT);
      const scrollback = await continued.session.captureFullScrollback();
      expect(scrollback).toContain(failedPrompt);
      expect(scrollback).not.toContain("Resuming the interrupted request");
      expect(scrollback).not.toContain("Interrupted turn");
      const sentSinceContinue = gemini.bodies
        .slice(sentBeforeContinue)
        .filter((body) => !body.includes("Generate a short title"));
      expect(sentSinceContinue.length).toBeGreaterThan(0);
      expect(sentSinceContinue.filter((body) => !body.includes("Say hello again"))).toEqual([]);
      expect(readFileSync(continued.stderrPath, "utf8")).toBe("");
    },
    90_000,
  );
}

tmuxTest(
  "TUI launch with provider google and a file-backed Google plan login reaches the composer and sends the first prompt",
  async () => {
    const home = createIsolatedTestHome("fx-google-tui-startup-");
    cleanups.push(() => cleanupIsolatedTestHome(home));
    const gateway = startFakeGateway([]);
    cleanups.push(() => gateway.stop());
    const google = startFakeGoogleOAuth({
      email: "startup-google@example.com",
      sub: "sub-startup-google-1",
      accessToken: "ya29.fxsentinel-p1-e2e-access",
      refreshToken: "1//fxsentinel-p1-e2e-refresh",
    });
    cleanups.push(() => google.stop());
    const gemini = startScriptedGemini([], "Hello from Google startup");
    gemini.succeed();
    cleanups.push(() => gemini.stop());

    const login = spawnFxLoginGoogle({
      HOME: home,
      FX_DISABLE_KEYCHAIN: "1",
      ...google.env,
    });
    expect((await fetch(await login.urlPromise, { redirect: "follow" })).status).toBe(200);
    expect((await login.closePromise).code).toBe(0);

    const stderrPath = join(home, "stderr.log");
    const tracePath = join(home, "trace.log");
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(FX_BIN),
      env: {
        HOME: home,
        FX_PROVIDER: "google",
        FX_DISABLE_KEYCHAIN: "1",
        AI_GATEWAY_API_KEY: undefined,
        VERCEL_OIDC_TOKEN: undefined,
        GEMINI_API_KEY: undefined,
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_TEST_GEMINI_BASE_URL: gemini.baseUrl,
        FX_TRACE_LOG: tracePath,
        FX_AUTO_UPGRADE: "0",
        ...google.env,
      },
      stderrPath,
      width: 110,
      height: 30,
    });
    cleanups.push(() => session.kill());

    await session.waitForComposer(TIMEOUT);
    await session.sendText("Ping Google startup");
    await session.waitForReplyAndTurnEnd("Hello from Google startup", TIMEOUT);

    const promptBodies = gemini.bodies.filter((body) => body.includes("Ping Google startup"));
    expect(promptBodies.length).toBeGreaterThan(0);
    const scrollback = await session.captureFullScrollback();
    expect(scrollback).not.toContain("fxsentinel-p1-e2e-access");
    expect(scrollback).not.toContain("fxsentinel-p1-e2e-refresh");
    const trace = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    expect(trace).not.toContain("fxsentinel-p1-e2e-access");
    expect(trace).not.toContain("fxsentinel-p1-e2e-refresh");
    expect(readFileSync(stderrPath, "utf8")).toBe("");
  },
  60_000,
);
