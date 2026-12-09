// Runs the built fx along tests/tla/gemini_auth/GoogleAccountRefresh.tla: an
// `fx ask` that holds account A's Google login refreshes it after a 401 while
// account B becomes active, and TLC checks each run's log through
// GoogleAccountRefreshTrace.tla (NoForeignRedeem, NoLostAccount,
// ActiveOnlyByPick). The harness holds google-auth.lock so the refresh, or
// the startup load, waits for it, as it would behind another fx.
//
//   bun test ./tests/tla/drivers/gemini_auth/account.test.ts
//   FX_TLA_BIN picks the binary; FX_TLA_ACCOUNT_ROUNDS the rounds of the race.
import { afterEach, expect, test } from "bun:test";
import { spawn, type ChildProcess } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { artifacts, binary, testEnvironment, worktree } from "../lib/context";
import { TLA_ROOT, runTlc } from "../lib/tlc";

const CLIENT_ID = "test-google-client-id";
const CLIENT_SECRET = "test-google-client-secret";
const MODEL = "gemini-4-hydrogen";
const REQUIRED_SCOPE = "https://www.googleapis.com/auth/generative-language.peruserquota";
const DPOP_KEY = Buffer.alloc(32, 0x42).toString("base64url");
const TIMEOUT = 60_000;
const ROUNDS = Number(process.env.FX_TLA_ACCOUNT_ROUNDS ?? "6");
/** Under fx's 300 s refresh margin, so a refresh that reaches B's login would redeem its token. */
const SIGNED_IN_ACCESS_S = 120;

type AccountEvent =
  | { event: "start"; data: { p: string; account: string } }
  | { event: "token_req"; data: { p: string; account: string } }
  | { event: "signed_in"; data: { account: string } }
  | { event: "signed_out"; data: { account: string } }
  | { event: "final"; data: { accounts: string[]; active: string } };

const b64 = (value: string) => Buffer.from(value).toString("base64url");
const refreshToken = (sub: string, gen: number) => `1//fxsentinel-w1-refresh-${sub}-${gen}`;
const accessToken = (sub: string, gen: number) => `ya29.fxsentinel-w1-access-${sub}-${gen}`;

function accountRecord(sub: string, gen: number, accessExpiresAtS: number) {
  const nowS = Math.floor(Date.now() / 1000);
  return {
    subject: sub,
    email: `${sub}@example.com`,
    client_id: CLIENT_ID,
    refresh_token: refreshToken(sub, gen),
    refresh_token_expires_at_s: nowS + 7 * 86_400,
    access_token: accessToken(sub, gen),
    access_token_expires_at_s: accessExpiresAtS,
    dpop_private_key: DPOP_KEY,
    granted_scopes: ["openid", REQUIRED_SCOPE],
  };
}

/** Replaces google-auth.json in one rename, as fx's save does. */
function writeRecord(home: string, accounts: ReturnType<typeof accountRecord>[], active: string): void {
  const fxDir = join(home, ".fx");
  const staged = join(fxDir, "google-auth.json.staged");
  const record = { schema_version: 1, active_account_sub: active, accounts: Object.fromEntries(accounts.map((a) => [a.subject, a])) };
  writeFileSync(staged, `${JSON.stringify(record)}\n`, { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, join(fxDir, "google-auth.json"));
}

function readRecord(home: string): { accounts: string[]; active: string } {
  const path = join(home, ".fx", "google-auth.json");
  if (!existsSync(path)) return { accounts: [], active: "none" };
  const parsed = JSON.parse(readFileSync(path, "utf8")) as { active_account_sub?: string; active_account_picked?: boolean; accounts?: Record<string, unknown> };
  // active_account_picked false: the file names an account for an older fx, but none is active.
  const active = parsed.active_account_picked === false ? "none" : (parsed.active_account_sub ?? "none");
  return { accounts: Object.keys(parsed.accounts ?? {}).sort(), active };
}

function geminiReply(text: string): Response {
  const events: Array<[string, unknown]> = [
    ["interaction.created", { event_type: "interaction.created", interaction: { id: "int_w1", status: "in_progress", object: "interaction", model: MODEL } }],
    ["step.start", { event_type: "step.start", index: 0, step: { type: "model_output" } }],
    ["step.delta", { event_type: "step.delta", index: 0, delta: { type: "text", text } }],
    ["step.stop", { event_type: "step.stop", index: 0 }],
    ["interaction.completed", { event_type: "interaction.completed", interaction: { id: "int_w1", status: "completed", usage: { total_input_tokens: 8, total_output_tokens: 4 } } }],
    ["done", "[DONE]"],
  ];
  const body = events.map(([name, data]) => `event: ${name}\ndata: ${typeof data === "string" ? data : JSON.stringify(data)}\n\n`).join("");
  return new Response(body, { status: 200, headers: { "content-type": "text/event-stream" } });
}

/**
 * A fake Google: sign-in for `signInSub`, refresh for any account, and Gemini
 * that refuses `refusedAccess`, after `before401` ran. The first Gemini request
 * logs which account's login fx holds.
 */
function startFakeGoogle(events: AccountEvent[], signInSub: string, refusedAccess: string, before401: () => Promise<void>) {
  let started = false;
  const nonces = new Map<string, string>();
  const generations = new Map<string, number>();
  const refused = new Set([refusedAccess]);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      if (url.pathname === "/o/oauth2/v2/auth") {
        const code = `4/w1-code-${signInSub}`;
        nonces.set(code, url.searchParams.get("nonce") ?? "");
        const target = new URL(url.searchParams.get("redirect_uri")!);
        target.searchParams.set("code", code);
        target.searchParams.set("state", url.searchParams.get("state")!);
        return Response.redirect(target.toString(), 302);
      }
      const tokenPath = /^\/([^/]+)\/token$/.exec(url.pathname);
      if (request.method === "POST" && tokenPath) {
        const label = decodeURIComponent(tokenPath[1]!);
        const form = new URLSearchParams(await request.text());
        const nowS = Math.floor(Date.now() / 1000);
        if (form.get("grant_type") === "authorization_code") {
          // The signing-in process holds the new account's login from here on.
          events.push({ event: "start", data: { p: label, account: signInSub } });
          const idToken = `${b64(JSON.stringify({ alg: "RS256" }))}.${b64(JSON.stringify({ iss: "https://accounts.google.com", aud: CLIENT_ID, exp: nowS + 3600, nonce: nonces.get(form.get("code") ?? "") ?? "", sub: signInSub, email: `${signInSub}@example.com` }))}.sig`;
          generations.set(signInSub, 1);
          return Response.json({ access_token: accessToken(signInSub, 1), refresh_token: refreshToken(signInSub, 1), expires_in: SIGNED_IN_ACCESS_S, refresh_token_expires_in: 604_800, token_type: "Bearer", scope: `openid email ${REQUIRED_SCOPE}`, id_token: idToken });
        }
        const sent = form.get("refresh_token") ?? "";
        const match = /^1\/\/fxsentinel-w1-refresh-(.+)-(\d+)$/.exec(sent);
        const account = match?.[1] ?? "unknown";
        events.push({ event: "token_req", data: { p: label, account } });
        const next = Math.max(generations.get(account) ?? 0, Number(match?.[2] ?? 0)) + 1;
        generations.set(account, next);
        return Response.json({ access_token: accessToken(account, next), refresh_token: refreshToken(account, next), expires_in: 3599, token_type: "Bearer" }, { headers: { "dpop-nonce": "nonce-w1" } });
      }
      if (request.method === "POST" && url.pathname === "/v1beta/interactions:createPerUserQuota") {
        const bearer = (request.headers.get("authorization") ?? "").replace(/^Bearer\s+/i, "");
        if (!started) {
          started = true;
          const held = /^ya29\.fxsentinel-w1-access-(.+)-\d+$/.exec(bearer)?.[1] ?? "unknown";
          events.push({ event: "start", data: { p: "p1", account: held } });
        }
        if (refused.has(bearer)) await before401();
        if (refused.has(bearer)) return Response.json({ error: { message: "Request had invalid authentication credentials." } }, { status: 401 });
        return geminiReply("GEMINI_W1_DONE");
      }
      return new Response("not found", { status: 404 });
    },
  });
  return { baseUrl: `http://127.0.0.1:${server.port}`, stop: () => server.stop(true) };
}

/** Holds google-auth.lock from another process until `release`. */
async function holdLock(home: string) {
  const path = join(home, ".fx", "google-auth.lock");
  if (!existsSync(path)) writeFileSync(path, "", { mode: 0o600 });
  const holder = Bun.spawn(["python3", "-c", "import fcntl,sys\nf=open(sys.argv[1],'a+')\nfcntl.flock(f.fileno(),fcntl.LOCK_EX)\nprint('locked',flush=True)\nsys.stdin.read()", path], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  await holder.stdout.getReader().read();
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

async function waitForTrace(path: string, text: string): Promise<void> {
  const deadline = Date.now() + TIMEOUT;
  while (Date.now() < deadline) {
    if (existsSync(path) && readFileSync(path, "utf8").includes(text)) return;
    await Bun.sleep(10);
  }
  throw new Error(`timed out waiting for ${text} in ${path}`);
}

type Run = { child: ChildProcess; stdout: () => string; done: Promise<number | null>; trace: string };

function spawnFx(home: string, args: string[], env: Record<string, string>, trace: string): Run {
  writeFileSync(trace, "", { mode: 0o600 });
  const child = spawn(binary, args, {
    cwd: worktree,
    env: testEnvironment({ HOME: home, FX_HOME: join(home, ".fx"), FX_TEST_SKIP_ONBOARDING: "1", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "auth", FX_TEST_GOOGLE_CLIENT_ID: CLIENT_ID, FX_TEST_GOOGLE_CLIENT_SECRET: CLIENT_SECRET, ...env }),
    stdio: ["ignore", "pipe", "pipe"],
  });
  let out = "";
  child.stdout!.on("data", (chunk: Buffer) => (out += chunk.toString()));
  child.stderr!.on("data", () => {});
  const done = new Promise<number | null>((resolve) => child.once("close", (code) => resolve(code)));
  return { child, stdout: () => out, done, trace };
}

function askRefreshingA(home: string, baseUrl: string): Run {
  return spawnFx(home, ["ask", "--provider", "google", "--model", MODEL, "--json", "--no-save", "W1 ask"], {
    FX_PROVIDER: "google",
    FX_MODEL: MODEL,
    FX_TEST_GOOGLE_TOKEN_URL: `${baseUrl}/p1/token`,
    FX_TEST_GEMINI_BASE_URL: baseUrl,
  }, join(home, "trace-p1.log"));
}

function loginB(home: string, baseUrl: string): Run {
  return spawnFx(home, ["login", "google"], {
    FX_NO_OPEN_BROWSER: "1",
    FX_TEST_GOOGLE_AUTH_URL: `${baseUrl}/o/oauth2/v2/auth`,
    FX_TEST_GOOGLE_TOKEN_URL: `${baseUrl}/s1/token`,
  }, join(home, "trace-s1.log"));
}

function newHome(): string {
  const home = mkdtempSync(join(tmpdir(), "fx-tla-google-account-"));
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify({ experimental: { google: true } })}\n`, { mode: 0o600 });
  // Account A, whose live access token Gemini refuses once, so fx refreshes it.
  writeRecord(home, [accountRecord("sub-a", 0, Math.floor(Date.now() / 1000) + 3600)], "sub-a");
  return home;
}

type Verdict = { verdict: "ACCEPTED" | "VIOLATES" | "TOOL_ERROR"; broken: string | null; dir: string; records: AccountEvent[] };

async function checkRun(name: string, records: AccountEvent[]): Promise<Verdict> {
  const dir = join(artifacts, "google-account", name);
  mkdirSync(dir, { recursive: true });
  const tla = (value: unknown): string => {
    if (typeof value === "string") return JSON.stringify(value);
    if (Array.isArray(value)) return `{${value.map(tla).join(", ")}}`;
    return `[${Object.entries(value as Record<string, unknown>).map(([k, v]) => `${k} |-> ${tla(v)}`).join(", ")}]`;
  };
  writeFileSync(join(dir, "TraceObs.tla"), [
    "---- MODULE TraceObs ----",
    "EXTENDS Sequences",
    `ObsTrace == <<${records.map((r) => `[event |-> ${tla(r.event)}, data |-> ${tla(r.data)}]`).join(",\n    ")}>>`,
    `ObsProcs == {"p1", "s1"}`,
    `ObsInitialAccount == "sub-a"`,
    "====",
    "",
  ].join("\n"));
  writeFileSync(join(dir, "GoogleAccountRefreshTrace.cfg"), "INIT TraceInit\nNEXT TraceNext\nINVARIANTS NoForeignRedeem NoLostAccount ActiveOnlyByPick Consumed\n");
  writeFileSync(join(dir, "trace.json"), JSON.stringify(records, null, 2));
  const run = await runTlc(dir, "GoogleAccountRefreshTrace", "GoogleAccountRefreshTrace.cfg", ["GoogleAccountRefreshTrace.tla"], join(TLA_ROOT, "gemini_auth"), ["-deadlock"]);
  if (run.exitCode === 0 && /No error has been found/.test(run.output)) return { verdict: "ACCEPTED", broken: null, dir, records };
  if (run.violated) return { verdict: "VIOLATES", broken: run.violated, dir, records };
  return { verdict: "TOOL_ERROR", broken: null, dir, records };
}

const cleanups: Array<() => Promise<void> | void> = [];
afterEach(async () => {
  while (cleanups.length > 0) await cleanups.pop()!();
});

test("an fx ask for account A whose refresh waits while another fx makes account B active refreshes nothing of B's", async () => {
  const home = newHome();
  cleanups.push(() => rmSync(home, { recursive: true, force: true }));
  const events: AccountEvent[] = [];
  // The other fx takes google-auth.lock while Gemini refuses A's token, so
  // fx's refresh waits for it.
  let otherFx: Awaited<ReturnType<typeof holdLock>> | null = null;
  const google = startFakeGoogle(events, "sub-b", accessToken("sub-a", 0), async () => {
    otherFx ??= await holdLock(home);
  });
  cleanups.push(() => google.stop());
  cleanups.push(() => otherFx?.release());

  const ask = askRefreshingA(home, google.baseUrl);
  cleanups.push(() => void ask.child.kill("SIGKILL"));
  await waitForTrace(ask.trace, "Google login lock waiting");
  // The other fx signs in B under the lock, and B's access token is due.
  writeRecord(home, [accountRecord("sub-a", 0, Math.floor(Date.now() / 1000) + 3600), accountRecord("sub-b", 0, Math.floor(Date.now() / 1000) - 10)], "sub-b");
  events.push({ event: "signed_in", data: { account: "sub-b" } });
  await otherFx!.release();
  const code = await ask.done;
  events.push({ event: "final", data: readRecord(home) });

  const verdict = await checkRun("switch-while-waiting", events);
  expect(verdict, JSON.stringify(verdict, null, 2)).toMatchObject({ verdict: "ACCEPTED" });
  expect(code).not.toBe(0);
  expect(readFileSync(ask.trace, "utf8")).toContain("Google refresh refused: the active account is not the one this login holds");
}, TIMEOUT);

test("an fx ask whose startup load waits while another fx makes account B active uses and refreshes only B", async () => {
  const home = newHome();
  cleanups.push(() => rmSync(home, { recursive: true, force: true }));
  const events: AccountEvent[] = [];
  const google = startFakeGoogle(events, "sub-b", accessToken("sub-a", 0), async () => {});
  cleanups.push(() => google.stop());
  // The other fx holds google-auth.lock before fx ask starts, so the startup
  // load waits for it and holds no account until it reads the record inside.
  const otherFx = await holdLock(home);
  cleanups.push(() => otherFx.release());

  const ask = askRefreshingA(home, google.baseUrl);
  cleanups.push(() => void ask.child.kill("SIGKILL"));
  await waitForTrace(ask.trace, "Google login lock waiting");
  // The other fx signs in B under the lock, and B's access token is due.
  writeRecord(home, [accountRecord("sub-a", 0, Math.floor(Date.now() / 1000) + 3600), accountRecord("sub-b", 0, Math.floor(Date.now() / 1000) - 10)], "sub-b");
  events.push({ event: "signed_in", data: { account: "sub-b" } });
  await otherFx.release();
  const code = await ask.done;
  events.push({ event: "final", data: readRecord(home) });

  const verdict = await checkRun("load-while-waiting", events);
  expect(verdict, JSON.stringify(verdict, null, 2)).toMatchObject({ verdict: "ACCEPTED" });
  expect(code).toBe(0);
  expect(events.filter((e) => e.event === "token_req")).toEqual([{ event: "token_req", data: { p: "p1", account: "sub-b" } }]);
  expect(readRecord(home)).toEqual({ accounts: ["sub-a", "sub-b"], active: "sub-b" });
}, TIMEOUT);

test("an fx ask refreshing account A and an fx login google for account B at once never redeem or lose the other's account", async () => {
  const outcomes: string[] = [];
  for (let round = 0; round < ROUNDS; round += 1) {
    const home = newHome();
    const events: AccountEvent[] = [];
    let otherFx: Awaited<ReturnType<typeof holdLock>> | null = null;
    const google = startFakeGoogle(events, "sub-b", accessToken("sub-a", 0), async () => {
      otherFx ??= await holdLock(home);
    });
    try {
      const ask = askRefreshingA(home, google.baseUrl);
      await waitForTrace(ask.trace, "Google login lock waiting");
      const login = loginB(home, google.baseUrl);
      const url = await (async () => {
        const deadline = Date.now() + TIMEOUT;
        while (Date.now() < deadline) {
          const found = /(http:\/\/127\.0\.0\.1:\d+\/o\/oauth2\/v2\/auth\?\S+)/.exec(login.stdout())?.[1];
          if (found) return found;
          await Bun.sleep(10);
        }
        throw new Error(`no sign-in URL: ${login.stdout()}`);
      })();
      // Even rounds: both wait for the lock and race for it. Odd rounds: the
      // refresh of A takes it before the sign-in of B saves.
      const refreshFirst = round % 2 === 1;
      if (refreshFirst) await otherFx!.release();
      const callback = fetch(url, { redirect: "follow" }).catch(() => null);
      if (!refreshFirst) {
        await waitForTrace(login.trace, "Google login lock waiting");
        await otherFx!.release();
      }
      const [askCode, loginCode] = await Promise.all([ask.done, login.done]);
      await callback;
      if (loginCode === 0) events.push({ event: "signed_in", data: { account: "sub-b" } });
      events.push({ event: "final", data: readRecord(home) });
      const verdict = await checkRun(`race-${round}`, events);
      outcomes.push(`round ${round}: ask=${askCode} login=${loginCode} ${verdict.verdict}${verdict.broken ? ` ${verdict.broken}` : ""}`);
      expect(verdict, JSON.stringify(verdict, null, 2)).toMatchObject({ verdict: "ACCEPTED" });
      expect(loginCode).toBe(0);
    } finally {
      await otherFx?.release();
      google.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }
  console.log(outcomes.join("\n"));
}, TIMEOUT * 4);

test("an fx ask holding account B whose refresh waits while another fx signs out of B refreshes no other account, and no account becomes active", async () => {
  const outcomes: string[] = [];
  for (let round = 0; round < 4; round += 1) {
    const home = newHome();
    const nowS = Math.floor(Date.now() / 1000);
    // A, then B, which the newest sign-in made active; Gemini refuses B's token once.
    writeRecord(home, [accountRecord("sub-a", 0, nowS + 3600), accountRecord("sub-b", 0, nowS + 3600)], "sub-b");
    const events: AccountEvent[] = [{ event: "signed_in", data: { account: "sub-b" } }];
    let otherFx: Awaited<ReturnType<typeof holdLock>> | null = null;
    const google = startFakeGoogle(events, "sub-b", accessToken("sub-b", 0), async () => {
      otherFx ??= await holdLock(home);
    });
    try {
      const ask = askRefreshingA(home, google.baseUrl);
      await waitForTrace(ask.trace, "Google login lock waiting");
      // Even rounds: the sign-out waits beside the refresh and they race for
      // the lock. Odd rounds: the refresh takes it before the sign-out starts.
      const signOutFirst = round % 2 === 0;
      if (!signOutFirst) {
        await otherFx!.release();
        const deadline = Date.now() + TIMEOUT;
        while (!events.some((e) => e.event === "token_req") && Date.now() < deadline) await Bun.sleep(10);
      }
      const logout = spawnFx(home, ["logout", "google"], {}, join(home, "trace-o1.log"));
      if (signOutFirst) {
        await waitForTrace(logout.trace, "Google login lock waiting");
        await otherFx!.release();
      }
      const [askCode, logoutCode] = await Promise.all([ask.done, logout.done]);
      if (logoutCode === 0) events.push({ event: "signed_out", data: { account: "sub-b" } });
      events.push({ event: "final", data: readRecord(home) });
      const verdict = await checkRun(`sign-out-${round}`, events);
      outcomes.push(`round ${round}: ask=${askCode} logout=${logoutCode} ${verdict.verdict}${verdict.broken ? ` ${verdict.broken}` : ""}`);
      expect(verdict, JSON.stringify(verdict, null, 2)).toMatchObject({ verdict: "ACCEPTED" });
      expect(logoutCode).toBe(0);
      // A refresh that took the lock first refreshed B, its own account; one
      // that came after the sign-out found no account active and refused.
      if (!signOutFirst) expect(askCode).toBe(0);
      expect(askCode === 0 || askCode === 1).toBe(true);
      expect(logout.stdout()).toContain("No Google account is active.");
      expect(readRecord(home)).toEqual({ accounts: ["sub-a"], active: "none" });
      expect(events.some((e) => e.event === "token_req" && e.data.account === "sub-a")).toBe(false);
    } finally {
      await otherFx?.release();
      google.stop();
      rmSync(home, { recursive: true, force: true });
    }
  }
  console.log(outcomes.join("\n"));
}, TIMEOUT * 2);

test("controls: planted faults in an account log are refused by their named rule", async () => {
  const start: AccountEvent = { event: "start", data: { p: "p1", account: "sub-a" } };
  const signedInB: AccountEvent = { event: "signed_in", data: { account: "sub-b" } };
  const planted: Array<[string, AccountEvent[], string | null]> = [
    ["clean", [start, signedInB, { event: "token_req", data: { p: "p1", account: "sub-a" } }, { event: "final", data: { accounts: ["sub-a", "sub-b"], active: "sub-b" } }], null],
    ["foreign-redeem", [start, signedInB, { event: "token_req", data: { p: "p1", account: "sub-b" } }, { event: "final", data: { accounts: ["sub-a", "sub-b"], active: "sub-b" } }], "NoForeignRedeem"],
    ["lost-account", [start, signedInB, { event: "final", data: { accounts: ["sub-a"], active: "sub-b" } }], "NoLostAccount"],
    ["swapped-active", [start, signedInB, { event: "final", data: { accounts: ["sub-a", "sub-b"], active: "sub-a" } }], "ActiveOnlyByPick"],
    ["sign-out-leaves-none", [signedInB, { event: "signed_out", data: { account: "sub-b" } }, { event: "final", data: { accounts: ["sub-a"], active: "none" } }], null],
    ["sign-out-promotes", [signedInB, { event: "signed_out", data: { account: "sub-b" } }, { event: "final", data: { accounts: ["sub-a"], active: "sub-a" } }], "ActiveOnlyByPick"],
    ["load-redeems-active", [signedInB, { event: "token_req", data: { p: "p1", account: "sub-b" } }, { event: "final", data: { accounts: ["sub-a", "sub-b"], active: "sub-b" } }], null],
    ["load-redeems-other", [signedInB, { event: "token_req", data: { p: "p1", account: "sub-a" } }, { event: "final", data: { accounts: ["sub-a", "sub-b"], active: "sub-b" } }], "NoForeignRedeem"],
  ];
  for (const [name, records, broken] of planted) {
    const verdict = await checkRun(`control-${name}`, records);
    expect({ name, verdict: verdict.verdict, broken: verdict.broken }).toEqual({ name, verdict: broken ? "VIOLATES" : "ACCEPTED", broken });
  }
}, TIMEOUT);
