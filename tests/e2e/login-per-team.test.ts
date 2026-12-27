// Vercel logins kept per team: real fx processes share one profile with the
// file store (FX_DISABLE_KEYCHAIN=1). A fake AI Gateway records the bearer
// token and team of every request, tagged with the prompt it carries, and a
// fake Vercel issuer runs device sign-ins that the test approves as a person
// does in the browser. Each test seeds its first login as the old one-login
// record (`~/.fx/auth.json`, version 1), which a new fx reads and renews in
// place and never moves, as an old fx that still runs reads only it.
//
// Tokens are named `tok-<login>-<generation>`: `tok-a1-1` is login a1 as
// issued, `tok-a1-2` is its first renewal. A new sign-in is a new login.
import { afterEach, describe, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import { bearer, unauthorized } from "./fx-login-fakes";
import { anyFxLoginStored, fxLoginStoreSnapshot, lastFxLoginKey, signInKeyedFxLogin, storedKeyedFxLogin } from "./fx-login-store";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
  turnSettled,
} from "./tmux-helpers";

const tmuxTest = test.skipIf(!tmuxAvailable());
const TIMEOUT = 30_000;
const TEST_TIMEOUT = 150_000;
// A sign-in wait checks the store about once a second (`request_recovery.zig`
// sign_in_check_ms); its own next try is minutes away, so an answer within
// this time came from the login another fx saved.
const PICKUP_MS = 12_000;
// Three of those store checks: a login the wait must not take would have
// been sent by then.
const NOTHING_SENT_MS = 3_000;
// Three of those store checks: a waiting request takes a login another fx
// saved within this time, with no key press.
const WAKE_MS = 3_000;
const CLIENT_ID = "test-client";
const PROMPT_MARK = /Q-c\d+-\d+/g;

type Team = { id: string; slug: string; name: string };
const TEAM_A: Team = { id: "team_a", slug: "team-a", name: "Team A" };
const TEAM_B: Team = { id: "team_b", slug: "team-b", name: "Team B" };

/** One gateway request: its prompt tag, the bearer token of its
 * `Authorization` header, its `x-vercel-ai-gateway-team` header, and when
 * the gateway received it. */
type Sent = { prompt: string; token: string; team: string; at: number };
/** What a device sign-in grants once the test approves it: a new login, and
 * the Vercel account its `id_token` names, if any. */
type Grant = { login: string; account?: string };

const worlds: World[] = [];
afterEach(async () => {
  for (const world of worlds.splice(0)) {
    for (const session of world.sessions.splice(0).reverse()) await session.kill();
    world.gateway.stop();
    world.issuer.stop();
    cleanupIsolatedTestHome(world.home);
  }
});

function loginOf(token: string): string | undefined {
  return token.match(/^tok-([a-z0-9]+)-\d+$/)?.[1];
}

function generationOf(token: string): number {
  return Number(token.match(/-(\d+)$/)?.[1] ?? 0);
}

function idToken(issuer: string, account: string): string {
  const part = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  return [
    part({ alg: "RS256", typ: "JWT" }),
    part({ iss: issuer, aud: CLIENT_ID, sub: account, iat: now, exp: now + 3600 }),
    Buffer.from("test-signature").toString("base64url"),
  ].join(".");
}

/** A Vercel issuer: discovery, device sign-ins the test approves by their
 * user code, refresh tokens that each renew once (a reused one is refused, as
 * a rotating issuer does), and the team list. */
type IssuerOptions = {
  userinfo?: boolean;
  /** While it returns true, userinfo answers 503, as an issuer outage does. */
  userinfoDown?: () => boolean;
};

function startIssuer(teams: Team[], options: IssuerOptions = {}) {
  const generations = new Map<string, number>();
  // The account each access token belongs to, for userinfo.
  const accessAccounts = new Map<string, string>();
  const refreshTokens = new Map<string, { login: string; account?: string; spent: boolean }>();
  const codes: Array<{ deviceCode: string; userCode: string; grant?: Grant; redeemed: boolean }> = [];
  const refreshes: string[] = [];
  const reusedRefreshTokens: string[] = [];
  const requests: Array<{ path: string; authorization: string }> = [];
  let refreshMode: "rotate" | "refuse" = "rotate";
  let revocationsFail = false;

  const issue = (login: string, account?: string) => {
    const generation = (generations.get(login) ?? 0) + 1;
    generations.set(login, generation);
    const access = `tok-${login}-${generation}`;
    const refresh = `${access}-refresh`;
    refreshTokens.set(refresh, { login, account, spent: false });
    if (account) accessAccounts.set(access, account);
    return { access, refresh, account };
  };
  const invalidGrant = () => Response.json({ error: "invalid_grant", error_description: "refresh token revoked" }, { status: 400 });

  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const base = `http://127.0.0.1:${server.port}`;
      requests.push({ path: url.pathname, authorization: request.headers.get("authorization") ?? "" });
      switch (url.pathname) {
        case "/.well-known/openid-configuration":
          return Response.json({
            issuer: base,
            device_authorization_endpoint: `${base}/oauth/device`,
            token_endpoint: `${base}/oauth/token`,
            revocation_endpoint: `${base}/oauth/revoke`,
            ...(options.userinfo ? { userinfo_endpoint: `${base}/userinfo` } : {}),
          });
        case "/userinfo": {
          if (options.userinfoDown?.()) return new Response("service unavailable", { status: 503 });
          const account = accessAccounts.get((request.headers.get("authorization") ?? "").replace(/^Bearer /, ""));
          if (!options.userinfo || !account) return Response.json({ error: "invalid_token" }, { status: 401 });
          return Response.json({ sub: account });
        }
        case "/oauth/device": {
          const n = codes.length + 1;
          codes.push({ deviceCode: `device-${n}`, userCode: `CODE-${n}`, redeemed: false });
          return Response.json({
            device_code: `device-${n}`,
            user_code: `CODE-${n}`,
            verification_uri: `${base}/verify`,
            verification_uri_complete: `${base}/verify?code=CODE-${n}`,
            expires_in: 300,
            interval: 1,
          });
        }
        case "/oauth/token": {
          const form = await request.formData();
          let issued: { access: string; refresh: string; account?: string };
          if (form.get("grant_type") === "urn:ietf:params:oauth:grant-type:device_code") {
            const code = codes.find((entry) => entry.deviceCode === form.get("device_code"));
            if (!code) return invalidGrant();
            if (!code.grant) return Response.json({ error: "authorization_pending" }, { status: 400 });
            if (code.redeemed) return invalidGrant();
            code.redeemed = true;
            issued = issue(code.grant.login, code.grant.account);
          } else {
            const presented = String(form.get("refresh_token"));
            const entry = refreshTokens.get(presented);
            refreshes.push(entry?.login ?? presented);
            if (!entry) return invalidGrant();
            if (entry.spent) {
              reusedRefreshTokens.push(presented);
              return invalidGrant();
            }
            entry.spent = true;
            if (refreshMode === "refuse") return invalidGrant();
            issued = issue(entry.login, entry.account);
          }
          return Response.json({
            access_token: issued.access,
            refresh_token: issued.refresh,
            expires_in: 3600,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
            ...(issued.account ? { id_token: idToken(base, issued.account) } : {}),
          });
        }
        case "/v2/teams":
          return Response.json({ teams });
        case "/oauth/revoke":
          if (revocationsFail) return Response.json({ error: "server_error" }, { status: 500 });
          return Response.json({ revoked: true });
        default:
          return new Response("not found", { status: 404 });
      }
    },
  });
  return {
    url: `http://127.0.0.1:${server.port}`,
    refreshes,
    reusedRefreshTokens,
    /** Every request, by path, with the bearer token it carried. */
    requests,
    /** A login saved before the test starts, as `fx login` issued it. */
    seed(login: string, account?: string) {
      return issue(login, account);
    },
    approve(userCode: string, grant: Grant) {
      const code = codes.find((entry) => entry.userCode === userCode);
      if (!code) throw new Error(`no sign-in shows ${userCode}`);
      code.grant = grant;
    },
    refuseRenewals() {
      refreshMode = "refuse";
    },
    /** The issuer answers every revocation with a 500, as when it is down. */
    failRevocations() {
      revocationsFail = true;
    },
    stop() {
      server.stop(true);
    },
  };
}

type World = ReturnType<typeof startWorld>;

function startWorld(teams: Team[], issuerOptions: IssuerOptions = {}) {
  const home = createIsolatedTestHome();
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  const issuer = startIssuer(teams, issuerOptions);
  const sent: Sent[] = [];
  // The gateway serves every generation of an accepted login, except a token
  // the test refused, as AI Gateway refuses an expired or revoked one.
  const acceptedLogins = new Set<string>();
  const refusedTokens = new Set<string>();
  // The first request of a prompt in `holds` waits for its promise before
  // the gateway answers, so the test can change the store meanwhile.
  const holds = new Map<string, Promise<void>>();
  // A test's own answer to a request whose login the gateway serves, such as
  // a call of the subagent tool; null or undefined answers the prompt.
  const script: { respond: ((body: string) => Response | undefined) | null } = { respond: null };
  const gateway = startDynamicFakeGateway(async (body) => {
    const request = gateway.requests.at(-1)!;
    const prompt = body.match(PROMPT_MARK)?.at(-1) ?? "?";
    const token = bearer(request.headers);
    sent.push({ prompt, token, team: request.headers.get("x-vercel-ai-gateway-team") ?? "-", at: Date.now() });
    const hold = holds.get(prompt);
    if (hold) {
      holds.delete(prompt);
      await hold;
    }
    const login = loginOf(token);
    const live = login !== undefined && acceptedLogins.has(login) && !refusedTokens.has(token);
    if (!live) return unauthorized();
    return script.respond?.(body) ?? fakeGatewayFinalText(answerOf(prompt));
  });
  const world = { home, issuer, gateway, sent, acceptedLogins, refusedTokens, holds, script, sessions: [] as TmuxSession[], stderrPaths: [] as string[] };
  worlds.push(world);
  return world;
}

function answerOf(prompt: string): string {
  return `ANSWER-${prompt.match(/c\d+-\d+/)?.[0] ?? "?"}`;
}

function fxEnv(world: World, name: string): Record<string, string | undefined> {
  return {
    HOME: world.home,
    AI_GATEWAY_API_KEY: undefined,
    VERCEL_OIDC_TOKEN: undefined,
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_NO_OPEN_BROWSER: "1",
    FX_OAUTH_CLIENT_ID: CLIENT_ID,
    FX_TEST_OAUTH_ISSUER_URL: world.issuer.url,
    FX_GATEWAY_BASE_URL: world.gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: world.gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${world.gateway.baseUrl}/coding-agent/v1/models`,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_TRACE_LOG: join(world.home, `${name}-trace.log`),
  };
}

/** Writes the old one-login record in one rename, as an older fx saves it. */
function writeOldRecord(
  world: World,
  login: { access: string; refresh: string },
  team: { team_id?: string; team_slug?: string; fx_account?: string },
): void {
  const path = join(world.home, ".fx", "auth.json");
  const staged = `${path}.saving`;
  writeFileSync(staged, JSON.stringify({
    version: 1,
    issuer: world.issuer.url,
    client_id: CLIENT_ID,
    access_token: login.access,
    refresh_token: login.refresh,
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    ...team,
  }) + "\n", { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, path);
}

/** Saves `login` for `team` in the login store, as a new fx's sign-in does. */
function seedKeyedLogin(world: World, login: { access: string; refresh: string }, team: Team): void {
  signInKeyedFxLogin(world.home, {
    issuer: world.issuer.url,
    client_id: CLIENT_ID,
    access_token: login.access,
    refresh_token: login.refresh,
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    team_id: team.id,
    team_slug: team.slug,
  });
}

/** A file where the login store's entries folder belongs: fx can neither
 * open the login store nor move an old record into it. */
function makeLoginStoreUnopenable(world: World): void {
  const logins = join(world.home, ".fx", "logins");
  renameSync(logins, `${logins}.aside`);
  writeFileSync(logins, "not a folder\n", { mode: 0o600 });
}

async function startChat(
  world: World,
  name: string,
  args: string[] = [],
  env: Record<string, string> = {},
): Promise<TmuxSession> {
  const stderrPath = join(world.home, `${name}-stderr.log`);
  writeFileSync(stderrPath, "");
  world.stderrPaths.push(stderrPath);
  const chat = await TmuxSession.create({
    cmd: [FX_BIN, ...args].map(shellQuote).join(" "),
    env: { ...fxEnv(world, name), ...env },
    stderrPath,
    width: 110,
    height: 32,
  });
  world.sessions.push(chat);
  await chat.waitForComposer(TIMEOUT);
  return chat;
}

/** Sends `prompt` and returns whether its answer showed and its turn ended. */
async function sendAndWait(chat: TmuxSession, prompt: string, timeoutMs = TIMEOUT): Promise<boolean> {
  await chat.sendText(prompt);
  return chat.waitForReplyAndTurnEnd(answerOf(prompt), timeoutMs).then(() => true, () => false);
}

function sentFor(world: World, prompt: string): Sent[] {
  const tag = prompt.match(PROMPT_MARK)?.[0];
  return world.sent.filter((entry) => entry.prompt === tag);
}

function lastSent(world: World, prompt: string): { token: string; team: string } | undefined {
  const last = sentFor(world, prompt).at(-1);
  return last && { token: last.token, team: last.team };
}

/** `fx login vercel` in its own terminal, as a person runs it beside the
 * chats: the test approves the code it shows with `grant`, then picks the
 * team by its number in the list (null when the list has one team, which
 * fx picks itself). */
async function signInFromAnotherFx(world: World, name: string, grant: Grant, team: number | null): Promise<void> {
  const stderrPath = join(world.home, `${name}-stderr.log`);
  writeFileSync(stderrPath, "");
  const login = await TmuxSession.create({
    cmd: [FX_BIN, "login", "vercel"].map(shellQuote).join(" "),
    env: fxEnv(world, name),
    stderrPath,
    width: 110,
    height: 32,
    remainOnExit: true,
  });
  world.sessions.push(login);
  const shown = await login.waitForText(/Code: CODE-\d+/, TIMEOUT);
  world.issuer.approve(shown.match(/Code: (CODE-\d+)/)![1]!, grant);
  if (team !== null) {
    await login.waitForText("Select a Vercel team for AI Gateway", TIMEOUT);
    await login.sendLiteral(String(team));
  }
  await login.waitForPane(() => !login.isPaneAlive(), TIMEOUT);
  const pane = await login.capturePane();
  expect(login.recordedExitStatus(), `fx login:\n${pane}\nstderr: ${readFileSync(stderrPath, "utf8")}`).toBe(0);
  expect(pane).toContain("Signed in to Vercel.");
}

/** `/login` in `chat`, then Vercel and its sign-in, then Team B in the team
 * column, which lists team slugs and starts on the login's current team,
 * Team A. A chat with a usable login lists that login's teams at once; one
 * that signs in shows a code first, which the test approves with `grant`. */
async function pickTeamBInChat(world: World, chat: TmuxSession, grant: Grant): Promise<void> {
  await chat.sendText("/login");
  await chat.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
  await chat.sendKeys("Enter");
  await chat.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
  await chat.sendKeys("Enter");
  const shown = await chat.waitForPane((pane) => pane.includes(TEAM_B.slug) || /CODE-\d+/.test(pane), TIMEOUT);
  if (!shown.includes(TEAM_B.slug)) {
    world.issuer.approve(shown.match(/(CODE-\d+)/)![1]!, grant);
    await chat.waitForText(TEAM_B.slug, TIMEOUT);
  }
  await chat.sendKeys("Down");
  await chat.sendKeys("Enter");
  await chat.waitForText(`Changed Vercel team to ${TEAM_B.name}`, TIMEOUT);
}

type StoredLogin = {
  file: string;
  credential?: string;
  access_token?: string;
  team_id?: string;
  team_slug?: string;
  account_id?: string;
};

/** Every login the profile's store holds, whichever layout it uses: the old
 * one-login record, and each keyed entry that the index lists, with the
 * tokens of the credential the entry names (`~/.fx/credentials/C.json`). */
function storedLogins(world: World): StoredLogin[] {
  const fx = join(world.home, ".fx");
  const logins: StoredLogin[] = [];
  // A file fx cannot parse, such as an empty old record, reads as null.
  const read = (file: string): any => {
    try {
      return JSON.parse(readFileSync(join(fx, file), "utf8"));
    } catch {
      return null;
    }
  };
  if (existsSync(join(fx, "auth.json"))) logins.push({ file: "auth.json", ...read("auth.json") });
  const index = existsSync(join(fx, "logins.json")) ? read("logins.json") : null;
  const listed = new Set<string>(Array.isArray(index?.keys) ? index.keys : []);
  if (!existsSync(join(fx, "logins")) || !statSync(join(fx, "logins")).isDirectory()) return logins;
  for (const name of readdirSync(join(fx, "logins")).sort()) {
    if (!name.endsWith(".json") || !listed.has(name.slice(0, -".json".length))) continue;
    const entry = read(join("logins", name)) ?? {};
    const credentialFile = typeof entry.credential === "string" && /^[A-Za-z0-9_-]+$/.test(entry.credential)
      ? join("credentials", `${entry.credential}.json`)
      : undefined;
    const credential = (credentialFile && existsSync(join(fx, credentialFile)) ? read(credentialFile) : null) ?? {};
    logins.push({
      file: join("logins", name),
      credential: entry.credential,
      access_token: credential.access_token,
      team_id: entry.team_id,
      team_slug: entry.team_slug,
      account_id: entry.account_id,
    });
  }
  return logins;
}

/** The access token of each stored login for `team`, by id or slug. */
function storedTokensFor(world: World, team: Team): string[] {
  return storedLogins(world)
    .filter((login) => login.team_id === team.id || (login.team_id === undefined && login.team_slug === team.slug))
    .map((login) => login.access_token ?? `(no token in credential ${login.credential})`)
    .sort();
}

async function waitUntil(check: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) return false;
    await Bun.sleep(50);
  }
  return true;
}

/** Runs `body`; on a failure, prints what each process sent and each
 * terminal's screen, then fails with the same error. */
async function withReport(world: World, body: () => Promise<void>): Promise<void> {
  try {
    await body();
    for (const path of world.stderrPaths) expect(readFileSync(path, "utf8"), path).toBe("");
  } catch (err) {
    console.log(`requests: ${JSON.stringify(world.sent.map((entry) => `${entry.prompt} ${entry.token} ${entry.team}`))}`);
    console.log(`issuer refreshes: ${JSON.stringify(world.issuer.refreshes)} reused: ${JSON.stringify(world.issuer.reusedRefreshTokens)}`);
    console.log(`store: ${JSON.stringify(storedLogins(world).map((login) => `${login.file} ${login.credential ?? "-"} ${login.access_token} ${login.team_id ?? "-"}/${login.team_slug ?? "-"}`))}`);
    for (const session of world.sessions) {
      const pane = await session.capturePane().catch(() => "(gone)");
      console.log(`--- ${session.name}\n${pane}`);
    }
    for (const name of readdirSync(world.home).filter((file) => file.endsWith("-trace.log")).sort()) {
      const lines = readFileSync(join(world.home, name), "utf8").split("\n")
        .filter((line) => /\[(auth|gateway|session|recovery)\]/.test(line) && /login|credential|sign_in|sign-in|refresh|team|key|stored|recovery|authenticated/i.test(line));
      // The sign-in watch traces once a second; keep a line only when it differs from the one before.
      const changed = lines.filter((line, i) => i === 0 || line.replace(/^\S+\s+/, "") !== lines[i - 1]!.replace(/^\S+\s+/, ""));
      console.log(`--- trace ${name} (last ${Math.min(changed.length, 60)} of ${changed.length})\n${changed.slice(-60).join("\n")}`);
    }
    throw err;
  }
}

// The wait of a chat whose login AI Gateway refuses: it retries while fx can
// renew the login, and waits for a sign-in once it cannot.
const WAITING_FOR_SIGN_IN = /Gateway refused the login|Sign-in expired · waiting/;

// Notices a chat must not show while another fx changes logins around it.
const LOGIN_NOTICE = /Changed Vercel team|team changed|Review authentication|Sign-in expired|Gateway refused|Signed in from another|Invalid token|sign in again/i;

// What a chat shows when its login ended: the wait of a refused renewal, the
// hint to sign in, or the sign-in panel that opens for it.
const LOGIN_ENDED = /Sign-in expired|login ended|run \/login|Sign in with Vercel/i;

tmuxTest(
  "a chat on team A waits through another fx's team B sign-in, keeps team A's login, and goes on after a team A sign-in",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // AI Gateway now refuses team A's login, also each time fx renews it,
      // as it does for a team that needs a new sign-in: the chat waits, and
      // its renewals keep team A's login in the store.
      world.acceptedLogins.delete("a1");
      await chat.sendText("Q-c1-2 answer once team A signs in again.");
      await chat.waitForText(WAITING_FOR_SIGN_IN, TIMEOUT);
      const beforeTeamB = JSON.stringify(storedLogins(world).map((login) => `${login.file} ${login.access_token}`));

      world.acceptedLogins.add("b1");
      await signInFromAnotherFx(world, "login-b", { login: "b1" }, 2);
      await Bun.sleep(NOTHING_SENT_MS);
      expect(sentFor(world, "Q-c1-2").filter((entry) => entry.token === "tok-b1-1")).toEqual([]);
      const waiting = await chat.capturePane();
      expect(waiting).toMatch(WAITING_FOR_SIGN_IN);
      expect(waiting).not.toContain("ANSWER-c1-2");
      // The store holds team A's login beside team B's.
      expect(storedTokensFor(world, TEAM_A).map(loginOf), `store before the team B sign-in: ${beforeTeamB}`).toEqual(["a1"]);
      expect(storedTokensFor(world, TEAM_B)).toEqual(["tok-b1-1"]);

      world.acceptedLogins.add("a2");
      await signInFromAnotherFx(world, "login-a", { login: "a2" }, 1);
      const answered = await chat.waitForReplyAndTurnEnd("ANSWER-c1-2", PICKUP_MS).then(() => true, () => false);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a2-1", team: TEAM_A.id });
      expect(answered).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a team B pick in a third chat leaves two chats on team A's login with no notice, and a new chat starts on team B",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("b1");
      const chat1 = await startChat(world, "chat1");
      const chat2 = await startChat(world, "chat2");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on team A.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      const chat3 = await startChat(world, "chat3");
      await pickTeamBInChat(world, chat3, { login: "b1" });
      const chat4 = await startChat(world, "chat4");
      expect(await sendAndWait(chat4, "Q-c4-1 answer on the team chosen last.")).toBe(true);
      expect(lastSent(world, "Q-c4-1")?.team).toBe(TEAM_B.id);

      expect(await sendAndWait(chat1, "Q-c1-2 answer on team A again.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-2 answer on team A again.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // Team A's access token expires: chat 1 renews team A's own login.
      world.refusedTokens.add("tok-a1-1");
      const answered = await sendAndWait(chat1, "Q-c1-3 answer after the renewal.");
      const renewed = lastSent(world, "Q-c1-3");
      expect(renewed?.team).toBe(TEAM_A.id);
      expect(loginOf(renewed?.token ?? "")).toBe("a1");
      expect(generationOf(renewed?.token ?? "")).toBeGreaterThan(1);
      expect(answered).toBe(true);
      const transcript = await chat1.captureFullScrollback();
      expect(transcript.slice(transcript.indexOf("ANSWER-c1-1"))).not.toMatch(LOGIN_NOTICE);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a chat on team A that signs in to account B and keeps the team its list starts on sends B's login, and another chat on team A keeps team A's",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // Both logins name their account, so neither chat's key takes the other
      // account's login of the same team.
      world.acceptedLogins.add("a1");
      await signInFromAnotherFx(world, "login-a", { login: "a1", account: "acct_a" }, 1);
      const chat1 = await startChat(world, "chat1");
      const chat2 = await startChat(world, "chat2");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on team A.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // AI Gateway refuses team A's token and the issuer refuses its renewal:
      // chat 1's next prompt waits, and fx opens a sign-in in chat 1, where
      // the person signs in to account B.
      world.acceptedLogins.delete("a1");
      world.issuer.refuseRenewals();
      await chat1.sendText("Q-c1-2 answer once the chat signs in.");
      const shown = await chat1.waitForText(/CODE-\d+/, TIMEOUT);
      world.acceptedLogins.add("b1");
      world.issuer.approve(shown.match(/(CODE-\d+)/)![1]!, { login: "b1", account: "acct_b" });
      // The team list after the sign-in starts on one team, and Enter keeps it.
      const listed = await chat1.waitForPane((pane) => pane.includes("Vercel team · Search:"), TIMEOUT);
      const kept = /›\s*Team B/.test(listed) ? TEAM_B : TEAM_A;
      await chat1.sendKeys("Enter");
      await chat1.waitForPane((pane) => !pane.includes("Vercel team · Search:"), TIMEOUT);

      // A turn never changes account, so the prompt held through the sign-in
      // waits on; the person ends it. The next prompt goes out with account
      // B's login for the kept team.
      const heldAnswered = await chat1.waitForReplyAndTurnEnd("ANSWER-c1-2", PICKUP_MS).then(() => true, () => false);
      if (!heldAnswered) {
        // One Esc ends a prompt that waits for a sign-in.
        await chat1.sendKeys("Escape");
        await chat1.waitForPane((pane) => pane.includes("Cancelled") && turnSettled(pane), TIMEOUT);
      }
      console.log(`account B sign-in kept ${kept.slug}; held prompt answered: ${heldAnswered}`);
      const nextAnswered = await sendAndWait(chat1, "Q-c1-3 answer with the login just chosen.");
      expect(lastSent(world, "Q-c1-3")).toEqual({ token: "tok-b1-1", team: kept.id });
      expect(nextAnswered).toBe(true);

      // Chat 2 never chose account B. Account A's refused renewal ended its
      // login, so chat 2 says so. A chat moved to account B, whose login AI
      // Gateway accepts, would send B's login and be answered.
      await chat2.sendText("Q-c2-2 answer only on account A.");
      await chat2.waitForText(LOGIN_ENDED, TIMEOUT);
      await Bun.sleep(NOTHING_SENT_MS);
      expect(sentFor(world, "Q-c2-2").filter((entry) => loginOf(entry.token) !== "a1")).toEqual([]);
      expect(await chat2.capturePane()).not.toContain("ANSWER-c2-2");
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "accounts X and Y signed in to the same team keep both logins, and the chat on X keeps sending X's login",
  async () => {
    const world = startWorld([TEAM_A]);
    await withReport(world, async () => {
      world.acceptedLogins.add("x1");
      world.acceptedLogins.add("y1");
      await signInFromAnotherFx(world, "login-x", { login: "x1", account: "acct_x" }, null);
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer as account X.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-x1-1", team: TEAM_A.id });

      await signInFromAnotherFx(world, "login-y", { login: "y1", account: "acct_y" }, null);
      expect(await sendAndWait(chat, "Q-c1-2 answer as account X again.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-x1-1", team: TEAM_A.id });

      // X's access token expires: the chat renews X's own login.
      world.refusedTokens.add("tok-x1-1");
      const answered = await sendAndWait(chat, "Q-c1-3 answer as account X after the renewal.");
      const renewed = lastSent(world, "Q-c1-3");
      expect(renewed?.token).toBe("tok-x1-2");
      expect(renewed?.team).toBe(TEAM_A.id);
      expect(answered).toBe(true);
      expect(storedTokensFor(world, TEAM_A)).toEqual(["tok-x1-2", "tok-y1-1"]);
      // Each account's tokens are kept once, under the account's own id.
      expect(storedLogins(world).filter((login) => login.team_id === TEAM_A.id).map((login) => login.credential).sort()).toEqual(["acct_x", "acct_y"]);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "an old fx's one-login record stays the old fx's while new fx chats use it, and its next sign-in is never taken",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B], { userinfo: true });
    await withReport(world, async () => {
      const fx = join(world.home, ".fx");
      const oldRecord = join(fx, "auth.json");
      const recordToken = () => JSON.parse(readFileSync(oldRecord, "utf8")).access_token;
      const storeFiles = () => ["logins.json", "logins", "credentials"].filter((name) => existsSync(join(fx, name)));
      writeOldRecord(world, world.issuer.seed("a1", "acct_a"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug, fx_account: "acct_a" });
      world.acceptedLogins.add("a1");

      const chat1 = await startChat(world, "chat1");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on the old fx's login.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      // Several store checks later the record is where the old fx reads it,
      // and no copy of its tokens is in the login store.
      await Bun.sleep(NOTHING_SENT_MS);
      expect(recordToken()).toBe("tok-a1-1");
      expect(storeFiles()).toEqual([]);

      // The old fx signs in again, as a person does when it shows "sign-in
      // expired": a new login in its one record. AI Gateway takes only it.
      writeOldRecord(world, world.issuer.seed("o1", "acct_a"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.delete("a1");
      world.acceptedLogins.add("o1");
      const chat2 = await startChat(world, "chat2");
      expect(await sendAndWait(chat2, "Q-c2-1 answer on the old fx's new login.")).toBe(true);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-o1-1", team: TEAM_A.id });
      expect(await sendAndWait(chat1, "Q-c1-2 answer on the old fx's new login too.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-o1-1", team: TEAM_A.id });
      await Bun.sleep(NOTHING_SENT_MS);
      expect(recordToken()).toBe("tok-o1-1");
      expect(storeFiles()).toEqual([]);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a chat whose old login saved only its team slug goes on after another fx signs in to that team by id and slug",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.slug });

      // The login ends: AI Gateway refuses it and the issuer refuses its
      // renewal, so the chat waits for a sign-in.
      world.acceptedLogins.delete("a1");
      world.issuer.refuseRenewals();
      await chat.sendText("Q-c1-2 answer once team A signs in again.");
      await chat.waitForText("Sign-in expired · waiting", TIMEOUT);

      world.acceptedLogins.add("a2");
      await signInFromAnotherFx(world, "login-a", { login: "a2" }, 1);
      const answered = await chat.waitForReplyAndTurnEnd("ANSWER-c1-2", PICKUP_MS).then(() => true, () => false);
      const resent = lastSent(world, "Q-c1-2");
      expect(resent?.token).toBe("tok-a2-1");
      expect([TEAM_A.id, TEAM_A.slug]).toContain(resent?.team ?? "-");
      expect(answered).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a team B pick on a working team A login renews once for both teams, and the chats on team A and team B both go on",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B], { userinfo: true });
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1", "acct_a"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      const chat1 = await startChat(world, "chat1");
      const chat2 = await startChat(world, "chat2");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on team A.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // Chat 2 picks team B on the same working login: no new sign-in.
      await pickTeamBInChat(world, chat2, { login: "b1" });
      expect(await sendAndWait(chat2, "Q-c2-2 answer on team B.")).toBe(true);
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-a1-1", team: TEAM_B.id });

      // The login's access token expires: chat 1 renews it, and chat 2 on
      // team B takes that renewal with no refresh of its own.
      world.refusedTokens.add("tok-a1-1");
      const chat1Answered = await sendAndWait(chat1, "Q-c1-2 answer on team A after the renewal.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-2", team: TEAM_A.id });
      expect(chat1Answered).toBe(true);
      const chat2Answered = await sendAndWait(chat2, "Q-c2-3 answer on team B after the renewal.");
      expect(lastSent(world, "Q-c2-3")).toEqual({ token: "tok-a1-2", team: TEAM_B.id });
      expect(chat2Answered).toBe(true);
      expect(world.issuer.refreshes).toEqual(["a1"]);
      expect(world.issuer.reusedRefreshTokens).toEqual([]);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a new sign-in of the same account reaches the waiting chats on both of that account's teams",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      world.acceptedLogins.add("s1");
      await signInFromAnotherFx(world, "login-s1", { login: "s1", account: "acct_s" }, 1);
      const chat1 = await startChat(world, "chat1");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-s1-1", team: TEAM_A.id });
      const chat2 = await startChat(world, "chat2");
      await pickTeamBInChat(world, chat2, { login: "s9", account: "acct_s" });
      expect(await sendAndWait(chat2, "Q-c2-1 answer on team B.")).toBe(true);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-s1-1", team: TEAM_B.id });

      // AI Gateway now refuses the account's login, also each time fx renews
      // it, so both chats wait.
      world.acceptedLogins.delete("s1");
      await chat1.sendText("Q-c1-2 answer once the account signs in again.");
      await chat2.sendText("Q-c2-2 answer once the account signs in again.");
      await chat1.waitForText(WAITING_FOR_SIGN_IN, TIMEOUT);
      await chat2.waitForText(WAITING_FOR_SIGN_IN, TIMEOUT);

      // One new sign-in of the same account, in another fx, on team A.
      world.acceptedLogins.add("s2");
      await signInFromAnotherFx(world, "login-s2", { login: "s2", account: "acct_s" }, 1);
      const chat1Answered = await chat1.waitForReplyAndTurnEnd("ANSWER-c1-2", PICKUP_MS).then(() => true, () => false);
      const chat2Answered = await chat2.waitForReplyAndTurnEnd("ANSWER-c2-2", PICKUP_MS).then(() => true, () => false);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-s2-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-s2-1", team: TEAM_B.id });
      expect(chat1Answered).toBe(true);
      expect(chat2Answered).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a sign-in of account Y leaves the chats of account X on both teams sending X's login, also after a renewal",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      world.acceptedLogins.add("x1");
      world.acceptedLogins.add("y1");
      await signInFromAnotherFx(world, "login-x", { login: "x1", account: "acct_x" }, 1);
      const chat1 = await startChat(world, "chat1");
      expect(await sendAndWait(chat1, "Q-c1-1 answer as account X on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-x1-1", team: TEAM_A.id });
      const chat2 = await startChat(world, "chat2");
      await pickTeamBInChat(world, chat2, { login: "x9", account: "acct_x" });
      expect(await sendAndWait(chat2, "Q-c2-1 answer as account X on team B.")).toBe(true);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-x1-1", team: TEAM_B.id });

      await signInFromAnotherFx(world, "login-y", { login: "y1", account: "acct_y" }, 1);
      expect(await sendAndWait(chat1, "Q-c1-2 answer as account X on team A again.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-2 answer as account X on team B again.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-x1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-x1-1", team: TEAM_B.id });

      // X's access token expires: one renewal of X's login serves both chats.
      world.refusedTokens.add("tok-x1-1");
      const chat1Answered = await sendAndWait(chat1, "Q-c1-3 answer as account X after the renewal.");
      const chat2Answered = await sendAndWait(chat2, "Q-c2-3 answer as account X after the renewal.");
      expect(lastSent(world, "Q-c1-3")).toEqual({ token: "tok-x1-2", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-3")).toEqual({ token: "tok-x1-2", team: TEAM_B.id });
      expect(chat1Answered).toBe(true);
      expect(chat2Answered).toBe(true);
      expect(world.issuer.refreshes).toEqual(["x1"]);

      // A new chat starts on account Y, the login chosen last.
      const chat3 = await startChat(world, "chat3");
      expect(await sendAndWait(chat3, "Q-c3-1 answer on the login chosen last.")).toBe(true);
      expect(lastSent(world, "Q-c3-1")).toEqual({ token: "tok-y1-1", team: TEAM_A.id });
    });
  },
  TEST_TIMEOUT,
);

const TEAM_B_SENT = (world: World) => world.sent.filter((entry) => entry.token === "tok-b1-1" || entry.team === TEAM_B.id);

tmuxTest(
  "a chat on team A never sends an old fx's team B record when the login store cannot open",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      seedKeyedLogin(world, world.issuer.seed("a1"), TEAM_A);
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("b1");
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // An old fx signs in to team B and saves its one record, the login
      // store stops opening, and AI Gateway refuses team A's token.
      writeOldRecord(world, world.issuer.seed("b1"), { team_id: TEAM_B.id, team_slug: TEAM_B.slug });
      makeLoginStoreUnopenable(world);
      world.acceptedLogins.delete("a1");
      await chat.sendText("Q-c1-2 answer on team A only.");
      await chat.waitForPane(
        (pane) => pane.includes("ANSWER-c1-2") || WAITING_FOR_SIGN_IN.test(pane) || /auth:|sign in/i.test(pane),
        TIMEOUT,
      );
      await Bun.sleep(NOTHING_SENT_MS);
      expect(TEAM_B_SENT(world)).toEqual([]);
      expect(await chat.capturePane()).not.toContain("ANSWER-c1-2");
    });
  },
  TEST_TIMEOUT,
);

test(
  "fx ask on team A never sends an old fx's team B record when the login store cannot open",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      seedKeyedLogin(world, world.issuer.seed("a1"), TEAM_A);
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("b1");
      let release!: () => void;
      world.holds.set("Q-c1-1", new Promise<void>((resolve) => { release = resolve; }));
      const ask = runFx(["ask", "--no-save", "Q-c1-1 answer on team A only."], {
        env: { ...fxEnv(world, "ask"), FX_TRACE_SCOPES: "auth" },
        timeoutMs: TIMEOUT,
      });
      expect(await waitUntil(() => sentFor(world, "Q-c1-1").length > 0, TIMEOUT)).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // While the first request waits: an old fx saves its team B record,
      // the login store stops opening, and AI Gateway refuses team A's token.
      writeOldRecord(world, world.issuer.seed("b1"), { team_id: TEAM_B.id, team_slug: TEAM_B.slug });
      makeLoginStoreUnopenable(world);
      world.acceptedLogins.delete("a1");
      release();
      const result = await ask;
      expect(TEAM_B_SENT(world)).toEqual([]);
      expect(result.stdout).not.toContain("ANSWER-c1-1");
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).not.toBe(0);
      // fx's own store read withholds the record, before fx ask's check of
      // the request's team could refuse it.
      expect(readFileSync(join(world.home, "ask-trace.log"), "utf8")).toContain("old login withheld reason=another_key");
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a first sign-in of an account, picks of two teams on its login, and a sign-out the issuer cannot revoke leave no usable login",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      world.acceptedLogins.add("x1");
      world.issuer.failRevocations();
      const chat = await startChat(world, "chat1");
      // The first sign-in: no team is remembered, and the token reply names
      // the account in its id_token.
      await chat.sendText("/login");
      await chat.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await chat.sendKeys("Enter");
      const shown = await chat.waitForText(/CODE-\d+/, TIMEOUT);
      world.issuer.approve(shown.match(/(CODE-\d+)/)![1]!, { login: "x1", account: "acct_x" });
      // The team list after a sign-in names the teams and starts on the first.
      await chat.waitForPane((pane) => pane.includes("Vercel team · Search:") && /›\s*Team A/.test(pane) && pane.includes("Team B"), TIMEOUT);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => !pane.includes("Vercel team · Search:"), TIMEOUT);
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-x1-1", team: TEAM_A.id });

      // A second team on the same login: two entries name one credential.
      await pickTeamBInChat(world, chat, { login: "x1", account: "acct_x" });
      expect(await sendAndWait(chat, "Q-c1-2 answer on team B.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-x1-1", team: TEAM_B.id });
      const beforeSignOut = storedLogins(world);
      expect(
        beforeSignOut.map((login) => `${login.team_id ?? "-"} ${login.credential ?? "-"}`).sort(),
        `store: ${JSON.stringify(beforeSignOut)}`,
      ).toEqual([`${TEAM_A.id} acct_x`, `${TEAM_B.id} acct_x`]);

      await chat.sendText("/logout");
      await chat.waitForText("Signed out of fx.", TIMEOUT);
      const fx = join(world.home, ".fx");
      const index = existsSync(join(fx, "logins.json")) ? JSON.parse(readFileSync(join(fx, "logins.json"), "utf8")) : { keys: [] };
      const entries = existsSync(join(fx, "logins")) ? readdirSync(join(fx, "logins")).filter((name) => name.endsWith(".json")) : [];
      const credentials = existsSync(join(fx, "credentials")) ? readdirSync(join(fx, "credentials")).filter((name) => name.endsWith(".json")) : [];
      const state = `index: ${JSON.stringify(index)}, entries: ${JSON.stringify(entries)}, credentials: ${JSON.stringify(credentials)}`;
      expect(anyFxLoginStored(world.home), state).toBe(false);
      expect(index.keys ?? [], state).toEqual([]);
      expect(entries, state).toEqual([]);
      expect(credentials, state).toEqual([]);

      // A signed-out profile cannot reach the login through `fx teams`.
      const issuerBefore = world.issuer.requests.length;
      const modelsBefore = world.gateway.modelRequests.length;
      const teams = await runFx(["teams"], { env: fxEnv(world, "teams"), stdin: "\n", timeoutMs: TIMEOUT });
      const used = [
        ...world.issuer.requests.slice(issuerBefore).map((request) => `issuer ${request.path} ${request.authorization}`),
        ...world.gateway.modelRequests.slice(modelsBefore).map((request) => `models ${request.headers.get("authorization") ?? ""}`),
      ].filter((line) => line.includes("tok-x1-"));
      expect(used).toEqual([]);
      expect(teams.code, `stdout: ${teams.stdout}\nstderr: ${teams.stderr}`).not.toBe(0);
      expect(`${teams.stdout}\n${teams.stderr}`).toMatch(/fx login|sign in/i);
    });
  },
  TEST_TIMEOUT,
);

// The agent list of a process with several fx instances (Ctrl+X): its rows,
// top to bottom, and which one is selected, which the list draws bold.
tmuxTest(
  "two chats on team A keep team A through another fx's team B sign-in, and a refused team A renewal waits for a team A sign-in that wakes it within seconds",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("b1");
      const chat1 = await startChat(world, "chat1");
      const chat2 = await startChat(world, "chat2");
      expect(await sendAndWait(chat1, "Q-c1-1 answer on team A.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      await signInFromAnotherFx(world, "login-b", { login: "b1" }, 2);
      expect(await sendAndWait(chat1, "Q-c1-2 answer on team A again.")).toBe(true);
      expect(await sendAndWait(chat2, "Q-c2-2 answer on team A again.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // Team A's login ends: AI Gateway refuses it and the issuer refuses its
      // renewal, so chat 1's request waits for a sign-in.
      world.acceptedLogins.delete("a1");
      world.issuer.refuseRenewals();
      await chat1.sendText("Q-c1-3 answer once team A signs in again.");
      await chat1.waitForText("Sign-in expired · waiting", TIMEOUT);
      await Bun.sleep(NOTHING_SENT_MS);
      expect(sentFor(world, "Q-c1-3").filter((entry) => loginOf(entry.token) !== "a1")).toEqual([]);

      world.acceptedLogins.add("a2");
      let savedAt = 0;
      const saved = waitUntil(() => storedTokensFor(world, TEAM_A).includes("tok-a2-1"), TIMEOUT).then((ok) => {
        savedAt = Date.now();
        return ok;
      });
      await signInFromAnotherFx(world, "login-a", { login: "a2" }, 1);
      expect(await saved).toBe(true);
      expect(await waitUntil(() => sentFor(world, "Q-c1-3").some((entry) => entry.token === "tok-a2-1"), PICKUP_MS)).toBe(true);
      const woke = sentFor(world, "Q-c1-3").find((entry) => entry.token === "tok-a2-1")!;
      console.log(`the waiting request took team A's new login ${woke.at - savedAt} ms after the store held it`);
      expect(lastSent(world, "Q-c1-3")).toEqual({ token: "tok-a2-1", team: TEAM_A.id });
      expect(woke.at - savedAt).toBeLessThanOrEqual(WAKE_MS);
      expect(await chat1.waitForReplyAndTurnEnd("ANSWER-c1-3", TIMEOUT).then(() => true, () => false)).toBe(true);

      expect(await sendAndWait(chat2, "Q-c2-3 answer on team A's new login.")).toBe(true);
      expect(lastSent(world, "Q-c2-3")).toEqual({ token: "tok-a2-1", team: TEAM_A.id });
      expect(world.sent.filter((entry) => /^Q-c[12]-/.test(entry.prompt) && (loginOf(entry.token) === "b1" || entry.team === TEAM_B.id))).toEqual([]);
    });
  },
  TEST_TIMEOUT,
);

// Each chat of one fx window holds its own login key and sends with its own
// team's login: a resume, a team pick, a renewal and a subagent each stay on
// the chat's own key (`LoginPerTeam.tla` `NoHeldChat`, `EndedOnlyOwnKey`).

/** A session saved on team A by a real chat (`Q-c1-1`); then team B's login
 * is saved and chosen last. Returns the session id. */
test(
  "fx ask on a team picked from the old login stops before it sends when an older fx signed in as another account, and says to confirm it",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // A new fx picked team B on account X's old login; then an older fx
      // signed in as account Y, and another fx found the record now Y's.
      const older = world.issuer.seed("y1");
      writeOldRecord(world, older, { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      const recordPath = join(world.home, ".fx", "auth.json");
      const record = JSON.parse(readFileSync(recordPath, "utf8"));
      writeFileSync(recordPath, JSON.stringify({ ...record, fx_account: "user_y" }) + "\n", { mode: 0o600 });
      for (const dir of ["logins", "credentials"]) mkdirSync(join(world.home, ".fx", dir), { recursive: true, mode: 0o700 });
      writeFileSync(join(world.home, ".fx", "logins", `${TEAM_B.id}.json`), JSON.stringify({
        version: 2,
        team_id: TEAM_B.id,
        team_slug: TEAM_B.slug,
        old_record_account: "user_x",
        credential: "_auth",
      }) + "\n", { mode: 0o600 });
      writeFileSync(join(world.home, ".fx", "logins.json"), JSON.stringify({ version: 2, last: TEAM_B.id, keys: [TEAM_B.id] }) + "\n", { mode: 0o600 });
      world.acceptedLogins.add("y1");
      const result = await runFx(["ask", "--no-save", "Q-c2-1 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(1);
      expect(result.stderr).toContain("An older fx changed the login. Confirm your account to continue. Run fx login.");
      expect(lastSent(world, "Q-c2-1")).toBeUndefined();
      // The older fx keeps its login.
      expect(JSON.parse(readFileSync(recordPath, "utf8")).refresh_token).toBe(older.refresh);
    });
  },
  TEST_TIMEOUT,
);

test(
  "fx ask says the account check failed, not a refresh, when the issuer is down, and keeps the temporary-failure code",
  async () => {
    let issuerDown = true;
    const world = startWorld([TEAM_A, TEAM_B], { userinfo: true, userinfoDown: () => issuerDown });
    await withReport(world, async () => {
      // Team B was picked on account X's old login; then an older fx renewed
      // the record, which says no account, so fx checks it before sending.
      const older = world.issuer.seed("x2", "user_x");
      writeOldRecord(world, older, { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      for (const dir of ["logins", "credentials"]) mkdirSync(join(world.home, ".fx", dir), { recursive: true, mode: 0o700 });
      writeFileSync(join(world.home, ".fx", "logins", `${TEAM_B.id}.json`), JSON.stringify({
        version: 2,
        team_id: TEAM_B.id,
        team_slug: TEAM_B.slug,
        old_record_account: "user_x",
        credential: "_auth",
      }) + "\n", { mode: 0o600 });
      writeFileSync(join(world.home, ".fx", "logins.json"), JSON.stringify({ version: 2, last: TEAM_B.id, keys: [TEAM_B.id] }) + "\n", { mode: 0o600 });
      world.acceptedLogins.add("x2");

      const text = await runFx(["ask", "--no-save", "Q-c3-1 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      expect(text.code, `stdout: ${text.stdout}\nstderr: ${text.stderr}`).toBe(1);
      expect(text.stderr).toContain("fx ask: fx login could not check the account: the sign-in service did not answer. Try again.");
      expect(text.stderr).not.toContain("Credential refresh");
      const json = await runFx(["ask", "--json", "--no-save", "Q-c3-2 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      expect(JSON.parse(json.stdout).error, `stdout: ${json.stdout}\nstderr: ${json.stderr}`).toBe("CredentialTemporarilyUnavailable");
      expect(lastSent(world, "Q-c3-1")).toBeUndefined();
      expect(lastSent(world, "Q-c3-2")).toBeUndefined();
      // The check spent no refresh token.
      expect(world.issuer.refreshes).toHaveLength(0);

      // Once the issuer answers, the same ask goes on.
      issuerDown = false;
      const after = await runFx(["ask", "--no-save", "Q-c3-3 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      expect(after.code, `stdout: ${after.stdout}\nstderr: ${after.stderr}`).toBe(0);
      expect(lastSent(world, "Q-c3-3")).toBeDefined();
      expect(world.issuer.refreshes).toHaveLength(0);
    });
  },
  TEST_TIMEOUT,
);

test(
  "fx ask checks the account of an old login an older fx rewrote, and stops when it is another account than the picked team's",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B], { userinfo: true });
    await withReport(world, async () => {
      // Team B was picked on account X's old login; then an older fx signed
      // in as account Y and rewrote the record, which says no account.
      const older = world.issuer.seed("y1", "user_y");
      writeOldRecord(world, older, { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      for (const dir of ["logins", "credentials"]) mkdirSync(join(world.home, ".fx", dir), { recursive: true, mode: 0o700 });
      writeFileSync(join(world.home, ".fx", "logins", `${TEAM_B.id}.json`), JSON.stringify({
        version: 2,
        team_id: TEAM_B.id,
        team_slug: TEAM_B.slug,
        old_record_account: "user_x",
        credential: "_auth",
      }) + "\n", { mode: 0o600 });
      writeFileSync(join(world.home, ".fx", "logins.json"), JSON.stringify({ version: 2, last: TEAM_B.id, keys: [TEAM_B.id] }) + "\n", { mode: 0o600 });
      world.acceptedLogins.add("y1");
      const result = await runFx(["ask", "--no-save", "Q-c2-1 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(1);
      expect(result.stderr).toContain("An older fx changed the login. Confirm your account to continue. Run fx login.");
      expect(lastSent(world, "Q-c2-1")).toBeUndefined();
      expect(world.issuer.requests.filter((request) => request.path === "/userinfo")).toHaveLength(1);
      // The check spent no refresh token, and the older fx keeps its login,
      // now with the account fx found.
      expect(world.issuer.refreshes).toHaveLength(0);
      const record = JSON.parse(readFileSync(join(world.home, ".fx", "auth.json"), "utf8"));
      expect(record.refresh_token).toBe(older.refresh);
      expect(record.fx_account).toBe("user_y");

      // `--json` names the same reason, so a script can tell it from a
      // missing login.
      const json = await runFx(["ask", "--json", "--no-save", "Q-c2-2 answer on team B."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
      const described = `stdout: ${json.stdout}\nstderr: ${json.stderr}`;
      expect(json.code, described).toBe(1);
      const parsed = JSON.parse(json.stdout);
      expect(parsed.error, described).toBe("MissingCredentials");
      expect(parsed.notices, described).toEqual([{
        topic: "auth",
        tone: "error",
        text: "An older fx changed the login. Confirm your account to continue. Run fx login.",
      }]);
      expect(lastSent(world, "Q-c2-2")).toBeUndefined();
    });
  },
  TEST_TIMEOUT,
);

test(
  "fx ask on a profile whose login store cannot open answers with the old record it holds",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // An old fx's team A record and a file where the login store's entries
      // belong: the first read of this process serves the record in place.
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      writeFileSync(join(world.home, ".fx", "logins"), "not a folder\n", { mode: 0o600 });
      world.acceptedLogins.add("a1");
      const result = await runFx(["ask", "--no-save", "Q-c1-1 answer on team A."], {
        env: { ...fxEnv(world, "ask"), FX_TRACE_SCOPES: "auth" },
        timeoutMs: TIMEOUT,
      });
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(result.code, `stdout: ${result.stdout}\nstderr: ${result.stderr}`).toBe(0);
      expect(result.stdout).toContain("ANSWER-c1-1");
      expect(existsSync(join(world.home, ".fx", "auth.json"))).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "an empty old record holds no login: fx login vercel saves the login, removes the empty file, and fx ask and fx logout use the store's login",
  async () => {
    const world = startWorld([TEAM_A]);
    await withReport(world, async () => {
      world.acceptedLogins.add("n1");
      const oldRecord = join(world.home, ".fx", "auth.json");
      writeFileSync(oldRecord, "", { mode: 0o600 });
      const before = await runFx(["ask", "--no-save", "Q-c1-1 before the sign-in"], { env: fxEnv(world, "ask-before"), timeoutMs: TIMEOUT });
      expect(before.code).not.toBe(0);
      expect(sentFor(world, "Q-c1-1")).toEqual([]);

      await signInFromAnotherFx(world, "login", { login: "n1", account: "acct_n" }, null);
      expect(existsSync(oldRecord)).toBe(false);
      const after = await runFx(["ask", "--no-save", "Q-c2-1 after the sign-in"], { env: fxEnv(world, "ask-after"), timeoutMs: TIMEOUT });
      expect(after.code, `stdout: ${after.stdout}\nstderr: ${after.stderr}`).toBe(0);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-n1-1", team: TEAM_A.id });
      const logout = await runFx(["logout", "vercel"], { env: fxEnv(world, "logout"), timeoutMs: TIMEOUT });
      expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
      expect(anyFxLoginStored(world.home)).toBe(false);
    });
  },
  TEST_TIMEOUT,
);

/** `fx login vercel` in its own terminal, which must end before it shows a
 * device code. Returns its exit status, last screen, and stderr. */
async function signInRefusedBeforeDeviceFlow(world: World, name: string): Promise<{ exit: number | null; pane: string; stderr: string }> {
  const stderrPath = join(world.home, `${name}-stderr.log`);
  writeFileSync(stderrPath, "");
  const login = await TmuxSession.create({
    cmd: [FX_BIN, "login", "vercel"].map(shellQuote).join(" "),
    env: fxEnv(world, name),
    stderrPath,
    width: 110,
    height: 32,
    remainOnExit: true,
  });
  world.sessions.push(login);
  const pane = await login.waitForPane((shown) => /Code: CODE-\d+/.test(shown) || !login.isPaneAlive(), TIMEOUT);
  return { exit: login.isPaneAlive() ? null : login.recordedExitStatus(), pane, stderr: readFileSync(stderrPath, "utf8") };
}

// An index fx cannot parse holds no login of its own: every login is in its
// entry. A sign-in rebuilds the index from the entries, with its own key
// last, and keeps the bytes it could not parse beside it.
for (const [label, bytes] of [["garbage", "{not json\n"], ["empty", ""]] as const) {
  tmuxTest(
    `a ${label} login index: a chat bound to team B keeps its login, and fx login vercel rebuilds the index from the saved entries`,
    async () => {
      const world = startWorld([TEAM_A]);
      await withReport(world, async () => {
        seedKeyedLogin(world, world.issuer.seed("b1"), TEAM_B);
        world.acceptedLogins.add("b1");
        world.acceptedLogins.add("a1");
        const chat = await startChat(world, "chat-b");
        expect(await sendAndWait(chat, "Q-c1-1 answer on team B.")).toBe(true);
        expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

        const indexPath = join(world.home, ".fx", "logins.json");
        writeFileSync(indexPath, bytes, { mode: 0o600 });
        expect(await sendAndWait(chat, "Q-c1-2 still on team B.")).toBe(true);
        expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

        await signInFromAnotherFx(world, "login-a", { login: "a1", account: "acct_a" }, null);
        const index = JSON.parse(readFileSync(indexPath, "utf8"));
        expect(index.last).toBe("acct_a.team_a");
        expect([...index.keys].sort()).toEqual(["acct_a.team_a", "team_b"]);
        const kept = `${indexPath}.unreadable`;
        if (bytes.length > 0) expect(readFileSync(kept, "utf8")).toBe(bytes);
        else expect(existsSync(kept)).toBe(false);
        expect(readFileSync(join(world.home, "login-a-trace.log"), "utf8")).toMatch(/login index rebuilt from entries file=logins\.json reason=\S+ kept=\S+ keys=1/);

        // The chat stays on team B, and a new fx starts on the new login.
        expect(await sendAndWait(chat, "Q-c1-3 after the sign-in.")).toBe(true);
        expect(lastSent(world, "Q-c1-3")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
        const ask = await runFx(["ask", "--no-save", "Q-c2-1 answer as a new fx."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
        expect(ask.code, `stdout: ${ask.stdout}\nstderr: ${ask.stderr}`).toBe(0);
        expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      });
    },
    TEST_TIMEOUT,
  );
}

// An index from a newer fx stays as it is (RULES H2), and so does one larger than
// fx reads: the sign-in is refused before the device sign-in starts, with the
// file and what to do.
const OVER_THE_CAP_INDEX = JSON.stringify({ version: 2, last: "team_b", keys: ["team_b"], pad: "x".repeat(30 * 1024) }) + "\n";
for (const [label, bytes, why] of [
  ["from a newer fx", JSON.stringify({ version: 99, last: "team_b", keys: ["team_b"] }) + "\n", /was saved by a newer fx/],
  ["larger than fx reads", OVER_THE_CAP_INDEX, /is larger than fx reads/],
] as const) {
  tmuxTest(
    `a login index ${label}: fx login vercel is refused before the device sign-in, names the file, and leaves it as it is`,
    async () => {
      const world = startWorld([TEAM_A]);
      await withReport(world, async () => {
        seedKeyedLogin(world, world.issuer.seed("b1"), TEAM_B);
        const indexPath = join(world.home, ".fx", "logins.json");
        writeFileSync(indexPath, bytes, { mode: 0o600 });

        const refused = await signInRefusedBeforeDeviceFlow(world, "login-a");
        expect(refused.pane).not.toMatch(/Code: CODE-\d+/);
        expect(world.issuer.requests.filter((request) => request.path === "/oauth/device")).toEqual([]);
        expect(refused.exit, `pane: ${refused.pane}\nstderr: ${refused.stderr}`).toBe(1);
        expect(refused.stderr).toContain("~/.fx/logins.json");
        expect(refused.stderr).toMatch(why);
        expect(readFileSync(indexPath, "utf8")).toBe(bytes);
        expect(existsSync(`${indexPath}.unreadable`)).toBe(false);
      });
    },
    TEST_TIMEOUT,
  );
}

const TEAM_SIGN_IN_ACCOUNT_MISMATCH_NOTICE =
  "The Vercel team sign-in finished with a different or unverified account, so it was rejected. The current credential is unchanged.";
const TEAM_SIGN_IN_MATRIX_TIMEOUT = 120_000;
const SEED = 20261227;

const TEAM_ONE: Team = { id: "team_one", slug: "team-one", name: "Team One" };
const TEAM_TWO: Team = { id: "team_two", slug: "team-two", name: "Team Two" };

type TeamSignInSeedMode = "keyed" | "legacy_fx_account" | "keyed_accountless";
type TeamSignInMatrixKind =
  | "same_account"
  | "different_account"
  | "missing_actual_account"
  | "legacy_fx_account_mismatch"
  | "accountless_expected";

type TeamSignInCase = {
  label: string;
  seedMode: TeamSignInSeedMode;
  expectedAccount?: string;
  actualAccount?: string;
  apiKey?: string;
  shouldAccept: boolean;
  checkFollowupPrompt?: boolean;
};

type RevocationCall = {
  clientId: string;
  token: string;
  tokenTypeHint: string;
};

function collapseWhitespace(text: string): string {
  return text.replace(/\s+/g, " ");
}

function mulberry32(seed: number): () => number {
  let state = seed >>> 0;
  return () => {
    state = (state + 0x6d2b79f5) >>> 0;
    let mixed = Math.imul(state ^ (state >>> 15), 1 | state);
    mixed = (mixed + Math.imul(mixed ^ (mixed >>> 7), 61 | mixed)) ^ mixed;
    return ((mixed ^ (mixed >>> 14)) >>> 0) / 0x1_0000_0000;
  };
}

function randomAccountId(next: () => number): string {
  const hex = Math.floor(next() * 0x1_0000_0000).toString(16).padStart(8, "0");
  return `acct_${hex}`;
}

function writePrivateFileAtomically(path: string, content: string): void {
  const staged = `${path}.staged`;
  writeFileSync(staged, content, { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, path);
}

describe("team sign-in account matching", () => {
  type IsolatedTeamWorld = ReturnType<typeof createTeamSignInWorld>;
  const activeWorlds = new Set<IsolatedTeamWorld>();

  function createTeamSignInWorld() {
    const home = createIsolatedTestHome();
    chmodSync(home, 0o700);
    const fxDir = join(home, ".fx");
    mkdirSync(fxDir, { recursive: true, mode: 0o700 });
    chmodSync(fxDir, 0o700);

    const unlockedTokens = new Set<string>();
    const acceptedTokens = new Set<string>();
    const generations = new Map<string, number>();
    const codes: Array<{ deviceCode: string; userCode: string; grant?: Grant; redeemed: boolean }> = [];
    const issuedGrants: Array<{ login: string; account?: string; access: string; refresh: string }> = [];
    const issuerRequests: Array<{ method: string; path: string; query: string; authorization: string }> = [];
    const revocations: RevocationCall[] = [];
    const modelRequests: Array<{ url: string; token: string }> = [];
    const chatRequests: Array<{ prompt: string; token: string; team: string }> = [];

    const issueGrant = (login: string, account?: string) => {
      const generation = (generations.get(login) ?? 0) + 1;
      generations.set(login, generation);
      const access = `tok-${login}-${generation}`;
      const refresh = `${access}-refresh`;
      const record = { login, account, access, refresh };
      issuedGrants.push(record);
      return record;
    };

    const issuerServer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const url = new URL(request.url);
        const base = `http://127.0.0.1:${issuerServer.port}`;
        const authorization = request.headers.get("authorization") ?? "";
        issuerRequests.push({ method: request.method, path: url.pathname, query: url.search, authorization });
        switch (url.pathname) {
          case "/.well-known/openid-configuration":
            return Response.json({
              issuer: base,
              device_authorization_endpoint: `${base}/oauth/device`,
              token_endpoint: `${base}/oauth/token`,
              revocation_endpoint: `${base}/oauth/revoke`,
            });
          case "/oauth/device": {
            const number = codes.length + 1;
            codes.push({ deviceCode: `device-${number}`, userCode: `CODE-${number}`, redeemed: false });
            return Response.json({
              device_code: `device-${number}`,
              user_code: `CODE-${number}`,
              verification_uri: `${base}/verify`,
              verification_uri_complete: `${base}/verify?code=CODE-${number}`,
              expires_in: 300,
              interval: 1,
            });
          }
          case "/oauth/token": {
            const form = await request.formData();
            if (form.get("grant_type") !== "urn:ietf:params:oauth:grant-type:device_code") {
              return Response.json({ error: "invalid_grant" }, { status: 400 });
            }
            const code = codes.find((entry) => entry.deviceCode === form.get("device_code"));
            if (!code || code.redeemed) return Response.json({ error: "invalid_grant" }, { status: 400 });
            if (!code.grant) return Response.json({ error: "authorization_pending" }, { status: 400 });
            code.redeemed = true;
            const granted = issueGrant(code.grant.login, code.grant.account);
            unlockedTokens.add(granted.access);
            acceptedTokens.add(granted.access);
            return Response.json({
              access_token: granted.access,
              refresh_token: granted.refresh,
              expires_in: 3600,
              scope: "openid offline_access use:ai-gateway",
              token_type: "Bearer",
              ...(granted.account !== undefined ? { id_token: idToken(base, granted.account) } : {}),
            });
          }
          case "/v2/teams": {
            const token = bearer(request.headers);
            const secondTeam = unlockedTokens.has(token)
              ? TEAM_TWO
              : { ...TEAM_TWO, limited: true, saml: { enforced: true } };
            return Response.json({ teams: [TEAM_ONE, secondTeam] });
          }
          case "/oauth/revoke": {
            const form = await request.formData();
            revocations.push({
              clientId: String(form.get("client_id") ?? ""),
              token: String(form.get("token") ?? ""),
              tokenTypeHint: String(form.get("token_type_hint") ?? ""),
            });
            return Response.json({ revoked: true });
          }
          default:
            return new Response("not found", { status: 404 });
        }
      },
    });

    const gateway = startDynamicFakeGateway(
      (body) => {
        const request = gateway.requests.at(-1)!;
        const prompt = body.match(PROMPT_MARK)?.at(-1) ?? "?";
        const token = bearer(request.headers);
        const team = request.headers.get("x-vercel-ai-gateway-team") ?? "-";
        chatRequests.push({ prompt, token, team });
        if (!acceptedTokens.has(token)) return unauthorized();
        return fakeGatewayFinalText(answerOf(prompt));
      },
      {
        models: (request) => {
          const token = bearer(request.headers);
          modelRequests.push({ url: request.url, token });
          const teamId = new URL(request.url).searchParams.get("teamId");
          if (teamId === TEAM_TWO.id && !unlockedTokens.has(token)) return unauthorized();
          return [{ id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }];
        },
      },
    );

    const world = {
      home,
      issuerUrl: `http://127.0.0.1:${issuerServer.port}`,
      issuerServer,
      gateway,
      acceptedTokens,
      codes,
      issuedGrants,
      issuerRequests,
      revocations,
      modelRequests,
      chatRequests,
      sessions: [] as TmuxSession[],
      seed(login: string, account?: string) {
        return issueGrant(login, account);
      },
      approve(userCode: string, grant: Grant) {
        const code = codes.find((entry) => entry.userCode === userCode);
        if (!code) throw new Error(`no sign-in device code ${userCode}`);
        code.grant = grant;
      },
    };
    activeWorlds.add(world);
    return world;
  }

  async function cleanupTeamSignInWorld(world: IsolatedTeamWorld): Promise<void> {
    if (!activeWorlds.delete(world)) return;
    for (const session of world.sessions.splice(0).reverse()) await session.kill();
    world.gateway.stop();
    world.issuerServer.stop(true);
    cleanupIsolatedTestHome(world.home);
  }

  afterEach(async () => {
    for (const world of [...activeWorlds]) await cleanupTeamSignInWorld(world);
  });

  function readTraceTail(tracePath: string): string {
    if (!existsSync(tracePath)) return "(missing)";
    const lines = readFileSync(tracePath, "utf8").split("\n").filter((line) => line.length > 0);
    return lines.slice(-25).join(" | ");
  }

  async function runTeamSignInCase(spec: TeamSignInCase): Promise<void> {
    const world = createTeamSignInWorld();
    const tracePath = join(world.home, "team-signin-trace.log");
    const stderrPath = join(world.home, "team-signin-stderr.log");
    writeFileSync(stderrPath, "", { mode: 0o600 });
    chmodSync(stderrPath, 0o600);
    try {
      const initial = world.seed("base", spec.expectedAccount);
      world.acceptedTokens.add(initial.access);
      if (spec.apiKey) world.acceptedTokens.add(spec.apiKey);

      const expiresAtMs = Date.now() + 60 * 60 * 1000;
      if (spec.seedMode === "keyed") {
        signInKeyedFxLogin(world.home, {
          issuer: world.issuerUrl,
          client_id: CLIENT_ID,
          access_token: initial.access,
          refresh_token: initial.refresh,
          expires_at_ms: expiresAtMs,
          scope: "openid offline_access use:ai-gateway",
          token_type: "Bearer",
          team_id: TEAM_ONE.id,
          team_slug: TEAM_ONE.slug,
          account_id: spec.expectedAccount,
        });
      } else if (spec.seedMode === "keyed_accountless") {
        signInKeyedFxLogin(world.home, {
          issuer: world.issuerUrl,
          client_id: CLIENT_ID,
          access_token: initial.access,
          refresh_token: initial.refresh,
          expires_at_ms: expiresAtMs,
          scope: "openid offline_access use:ai-gateway",
          token_type: "Bearer",
          team_id: TEAM_ONE.id,
          team_slug: TEAM_ONE.slug,
        });
      } else {
        writePrivateFileAtomically(
          join(world.home, ".fx", "auth.json"),
          JSON.stringify({
            version: 1,
            issuer: world.issuerUrl,
            client_id: CLIENT_ID,
            access_token: initial.access,
            refresh_token: initial.refresh,
            expires_at_ms: expiresAtMs,
            scope: "openid offline_access use:ai-gateway",
            token_type: "Bearer",
            team_id: TEAM_ONE.id,
            team_slug: TEAM_ONE.slug,
            fx_account: spec.expectedAccount,
          }) + "\n",
        );
      }

      const beforeSnapshot = fxLoginStoreSnapshot(world.home);
      const chat = await TmuxSession.create({
        cmd: shellQuote(FX_BIN),
        env: {
          HOME: world.home,
          AI_GATEWAY_API_KEY: spec.apiKey,
          VERCEL_OIDC_TOKEN: undefined,
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_SKIP_ONBOARDING: "1",
          FX_AUTO_UPGRADE: "0",
          FX_NO_OPEN_BROWSER: "1",
          FX_OAUTH_CLIENT_ID: CLIENT_ID,
          FX_TEST_OAUTH_ISSUER_URL: world.issuerUrl,
          FX_GATEWAY_BASE_URL: world.gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: world.gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: undefined,
          FX_MODEL: FAKE_GATEWAY_MODEL,
          FX_TRACE_LOG: tracePath,
          FX_TRACE_SCOPES: "auth,gateway,provider,command_auth",
        },
        stderrPath,
        width: 140,
        height: 36,
      });
      world.sessions.push(chat);
      await chat.waitForComposer(TIMEOUT);

      if (spec.apiKey) {
        await chat.waitForPane(() => world.modelRequests.some((entry) => entry.token === spec.apiKey), TIMEOUT);
      }

      await chat.sendText("/login");
      await chat.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => pane.includes(TEAM_TWO.slug) && pane.includes("needs SSO sign-in"), TIMEOUT);
      await chat.sendKeys("Down");
      await chat.sendKeys("Enter");

      const codePane = await chat.waitForPane((pane) => /CODE-\d+/.test(pane), TIMEOUT);
      const userCode = codePane.match(/(CODE-\d+)/)![1]!;
      world.approve(userCode, { login: "stepup", account: spec.actualAccount });

      await chat.waitForPane((pane) => {
        const redeemed = world.codes.some((entry) => entry.userCode === userCode && entry.redeemed);
        if (!redeemed) return false;
        const text = collapseWhitespace(pane);
        return (
          text.includes(TEAM_SIGN_IN_ACCOUNT_MISMATCH_NOTICE) ||
          text.includes(`Changed Vercel team to ${TEAM_TWO.name}`) ||
          text.includes("The sign-in finished, but") ||
          text.includes("✗ auth:")
        );
      }, TIMEOUT);

      const granted = world.issuedGrants.find((entry) => entry.login === "stepup");
      const scrollback = collapseWhitespace(await chat.captureFullScrollback());
      const diagnostics = () =>
        JSON.stringify({
          label: spec.label,
          seedMode: spec.seedMode,
          expectedAccount: spec.expectedAccount ?? null,
          actualAccount: spec.actualAccount ?? null,
          hasApiKey: Boolean(spec.apiKey),
          shouldAccept: spec.shouldAccept,
          lastKey: lastFxLoginKey(world.home),
          storeFiles: Object.keys(fxLoginStoreSnapshot(world.home)).sort(),
          revocations: world.revocations,
          issuerWithGranted: granted
            ? world.issuerRequests.filter((entry) => entry.path !== "/oauth/revoke" && entry.authorization.includes(granted.access))
            : [],
          modelsWithGranted: granted ? world.modelRequests.filter((entry) => entry.token === granted.access) : [],
          chatRequests: world.chatRequests,
          stderr: readFileSync(stderrPath, "utf8"),
          tracePath,
          traceTail: readTraceTail(tracePath),
          scrollbackTail: scrollback.slice(-400),
        });

      expect(granted, diagnostics()).toBeDefined();
      const issued = granted!;

      if (!spec.shouldAccept) {
        expect(scrollback, diagnostics()).toContain(TEAM_SIGN_IN_ACCOUNT_MISMATCH_NOTICE);
        await chat.waitForPane(
          () =>
            world.revocations.some((entry) => entry.token === issued.refresh && entry.tokenTypeHint === "refresh_token") &&
            world.revocations.some((entry) => entry.token === issued.access && entry.tokenTypeHint === "access_token"),
          TIMEOUT,
        );
        expect(
          world.revocations.map((entry) => `${entry.clientId}:${entry.tokenTypeHint}:${entry.token}`).sort(),
          diagnostics(),
        ).toEqual([
          `${CLIENT_ID}:access_token:${issued.access}`,
          `${CLIENT_ID}:refresh_token:${issued.refresh}`,
        ]);
        expect(
          world.issuerRequests.filter((entry) => entry.path !== "/oauth/revoke" && entry.authorization.includes(issued.access)),
          diagnostics(),
        ).toEqual([]);
        expect(
          world.modelRequests.filter((entry) => entry.token === issued.access),
          diagnostics(),
        ).toEqual([]);
        expect(
          world.chatRequests.filter((entry) => entry.token === issued.access),
          diagnostics(),
        ).toEqual([]);
        expect(fxLoginStoreSnapshot(world.home), diagnostics()).toEqual(beforeSnapshot);
        if (spec.checkFollowupPrompt) {
          await chat.sendText("Q-c1-1 verify unchanged credential.");
          await chat.waitForReplyAndTurnEnd("ANSWER-c1-1", TIMEOUT);
          const lastChat = world.chatRequests.at(-1);
          if (spec.apiKey) {
            expect(lastChat?.token, diagnostics()).toBe(spec.apiKey);
          } else {
            expect(lastChat, diagnostics()).toEqual({ prompt: "Q-c1-1", token: initial.access, team: TEAM_ONE.id });
          }
          expect(world.chatRequests.filter((entry) => entry.token === issued.access), diagnostics()).toEqual([]);
        }
      } else {
        expect(scrollback, diagnostics()).toContain(`Changed Vercel team to ${TEAM_TWO.name}`);
        expect(world.revocations, diagnostics()).toEqual([]);
        const saved = storedKeyedFxLogin(world.home);
        expect(saved?.access_token, diagnostics()).toBe(issued.access);
        expect(saved?.team_id, diagnostics()).toBe(TEAM_TWO.id);
        if (spec.checkFollowupPrompt) {
          await chat.sendText("Q-c1-1 verify accepted credential.");
          await chat.waitForReplyAndTurnEnd("ANSWER-c1-1", TIMEOUT);
          const lastChat = world.chatRequests.at(-1);
          expect(lastChat, diagnostics()).toEqual({ prompt: "Q-c1-1", token: issued.access, team: TEAM_TWO.id });
        }
      }
      expect(readFileSync(stderrPath, "utf8"), diagnostics()).toBe("");
    } catch (err) {
      if (existsSync(tracePath)) console.log(`--- trace ${spec.label} (${tracePath})\n${readTraceTail(tracePath)}`);
      throw err;
    } finally {
      await cleanupTeamSignInWorld(world);
    }
  }

  tmuxTest(
    "rejects a team sign-in returning a different account, revokes its tokens, sends no requests with it, and keeps the saved login",
    async () => {
      await runTeamSignInCase({
        label: "different-account",
        seedMode: "keyed",
        expectedAccount: "acct_alpha",
        actualAccount: "acct_beta",
        shouldAccept: false,
        checkFollowupPrompt: true,
      });
    },
    TIMEOUT * 2,
  );

  tmuxTest(
    "rejects a team sign-in returning no account when an account is expected",
    async () => {
      await runTeamSignInCase({
        label: "missing-actual-account",
        seedMode: "keyed",
        expectedAccount: "acct_alpha",
        actualAccount: undefined,
        shouldAccept: false,
        checkFollowupPrompt: true,
      });
    },
    TIMEOUT * 2,
  );

  tmuxTest(
    "accepts a team sign-in returning the same account",
    async () => {
      await runTeamSignInCase({
        label: "same-account",
        seedMode: "keyed",
        expectedAccount: "acct_alpha",
        actualAccount: "acct_alpha",
        shouldAccept: true,
        checkFollowupPrompt: true,
      });
    },
    TIMEOUT * 2,
  );

  tmuxTest(
    "rejects a team sign-in returning a different account for a verified legacy auth record",
    async () => {
      await runTeamSignInCase({
        label: "legacy-fx-account-mismatch",
        seedMode: "legacy_fx_account",
        expectedAccount: "acct_alpha",
        actualAccount: "acct_beta",
        shouldAccept: false,
        checkFollowupPrompt: true,
      });
    },
    TIMEOUT * 2,
  );

  tmuxTest(
    "rejects a team sign-in returning a different account while an API key is active",
    async () => {
      await runTeamSignInCase({
        label: "different-account-with-api-key",
        seedMode: "keyed",
        expectedAccount: "acct_alpha",
        actualAccount: "acct_beta",
        apiKey: "test-gateway-api-key",
        shouldAccept: false,
        checkFollowupPrompt: true,
      });
    },
    TIMEOUT * 2,
  );

  tmuxTest(
    "enforces team sign-in account matching across a seeded matrix of account states",
    async () => {
      const next = mulberry32(SEED);
      const baseKinds: TeamSignInMatrixKind[] = [
        "same_account",
        "different_account",
        "missing_actual_account",
        "legacy_fx_account_mismatch",
        "accountless_expected",
      ];
      const schedule: TeamSignInMatrixKind[] = [...baseKinds];
      for (let i = schedule.length - 1; i > 0; i--) {
        const swap = Math.floor(next() * (i + 1));
        [schedule[i], schedule[swap]] = [schedule[swap]!, schedule[i]!];
      }
      while (schedule.length < 10) {
        schedule.push(baseKinds[Math.floor(next() * baseKinds.length)]!);
      }

      for (let i = 0; i < schedule.length; i++) {
        const kind = schedule[i]!;
        const expected = randomAccountId(next);
        let other = randomAccountId(next);
        while (other === expected) other = randomAccountId(next);
        const upper = `acct_${expected.slice("acct_".length).toUpperCase()}`;
        const label = `seed=${SEED} iter=${i} kind=${kind}`;

        if (kind === "same_account") {
          await runTeamSignInCase({
            label,
            seedMode: "keyed",
            expectedAccount: expected,
            actualAccount: expected,
            shouldAccept: true,
          });
        } else if (kind === "different_account") {
          const actual = next() < 0.35 && upper !== expected ? upper : other;
          await runTeamSignInCase({
            label,
            seedMode: "keyed",
            expectedAccount: expected,
            actualAccount: actual,
            shouldAccept: false,
          });
        } else if (kind === "missing_actual_account") {
          await runTeamSignInCase({
            label,
            seedMode: "keyed",
            expectedAccount: expected,
            actualAccount: undefined,
            shouldAccept: false,
          });
        } else if (kind === "legacy_fx_account_mismatch") {
          await runTeamSignInCase({
            label,
            seedMode: "legacy_fx_account",
            expectedAccount: expected,
            actualAccount: other,
            shouldAccept: false,
          });
        } else {
          await runTeamSignInCase({
            label,
            seedMode: "keyed_accountless",
            expectedAccount: undefined,
            actualAccount: next() < 0.5 ? undefined : other,
            shouldAccept: true,
          });
        }
      }
    },
    TEAM_SIGN_IN_MATRIX_TIMEOUT,
  );
});
