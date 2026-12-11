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
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  TmuxSession,
  tmuxAvailable,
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
// fx moves the old record soon after it starts, off the first paint.
const MOVE_MS = 10_000;
const CLIENT_ID = "test-client";
// The id of a credential whose login names no account.
const MOVED_CREDENTIAL_ID = /^c[0-9a-f]{16}$/;
const PROMPT_MARK = /Q-c\d+-\d+/g;

type Team = { id: string; slug: string; name: string };
const TEAM_A: Team = { id: "team_a", slug: "team-a", name: "Team A" };
const TEAM_B: Team = { id: "team_b", slug: "team-b", name: "Team B" };

type Sent = { prompt: string; token: string; team: string };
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
  const gateway = startDynamicFakeGateway(async (body) => {
    const request = gateway.requests.at(-1)!;
    const prompt = body.match(PROMPT_MARK)?.at(-1) ?? "?";
    const token = bearer(request.headers);
    sent.push({ prompt, token, team: request.headers.get("x-vercel-ai-gateway-team") ?? "-" });
    const hold = holds.get(prompt);
    if (hold) {
      holds.delete(prompt);
      await hold;
    }
    const login = loginOf(token);
    const live = login !== undefined && acceptedLogins.has(login) && !refusedTokens.has(token);
    return live ? fakeGatewayFinalText(answerOf(prompt)) : unauthorized();
  });
  const world = { home, issuer, gateway, sent, acceptedLogins, refusedTokens, holds, sessions: [] as TmuxSession[], stderrPaths: [] as string[] };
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

async function startChat(world: World, name: string, args: string[] = []): Promise<TmuxSession> {
  const stderrPath = join(world.home, `${name}-stderr.log`);
  writeFileSync(stderrPath, "");
  world.stderrPaths.push(stderrPath);
  const chat = await TmuxSession.create({
    cmd: [FX_BIN, ...args].map(shellQuote).join(" "),
    env: fxEnv(world, name),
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
      const ask = runFx(["ask", "--no-save", "Q-c1-1 answer on team A only."], { env: fxEnv(world, "ask"), timeoutMs: TIMEOUT });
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
    });
  },
  TEST_TIMEOUT,
);

tmuxTest(
  "a first sign-in of an account, a team pick, and a sign-out the issuer cannot revoke leave no usable login",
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

      await chat.sendText("/logout");
      await chat.waitForText("Signed out of fx.", TIMEOUT);
      const fx = join(world.home, ".fx");
      const index = existsSync(join(fx, "logins.json")) ? JSON.parse(readFileSync(join(fx, "logins.json"), "utf8")) : { keys: [] };
      const credentials = existsSync(join(fx, "credentials")) ? readdirSync(join(fx, "credentials")).filter((name) => name.endsWith(".json")) : [];
      const state = `index: ${JSON.stringify(index)}, credentials: ${JSON.stringify(credentials)}`;
      expect(anyFxLoginStored(world.home), state).toBe(false);
      expect(credentials).toEqual([]);
      expect(index.keys ?? []).not.toContain("acct_x._");
      expect(existsSync(join(fx, "logins", "acct_x._.json"))).toBe(false);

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
