// Vercel logins kept per team: real fx processes share one profile with the
// file store (FX_DISABLE_KEYCHAIN=1). A fake AI Gateway records the bearer
// token and team of every request, tagged with the prompt it carries, and a
// fake Vercel issuer runs device sign-ins that the test approves as a person
// does in the browser. Each test seeds its first login as the old one-login
// record (`~/.fx/auth.json`, version 1), so the same seed works for an fx that
// keeps one login and for one that moves it into its keyed store at start.
//
// Tokens are named `tok-<login>-<generation>`: `tok-a1-1` is login a1 as
// issued, `tok-a1-2` is its first renewal. A new sign-in is a new login.
import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, FX_BIN, runFx } from "../evals/eval-helpers";
import { bearer, unauthorized } from "./fx-login-fakes";
import { anyFxLoginStored, signInKeyedFxLogin } from "./fx-login-store";
import { rootSessionIds } from "./saved-sessions";
import {
  FAKE_GATEWAY_MODEL,
  fakeGatewaySse,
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
// fx moves the old record soon after it starts, off the first paint.
const MOVE_MS = 10_000;
const CLIENT_ID = "test-client";
// The id of a credential whose login names no account.
const MOVED_CREDENTIAL_ID = /^c[0-9a-f]{16}$/;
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
function startIssuer(teams: Team[]) {
  const generations = new Map<string, number>();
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
          });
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
    seed(login: string) {
      return issue(login);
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

function startWorld(teams: Team[]) {
  const home = createIsolatedTestHome();
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  chmodSync(join(home, ".fx"), 0o700);
  const issuer = startIssuer(teams);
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
  team: { team_id?: string; team_slug?: string },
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
  const read = (file: string) => JSON.parse(readFileSync(join(fx, file), "utf8"));
  if (existsSync(join(fx, "auth.json"))) logins.push({ file: "auth.json", ...read("auth.json") });
  const index = existsSync(join(fx, "logins.json")) ? read("logins.json") : null;
  const listed = new Set<string>(index?.keys ?? []);
  if (!existsSync(join(fx, "logins")) || !statSync(join(fx, "logins")).isDirectory()) return logins;
  for (const name of readdirSync(join(fx, "logins")).sort()) {
    if (!name.endsWith(".json") || !listed.has(name.slice(0, -".json".length))) continue;
    const entry = read(join("logins", name));
    const credentialFile = typeof entry.credential === "string" && /^[A-Za-z0-9_-]+$/.test(entry.credential)
      ? join("credentials", `${entry.credential}.json`)
      : undefined;
    const credential = credentialFile && existsSync(join(fx, credentialFile)) ? read(credentialFile) : {};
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
  "an old fx's one-login record moves into the keyed store, and its next record moves again",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const fx = join(world.home, ".fx");
      const oldRecord = join(fx, "auth.json");
      const readJson = (path: string) => JSON.parse(readFileSync(join(fx, path), "utf8"));
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("o1");

      const chat1 = await startChat(world, "chat1");
      expect(await waitUntil(() => !existsSync(oldRecord), MOVE_MS)).toBe(true);
      // The entry holds no token; it names the credential that holds them.
      // The old record names no account, so the credential's id is `c` and
      // 16 hex digits.
      const entryA = readJson("logins/team_a.json");
      expect(entryA).toEqual({ version: 2, team_id: TEAM_A.id, team_slug: TEAM_A.slug, credential: expect.stringMatching(MOVED_CREDENTIAL_ID) });
      expect(readJson(`credentials/${entryA.credential}.json`)).toEqual({
        version: 2,
        issuer: world.issuer.url,
        client_id: CLIENT_ID,
        access_token: "tok-a1-1",
        refresh_token: "tok-a1-1-refresh",
        expires_at_ms: expect.any(Number),
        scope: "openid offline_access use:ai-gateway",
        token_type: "Bearer",
      });
      expect(statSync(join(fx, "logins", "team_a.json")).mode & 0o777).toBe(0o600);
      expect(statSync(join(fx, "logins")).mode & 0o777).toBe(0o700);
      expect(statSync(join(fx, "credentials", `${entryA.credential}.json`)).mode & 0o777).toBe(0o600);
      expect(statSync(join(fx, "credentials")).mode & 0o777).toBe(0o700);
      expect(readJson("logins.json")).toEqual({ version: 2, last: TEAM_A.id, keys: [TEAM_A.id] });
      expect(await sendAndWait(chat1, "Q-c1-1 answer on the moved login.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // The old fx signs in again, to team B, and saves its one record.
      writeOldRecord(world, world.issuer.seed("o1"), { team_id: TEAM_B.id, team_slug: TEAM_B.slug });
      const chat2 = await startChat(world, "chat2");
      expect(await waitUntil(() => !existsSync(oldRecord), MOVE_MS)).toBe(true);
      const entryB = readJson("logins/team_b.json");
      expect(entryB).toEqual({ version: 2, team_id: TEAM_B.id, team_slug: TEAM_B.slug, credential: expect.stringMatching(MOVED_CREDENTIAL_ID) });
      expect(entryB.credential).not.toBe(entryA.credential);
      expect(readJson(`credentials/${entryB.credential}.json`)).toMatchObject({ version: 2, access_token: "tok-o1-1", refresh_token: "tok-o1-1-refresh" });
      expect(readJson("logins/team_a.json")).toEqual(entryA);
      expect(readJson(`credentials/${entryA.credential}.json`)).toMatchObject({ version: 2, access_token: "tok-a1-1" });
      const index = readJson("logins.json");
      expect({ ...index, keys: [...index.keys].sort() }).toEqual({ version: 2, last: TEAM_B.id, keys: [TEAM_A.id, TEAM_B.id] });
      expect(await sendAndWait(chat2, "Q-c2-1 answer on the old fx's new login.")).toBe(true);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-o1-1", team: TEAM_B.id });
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "fx --resume keeps the session's team after another fx made team B the last choice",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("b1");
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      await chat.sendText("/quit");
      await chat.waitForSessionEnd(TIMEOUT);
      const sessions = rootSessionIds(world.home);
      expect(sessions).toHaveLength(1);

      await signInFromAnotherFx(world, "login-b", { login: "b1" }, 2);
      const fresh = await startChat(world, "chat2");
      expect(await sendAndWait(fresh, "Q-c2-1 answer on the team chosen last.")).toBe(true);
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

      const resumed = await startChat(world, "resumed", ["--resume", sessions[0]!]);
      expect(await sendAndWait(resumed, "Q-c1-2 answer on this session's team.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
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
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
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

tmuxTest(
  "a resumed session whose login key is gone never sends another key's login, and goes on after /login takes its own team's login",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      world.acceptedLogins.add("a1");
      world.acceptedLogins.add("a2");
      world.acceptedLogins.add("b1");
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      await chat.sendText("/quit");
      await chat.waitForSessionEnd(TIMEOUT);
      const sessions = rootSessionIds(world.home);
      expect(sessions).toHaveLength(1);

      // Another fx signs out of team A, the login chosen last, then signs in
      // to team B, which becomes the last choice.
      const logout = await runFx(["logout", "vercel"], { env: fxEnv(world, "logout"), timeoutMs: TIMEOUT });
      expect(logout.code, `stdout: ${logout.stdout}\nstderr: ${logout.stderr}`).toBe(0);
      expect(storedTokensFor(world, TEAM_A)).toEqual([]);
      await signInFromAnotherFx(world, "login-b", { login: "b1" }, 2);

      const resumed = await startChat(world, "resumed", ["--resume", sessions[0]!]);
      await resumed.sendText("Q-c1-2 answer on this session's team.");
      await resumed.waitForPane((pane) => /sign in/i.test(pane) || pane.includes("ANSWER-c1-2"), TIMEOUT);
      await Bun.sleep(NOTHING_SENT_MS);
      const sentOnB = sentFor(world, "Q-c1-2").filter((entry) => entry.token === "tok-b1-1" || entry.team === TEAM_B.id);
      expect(sentOnB).toEqual([]);
      expect(await resumed.capturePane()).toMatch(/sign in/i);

      // Another fx signs in to team A. The person then runs `/login` in the
      // resumed chat and picks Vercel: fx takes team A's saved login, or
      // signs in again, which the test approves as a new login a3.
      await signInFromAnotherFx(world, "login-a", { login: "a2" }, 1);
      await resumed.sendText("/login");
      await resumed.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), TIMEOUT);
      await resumed.sendKeys("Enter");
      await resumed.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), TIMEOUT);
      await resumed.sendKeys("Enter");
      const teamColumn = (pane: string) => pane.includes(TEAM_A.slug) && pane.includes(TEAM_B.slug);
      const offered = await resumed.waitForPane((pane) => teamColumn(pane) || /CODE-\d+/.test(pane), TIMEOUT);
      const signedInAgain = !teamColumn(offered);
      if (signedInAgain) {
        world.issuer.approve(offered.match(/(CODE-\d+)/)![1]!, { login: "a3" });
        await resumed.waitForPane(teamColumn, TIMEOUT);
      }
      // The column starts on the login's own team, team A.
      await resumed.sendKeys("Enter");
      await resumed.waitForPane((pane) => !teamColumn(pane), TIMEOUT);
      const expected = { token: signedInAgain ? "tok-a3-1" : "tok-a2-1", team: TEAM_A.id };

      // The prompt held through the sign-in goes out with team A's login,
      // or, when fx dropped it, the next one does.
      let prompt = "Q-c1-2";
      if (!(await resumed.waitForReplyAndTurnEnd("ANSWER-c1-2", PICKUP_MS).then(() => true, () => false))) {
        prompt = "Q-c1-3";
        expect(await sendAndWait(resumed, "Q-c1-3 answer on team A after the sign-in.")).toBe(true);
      }
      console.log(`case 10 after /login: ${signedInAgain ? "signed in again (new login a3)" : "took team A's saved login"}; answered ${prompt}`);
      expect(lastSent(world, prompt)).toEqual(expected);
      expect(world.sent.filter((entry) => entry.token === "tok-b1-1" || entry.team === TEAM_B.id)).toEqual([]);
    });
  },
  TEST_TIMEOUT,
);

// An old fx's one-login record for another team never reaches a chat, even
// when the login store cannot open and fx reads that record instead: fx
// never moves a chat to another team or account the person did not choose.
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
const AGENT_LIST_HINT = "enter switch";

function instanceRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const row = /^ {2}(fx \d+) {2,}\S/.exec(line.replace(/\x1b\[[0-9;]*m/g, ""));
    if (row) rows.push({ name: row[1]!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

/** Shows instance `number` of the process in `chat`, as a person does with
 * Ctrl+X and the agent list. */
async function showInstance(chat: TmuxSession, number: number, of: number): Promise<void> {
  await chat.sendKeys("C-x");
  await chat.waitForText(AGENT_LIST_HINT, TIMEOUT);
  const pane = await chat.capturePaneEscapes();
  const rows = instanceRows(pane);
  const from = rows.findIndex((row) => row.selected);
  const to = rows.findIndex((row) => row.name === `fx ${number}`);
  if (from < 0 || to < 0) throw new Error(`no fx ${number} row in the agent list:\n${pane}`);
  for (let step = 0; step < Math.abs(to - from); step += 1) await chat.sendKeys(to > from ? "Down" : "Up");
  await chat.sendKeys("Enter");
  await chat.waitForPane((value) => !value.includes(AGENT_LIST_HINT) && value.includes(`fx ${number}/${of}`), TIMEOUT);
  await chat.waitForComposer(TIMEOUT);
}

/** A session saved on team B by a real chat: team B's login is saved and
 * chosen last, a chat sends `Q-c9-1` on it and quits. Returns the session id.
 * Team A's login is saved after it and becomes the last choice. */
async function saveSessionOnTeamBThenChooseTeamA(world: World): Promise<string> {
  seedKeyedLogin(world, world.issuer.seed("b1"), TEAM_B);
  world.acceptedLogins.add("b1");
  const chat = await startChat(world, "chat-b");
  expect(await sendAndWait(chat, "Q-c9-1 answer on team B.")).toBe(true);
  expect(lastSent(world, "Q-c9-1")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
  await chat.sendText("/quit");
  await chat.waitForSessionEnd(TIMEOUT);
  const sessions = rootSessionIds(world.home);
  expect(sessions).toHaveLength(1);
  const log = readFileSync(join(world.home, ".fx", "sessions", "v2", sessions[0]!, "log.jsonl"), "utf8");
  expect(log).toContain(`"type":"login","data":{"key":"${TEAM_B.id}"}`);

  seedKeyedLogin(world, world.issuer.seed("a1"), TEAM_A);
  world.acceptedLogins.add("a1");
  return sessions[0]!;
}

/** In the instance on screen, `/resume` and the session saved on team B,
 * picked by its first prompt; no turn is sent in it. */
async function resumeSessionOnTeamB(host: TmuxSession, of: number): Promise<void> {
  await host.sendText("/resume");
  await host.waitForPane((pane) => /Sessions \d+/.test(pane), TIMEOUT);
  await host.sendLiteralText("Q-c9-1");
  await host.waitForPane((pane) => pane.includes("Sessions 1"), TIMEOUT);
  await host.sendKeys("Enter");
  await host.waitForPane((pane) => pane.includes("ANSWER-c9-1") && pane.includes(`/${of}`), TIMEOUT);
}

/** The session ids of each host record: the instances a resume brings back
 * together. */
function hostRecords(world: World): string[][] {
  const dir = join(world.home, ".fx", "hosts");
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((name) => name.endsWith(".json"))
    .map((name) => (JSON.parse(readFileSync(join(dir, name), "utf8")) as { sessions: string[] }).sessions);
}

// The notice of a chat that a window held while its other chats ran on
// another team (2d74228a). Each chat now sends with its own team's login.
const HOLD_NOTICE = /another Vercel team's login than the other chats|sends nothing here/;

/** Requests from the session saved on team B that carry team A's login or id. */
const TEAM_A_SENT_FOR_B_SESSION = (world: World, from: number) =>
  world.sent.slice(from).filter((entry) => entry.prompt.startsWith("Q-c9-") && (loginOf(entry.token) === "a1" || entry.team === TEAM_A.id));

tmuxTest(
  "an in-app /resume of a team B session in a second instance sends team B's login for it, and the first instance stays on team A",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      await saveSessionOnTeamBThenChooseTeamA(world);
      const host = await startChat(world, "host", [], { FX_TEST_INSTANCES: "2" });
      await host.waitForText("fx 1/2", TIMEOUT);
      expect(await sendAndWait(host, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // The second instance resumes the session saved on team B.
      await showInstance(host, 2, 2);
      await resumeSessionOnTeamB(host, 2);
      const afterResume = world.sent.length;

      // The first instance's next turn stays on team A's login.
      await showInstance(host, 1, 2);
      const answered = await sendAndWait(host, "Q-c1-2 answer on team A again.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answered).toBe(true);

      // The instance on the team B session sends with team B's login and id.
      await showInstance(host, 2, 2);
      const answeredOnB = await sendAndWait(host, "Q-c9-2 answer on this session's team.");
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      expect(answeredOnB).toBe(true);
      expect(TEAM_A_SENT_FOR_B_SESSION(world, afterResume)).toEqual([]);
      expect(await host.captureFullScrollback()).not.toMatch(HOLD_NOTICE);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a resumed group whose second instance holds a team B session sends team B's login there and leaves its first instance on team A",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const sessionOnB = await saveSessionOnTeamBThenChooseTeamA(world);
      // A group of two: instance 1 talks on team A, instance 2 opens the team
      // B session, and fx exits with both.
      const first = await startChat(world, "host1", [], { FX_TEST_INSTANCES: "2" });
      await first.waitForText("fx 1/2", TIMEOUT);
      expect(await sendAndWait(first, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      await showInstance(first, 2, 2);
      await resumeSessionOnTeamB(first, 2);
      await first.sendText("/exit");
      await first.waitForSessionEnd(TIMEOUT);
      const sessionOnA = rootSessionIds(world.home).find((id) => id !== sessionOnB)!;
      expect(hostRecords(world).some((ids) => ids.includes(sessionOnA) && ids.includes(sessionOnB)), JSON.stringify(hostRecords(world))).toBe(true);

      // The resume brings both back: instance 2 resumes the team B session in
      // the same process.
      const host = await startChat(world, "host2", ["--resume", sessionOnA]);
      await host.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes("ANSWER-c1-1"), TIMEOUT);
      const afterResume = world.sent.length;

      // Instance 1's next turn stays on team A's login.
      const answered = await sendAndWait(host, "Q-c1-2 answer on team A again.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answered).toBe(true);

      // The instance on the team B session sends with team B's login and id.
      await showInstance(host, 2, 2);
      await host.waitForText("ANSWER-c9-1", TIMEOUT);
      const answeredOnB = await sendAndWait(host, "Q-c9-2 answer on this session's team.");
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      expect(answeredOnB).toBe(true);
      expect(TEAM_A_SENT_FOR_B_SESSION(world, afterResume)).toEqual([]);
      expect(await host.captureFullScrollback()).not.toMatch(HOLD_NOTICE);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a team B session resumed in another process leaves a running chat on team A",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const sessionOnB = await saveSessionOnTeamBThenChooseTeamA(world);
      const chat = await startChat(world, "chat1");
      expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      const afterResume = world.sent.length;
      const resumed = await startChat(world, "resumed", ["--resume", sessionOnB]);
      expect(await sendAndWait(resumed, "Q-c9-2 answer on this session's team.")).toBe(true);
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

      expect(await sendAndWait(chat, "Q-c1-2 answer on team A again.")).toBe(true);
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(TEAM_A_SENT_FOR_B_SESSION(world, afterResume)).toEqual([]);
      expect(await resumed.captureFullScrollback()).not.toMatch(HOLD_NOTICE);
      expect(await chat.captureFullScrollback()).not.toMatch(HOLD_NOTICE);
    });
  },
  TEST_TIMEOUT,
);

// The gate's round 1 scenario. A chat whose request waits on a sign-in takes
// the login another fx saves for its own team within a few store checks, with
// no key press (`request_recovery.zig` sign_in_check_ms). A chat with no
// request in flight, and the shared "login ended" line, come later.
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
async function saveSessionOnTeamAThenChooseTeamB(world: World): Promise<string> {
  seedKeyedLogin(world, world.issuer.seed("a1"), TEAM_A);
  world.acceptedLogins.add("a1");
  const chat = await startChat(world, "chat-a");
  expect(await sendAndWait(chat, "Q-c1-1 answer on team A.")).toBe(true);
  expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
  await chat.sendText("/quit");
  await chat.waitForSessionEnd(TIMEOUT);
  const sessions = rootSessionIds(world.home);
  expect(sessions).toHaveLength(1);
  const log = readFileSync(join(world.home, ".fx", "sessions", "v2", sessions[0]!, "log.jsonl"), "utf8");
  expect(log).toContain(`"type":"login","data":{"key":"${TEAM_A.id}"}`);

  seedKeyedLogin(world, world.issuer.seed("b1"), TEAM_B);
  world.acceptedLogins.add("b1");
  return sessions[0]!;
}

/** In the instance on screen, `/resume` and the saved session whose first
 * prompt is `prompt`; no turn is sent in it. `of` is the window's instance
 * count, which the footer shows when it has more than one. */
async function resumeSessionByPrompt(host: TmuxSession, prompt: string, of?: number): Promise<void> {
  await host.sendText("/resume");
  await host.waitForPane((pane) => /Sessions \d+/.test(pane), TIMEOUT);
  await host.sendLiteralText(prompt);
  await host.waitForPane((pane) => pane.includes("Sessions 1"), TIMEOUT);
  await host.sendKeys("Enter");
  await host.waitForPane((pane) => pane.includes(answerOf(prompt)) && (of === undefined || pane.includes(`/${of}`)), TIMEOUT);
}

/** How a window comes to hold a chat on team A and a chat on team B. */
const TWO_TEAM_WINDOWS = {
  "picker-b": "after the session picker (/resume) opened the team B chat",
  "picker-a": "after the session picker (/resume) opened the team A chat",
  "group-from-a": "in a group restored from the team A chat",
  "group-from-b": "in a group restored from the team B chat",
} as const;
type TwoTeamWindow = { host: TmuxSession; onA: number; onB: number };

/** One fx process with two instances: one chat on team A, whose prompts are
 * `Q-c1-*`, and one on team B, whose prompts are `Q-c9-*`. */
async function openTwoTeamWindow(
  world: World,
  how: keyof typeof TWO_TEAM_WINDOWS,
  env: Record<string, string> = {},
): Promise<TwoTeamWindow> {
  if (how === "picker-a") {
    await saveSessionOnTeamAThenChooseTeamB(world);
    const host = await startChat(world, "host", [], { FX_TEST_INSTANCES: "2", ...env });
    await host.waitForText("fx 1/2", TIMEOUT);
    expect(await sendAndWait(host, "Q-c9-1 answer on team B.")).toBe(true);
    expect(lastSent(world, "Q-c9-1")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
    await showInstance(host, 2, 2);
    await resumeSessionByPrompt(host, "Q-c1-1", 2);
    return { host, onA: 2, onB: 1 };
  }
  const sessionOnB = await saveSessionOnTeamBThenChooseTeamA(world);
  const first = await startChat(world, how === "picker-b" ? "host" : "host1", [], { FX_TEST_INSTANCES: "2", ...env });
  await first.waitForText("fx 1/2", TIMEOUT);
  expect(await sendAndWait(first, "Q-c1-1 answer on team A.")).toBe(true);
  expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
  await showInstance(first, 2, 2);
  await resumeSessionByPrompt(first, "Q-c9-1", 2);
  if (how === "picker-b") return { host: first, onA: 1, onB: 2 };

  await first.sendText("/exit");
  await first.waitForSessionEnd(TIMEOUT);
  const sessionOnA = rootSessionIds(world.home).find((id) => id !== sessionOnB)!;
  expect(hostRecords(world).some((ids) => ids.includes(sessionOnA) && ids.includes(sessionOnB)), JSON.stringify(hostRecords(world))).toBe(true);
  const fromA = how === "group-from-a";
  const host = await startChat(world, "host2", ["--resume", fromA ? sessionOnA : sessionOnB], env);
  await host.waitForPane((pane) => pane.includes("fx 1/2") && pane.includes(fromA ? "ANSWER-c1-1" : "ANSWER-c9-1"), TIMEOUT);
  return fromA ? { host, onA: 1, onB: 2 } : { host, onA: 2, onB: 1 };
}

/** Each user message's text in a request body. */
function userTexts(body: string): string[] {
  const request = JSON.parse(body) as { prompt?: Array<{ role?: string; content?: unknown }> };
  return (request.prompt ?? []).filter((message) => message.role === "user").map((message) => {
    if (typeof message.content === "string") return message.content;
    if (!Array.isArray(message.content)) return "";
    return message.content.map((part: any) => (typeof part?.text === "string" ? part.text : "")).join("");
  });
}

/** Whether the request's last message is a tool result. */
function answersToolCall(body: string): boolean {
  return (JSON.parse(body) as { prompt?: Array<{ role?: string }> }).prompt?.at(-1)?.role === "tool";
}

function toolCall(id: string, tool: string, input: object): Response {
  return fakeGatewaySse([
    { type: "tool-call", toolCallId: id, toolName: tool, input },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]);
}

/** Turn `n` of each chat in overlapping turns: the gateway holds the team A
 * chat's request until the team B chat's request has come too, so both are
 * open at once, and checks the token and team of each. */
async function overlappingTurns(world: World, window: TwoTeamWindow, n: number): Promise<void> {
  const { host, onA, onB } = window;
  const onTeamA = `Q-c1-${n}`;
  const onTeamB = `Q-c9-${n}`;
  const releases: Array<() => void> = [];
  for (const tag of [onTeamA, onTeamB]) world.holds.set(tag, new Promise<void>((resolve) => releases.push(resolve)));
  await showInstance(host, onA, 2);
  await host.sendText(`${onTeamA} answer on team A while team B's turn runs.`);
  await waitUntil(() => sentFor(world, onTeamA).length > 0, TIMEOUT);
  await showInstance(host, onB, 2);
  await host.sendText(`${onTeamB} answer on team B while team A's turn runs.`);
  await waitUntil(() => sentFor(world, onTeamB).length > 0, TIMEOUT);
  expect(lastSent(world, onTeamA)).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
  expect(lastSent(world, onTeamB)).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
  for (const release of releases) release();
  expect(await host.waitForReplyAndTurnEnd(answerOf(onTeamB), TIMEOUT).then(() => true, () => false)).toBe(true);
  await showInstance(host, onA, 2);
  expect(await host.waitForReplyAndTurnEnd(answerOf(onTeamA), TIMEOUT).then(() => true, () => false)).toBe(true);
  expect(world.sent.filter((entry) => entry.prompt.startsWith("Q-c1-") && (loginOf(entry.token) !== "a1" || entry.team !== TEAM_A.id))).toEqual([]);
  expect(world.sent.filter((entry) => entry.prompt.startsWith("Q-c9-") && (loginOf(entry.token) !== "b1" || entry.team !== TEAM_B.id))).toEqual([]);
  expect(await host.captureFullScrollback()).not.toMatch(HOLD_NOTICE);
}

for (const [how, label] of Object.entries(TWO_TEAM_WINDOWS) as Array<[keyof typeof TWO_TEAM_WINDOWS, string]>) {
  tmuxTest(
    `two chats of one window send team A's and team B's own logins in overlapping turns, ${label}`,
    async () => {
      const world = startWorld([TEAM_A, TEAM_B]);
      await withReport(world, async () => {
        await overlappingTurns(world, await openTwoTeamWindow(world, how), 2);
      });
    },
    TEST_TIMEOUT,
  );
}

tmuxTest(
  "a team pick in one chat of a window leaves the window's other chat on its team",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      seedKeyedLogin(world, world.issuer.seed("a1"), TEAM_A);
      world.acceptedLogins.add("a1");
      const host = await startChat(world, "host", [], { FX_TEST_INSTANCES: "2" });
      await host.waitForText("fx 1/2", TIMEOUT);
      expect(await sendAndWait(host, "Q-c1-1 answer on team A.")).toBe(true);
      await showInstance(host, 2, 2);
      expect(await sendAndWait(host, "Q-c2-1 answer on team A.")).toBe(true);
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c2-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });

      // The second chat picks team B on the same login.
      await pickTeamBInChat(world, host, { login: "a1" });
      const answeredOnB = await sendAndWait(host, "Q-c2-2 answer on team B.");
      expect(lastSent(world, "Q-c2-2")).toEqual({ token: "tok-a1-1", team: TEAM_B.id });
      expect(answeredOnB).toBe(true);

      // The first chat's next turn sends its old token and team.
      await showInstance(host, 1, 2);
      const answeredOnA = await sendAndWait(host, "Q-c1-2 answer on team A again.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answeredOnA).toBe(true);
      expect(await host.capturePane()).not.toContain("Changed Vercel team");
    });
  },
  TEST_TIMEOUT,
);

// What a chat shows when its login ended: the wait of a refused renewal, the
// hint to sign in, or the sign-in panel that opens for it.
const LOGIN_ENDED = /Sign-in expired|login ended|run \/login|Sign in with Vercel/i;

tmuxTest(
  "a refused team A renewal ends the login only in the window's team A chat, and its team B chat goes on with team B",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const { host, onA, onB } = await openTwoTeamWindow(world, "picker-b");

      // AI Gateway refuses team A's token and the issuer refuses its renewal.
      // The team A chat's request waits at the gateway until the team B chat
      // is on screen, so its login ends while the person looks at team B.
      world.acceptedLogins.delete("a1");
      world.issuer.refuseRenewals();
      let release!: () => void;
      world.holds.set("Q-c1-2", new Promise<void>((resolve) => { release = resolve; }));
      await showInstance(host, onA, 2);
      await host.sendText("Q-c1-2 answer once team A signs in again.");
      await waitUntil(() => sentFor(world, "Q-c1-2").length > 0, TIMEOUT);
      await showInstance(host, onB, 2);
      release();
      expect(await waitUntil(() => world.issuer.refreshes.includes("a1"), TIMEOUT)).toBe(true);
      await Bun.sleep(NOTHING_SENT_MS);
      expect(await host.capturePane()).not.toMatch(LOGIN_ENDED);

      const answered = await sendAndWait(host, "Q-c9-2 answer on team B.");
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      expect(answered).toBe(true);
      expect(await host.capturePane()).not.toMatch(LOGIN_ENDED);
      expect(world.issuer.refreshes.filter((login) => login !== "a1")).toEqual([]);

      // The team A chat shows its login ended.
      await showInstance(host, onA, 2);
      await host.waitForText("Sign-in expired", TIMEOUT);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a subagent of a team B chat sends with team B's login while the window's other chat is on team A and on screen",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // The team B chat's prompt starts a helper whose task is `Q-c8-1`.
      const childSent: Sent[] = [];
      world.script.respond = (body) => {
        const texts = userTexts(body);
        if ((texts[0] ?? "").includes("Q-c8-1")) {
          childSent.push(world.sent.at(-1)!);
          return fakeGatewayFinalText("CHILD-DONE-c8-1");
        }
        if (!(texts.at(-1) ?? "").includes("Q-c9-2")) return undefined;
        if (answersToolCall(body)) return fakeGatewayFinalText(answerOf("Q-c9-2"));
        return toolCall("start_helper", "subagent", { request: { action: "message", agent: "helper", message: "Q-c8-1 helper task on team B." } });
      };
      const { host, onA, onB } = await openTwoTeamWindow(world, "picker-b", { FX_PERMISSION_MODE: "full-access" });

      // The gateway holds the team B chat's first request, whose answer
      // starts the helper, until the team A chat is on screen: every request
      // of the helper goes out while the person looks at team A.
      let release!: () => void;
      world.holds.set("Q-c9-2", new Promise<void>((resolve) => { release = resolve; }));
      await showInstance(host, onB, 2);
      await host.sendText("Q-c9-2 start a helper on team B.");
      await waitUntil(() => sentFor(world, "Q-c9-2").length > 0, TIMEOUT);
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      await showInstance(host, onA, 2);
      release();
      await waitUntil(() => childSent.length > 0, TIMEOUT);
      expect(childSent.length).toBeGreaterThan(0);
      expect(childSent.filter((entry) => entry.token !== "tok-b1-1" || entry.team !== TEAM_B.id)).toEqual([]);

      const answeredOnA = await sendAndWait(host, "Q-c1-2 answer on team A.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answeredOnA).toBe(true);
      expect(childSent.filter((entry) => entry.token !== "tok-b1-1" || entry.team !== TEAM_B.id)).toEqual([]);

      await showInstance(host, onB, 2);
      await host.waitForText(answerOf("Q-c9-2"), TIMEOUT);
      expect(world.sent.filter((entry) => /^Q-c[89]-/.test(entry.prompt) && (loginOf(entry.token) === "a1" || entry.team === TEAM_A.id))).toEqual([]);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "the window's second chat, on team B, renews its own login while the first chat, on team A, is on screen",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const { host, onA, onB } = await openTwoTeamWindow(world, "picker-b");
      expect({ onA, onB }).toEqual({ onA: 1, onB: 2 });

      // AI Gateway refuses team B's token once, and its renewal succeeds. The
      // team B chat's request waits at the gateway until the team A chat is
      // on screen, so the renewal runs while the person looks at team A.
      world.refusedTokens.add("tok-b1-1");
      let release!: () => void;
      world.holds.set("Q-c9-2", new Promise<void>((resolve) => { release = resolve; }));
      await showInstance(host, onB, 2);
      await host.sendText("Q-c9-2 answer on team B after its renewal.");
      await waitUntil(() => sentFor(world, "Q-c9-2").length > 0, TIMEOUT);
      await showInstance(host, onA, 2);
      release();
      await waitUntil(() => sentFor(world, "Q-c9-2").length > 1, TIMEOUT);
      expect(sentFor(world, "Q-c9-2").map((entry) => `${entry.token} ${entry.team}`)).toEqual(["tok-b1-1 team_b", "tok-b1-2 team_b"]);
      expect(world.issuer.refreshes).toEqual(["b1"]);

      await showInstance(host, onB, 2);
      expect(await host.waitForReplyAndTurnEnd(answerOf("Q-c9-2"), TIMEOUT).then(() => true, () => false)).toBe(true);
      await showInstance(host, onA, 2);
      const answeredOnA = await sendAndWait(host, "Q-c1-2 answer on team A.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answeredOnA).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "an old record of a chat's own team serves it when the login store cannot open, also after a resume on that team",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // An old fx's team A record, and a file where the login store's entries
      // belong: fx can neither open the store nor move the record, so it
      // reads the record in place.
      writeOldRecord(world, world.issuer.seed("a1"), { team_id: TEAM_A.id, team_slug: TEAM_A.slug });
      writeFileSync(join(world.home, ".fx", "logins"), "not a folder\n", { mode: 0o600 });
      world.acceptedLogins.add("a1");
      const chat = await startChat(world, "chat1");
      const answered = await sendAndWait(chat, "Q-c1-1 answer on team A.");
      expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answered).toBe(true);
      await chat.sendText("/quit");
      await chat.waitForSessionEnd(TIMEOUT);
      expect(existsSync(join(world.home, ".fx", "auth.json"))).toBe(true);
      const sessions = rootSessionIds(world.home);
      expect(sessions).toHaveLength(1);
      const log = readFileSync(join(world.home, ".fx", "sessions", "v2", sessions[0]!, "log.jsonl"), "utf8");
      expect(log).toContain(`"type":"login","data":{"key":"${TEAM_A.id}"}`);

      // A resume binds the chat to team A's key first; the record of that
      // key still serves it.
      const resumed = await startChat(world, "resumed", ["--resume", sessions[0]!]);
      const answeredAgain = await sendAndWait(resumed, "Q-c1-2 answer on team A again.");
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(answeredAgain).toBe(true);
    });
  },
  TEST_TIMEOUT,
);

// The status line: the footer rows below the composer's last row.
function statusLines(pane: string): string {
  const lines = pane.split("\n");
  const composer = lines.map((line) => line.startsWith("┃")).lastIndexOf(true);
  return composer < 0 ? "" : lines.slice(composer + 1).join("\n");
}

const ANY_TEAM = new RegExp([TEAM_A, TEAM_B].flatMap((team) => [team.id, team.slug, team.name]).join("|"), "i");

tmuxTest(
  "the status line names no team on either chat of a window on team A and team B",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      const { host, onA, onB } = await openTwoTeamWindow(world, "picker-b");
      for (const [instance, prompt] of [[onA, "Q-c1-2 answer on team A."], [onB, "Q-c9-2 answer on team B."]] as const) {
        await showInstance(host, instance, 2);
        expect(await sendAndWait(host, prompt)).toBe(true);
        const status = statusLines(await host.capturePane());
        expect(status, `status line of fx ${instance}`).toContain(`fx ${instance}/2`);
        expect(status, `status line of fx ${instance}`).not.toMatch(ANY_TEAM);
      }
      expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
    });
  },
  TEST_TIMEOUT,
);

/** A saved Codex sign-in (`~/.fx/chatgpt-auth.json`) and a fake Codex model
 * list, so a chat can switch to Codex. Returns fx's environment for it and
 * the server's stop. */
function startCodex(world: World): { env: Record<string, string>; stop: () => void } {
  const claims = Buffer.from(JSON.stringify({ "https://api.openai.com/auth": { chatgpt_account_id: "acct_codex" } })).toString("base64url");
  const path = join(world.home, ".fx", "chatgpt-auth.json");
  writeFileSync(path, JSON.stringify({
    version: 1,
    access_token: `header.${claims}.signature`,
    refresh_token: "chatgpt-refresh",
    expires_at_ms: Date.now() + 60 * 60 * 1000,
    account_id: "acct_codex",
  }) + "\n", { mode: 0o600 });
  chmodSync(path, 0o600);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      const url = new URL(request.url);
      if (url.pathname === "/chatgpt/models") {
        // A list without the permission reviewer's model is refused.
        return Response.json({
          models: ["gpt-5.6-sol", "gpt-5.6-luna"].map((slug) => ({
            slug,
            visibility: "list",
            supported_in_api: true,
            supported_reasoning_levels: [{ effort: "high" }],
            additional_speed_tiers: [],
            input_modalities: ["text"],
            context_window: 272000,
          })),
        });
      }
      return new Response("not found", { status: 404 });
    },
  });
  const base = `http://127.0.0.1:${server.port}`;
  return {
    env: {
      FX_TEST_CHATGPT_ISSUER_URL: base,
      FX_TEST_CHATGPT_TOKEN_URL: `${base}/chatgpt/token`,
      FX_TEST_CHATGPT_REVOKE_URL: `${base}/oauth/revoke`,
      FX_TEST_OPENAI_CODEX_MODELS_URL: `${base}/chatgpt/models`,
      FX_TEST_OPENAI_CODEX_RESPONSES_URL: `${base}/chatgpt/responses`,
    },
    stop: () => server.stop(true),
  };
}

tmuxTest(
  "a chat on team A sends /rename and its next prompt with team A's login after another team A chat chose Codex and the team B chat went back to AI Gateway",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    const codex = startCodex(world);
    try {
      await withReport(world, async () => {
        // Instance 1 talks on team A, instance 2 opens the team B session, and
        // instance 3 starts on the launch's key, team A's.
        await saveSessionOnTeamBThenChooseTeamA(world);
        const host = await startChat(world, "host", [], { FX_TEST_INSTANCES: "3", ...codex.env });
        await host.waitForText("fx 1/3", TIMEOUT);
        expect(await sendAndWait(host, "Q-c1-1 answer on team A.")).toBe(true);
        expect(lastSent(world, "Q-c1-1")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
        await showInstance(host, 2, 3);
        await resumeSessionByPrompt(host, "Q-c9-1", 3);

        // Instance 3 chooses Codex, so the window holds no Vercel login.
        await showInstance(host, 3, 3);
        await host.sendText("/provider codex");
        await host.waitForText("Switched to Codex", TIMEOUT);

        // The team B chat goes back to AI Gateway with its next prompt.
        await showInstance(host, 2, 3);
        expect(await sendAndWait(host, "Q-c9-2 answer on team B.")).toBe(true);
        expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

        // Back on the team A chat: a bare /rename before any prompt, then a prompt.
        await showInstance(host, 1, 3);
        const back = world.sent.length;
        const titlesBack = world.gateway.titleRequests.length;
        await host.sendText("/rename");
        expect(await waitUntil(() => world.gateway.titleRequests.length > titlesBack, TIMEOUT)).toBe(true);
        await host.waitForText("the title model gave no usable title", TIMEOUT);
        const answered = await sendAndWait(host, "Q-c1-2 answer on team A again.");
        const titles = world.gateway.titleRequests.slice(titlesBack).map((request) => ({
          token: bearer(request.headers),
          team: request.headers.get("x-vercel-ai-gateway-team") ?? "-",
        }));
        expect(titles).toEqual([{ token: "tok-a1-1", team: TEAM_A.id }]);
        expect(world.sent.slice(back).filter((entry) => entry.token !== "tok-a1-1" || entry.team !== TEAM_A.id)).toEqual([]);
        expect(lastSent(world, "Q-c1-2")).toEqual({ token: "tok-a1-1", team: TEAM_A.id });
        expect(answered).toBe(true);

        // The team B chat keeps team B's login.
        await showInstance(host, 2, 3);
        expect(await sendAndWait(host, "Q-c9-3 answer on team B again.")).toBe(true);
        expect(lastSent(world, "Q-c9-3")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      });
    } finally {
      codex.stop();
    }
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a chat on team B, not the launch's team, keeps team B after /new",
  async () => {
    const world = startWorld([TEAM_A, TEAM_B]);
    await withReport(world, async () => {
      // Team A is chosen last, so the window launches on team A; the chat
      // opens the session saved on team B.
      await saveSessionOnTeamBThenChooseTeamA(world);
      const chat = await startChat(world, "chat1");
      await resumeSessionByPrompt(chat, "Q-c9-1");
      expect(await sendAndWait(chat, "Q-c9-2 answer on team B.")).toBe(true);
      expect(lastSent(world, "Q-c9-2")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });

      await chat.sendText("/new");
      await chat.waitForStableComposer(TIMEOUT);
      const answered = await sendAndWait(chat, "Q-c9-3 answer on team B in the new session.");
      expect(lastSent(world, "Q-c9-3")).toEqual({ token: "tok-b1-1", team: TEAM_B.id });
      expect(answered).toBe(true);
      expect(world.sent.filter((entry) => entry.prompt.startsWith("Q-c9-") && (loginOf(entry.token) === "a1" || entry.team === TEAM_A.id))).toEqual([]);
      const fresh = rootSessionIds(world.home).find((id) =>
        readFileSync(join(world.home, ".fx", "sessions", "v2", id, "log.jsonl"), "utf8").includes("Q-c9-3"));
      expect(fresh).toBeDefined();
      expect(readFileSync(join(world.home, ".fx", "sessions", "v2", fresh!, "log.jsonl"), "utf8")).toContain(`"type":"login","data":{"key":"${TEAM_B.id}"}`);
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
