// LoginPerTeam: real fx processes on one profile keep one login per team
// (FXC-3064). Three fx TUIs (zig-out/bin/fx, or FX_TLA_BIN) and real
// `fx login vercel` runs share one profile on the file store
// (FX_DISABLE_KEYCHAIN=1), against a fake issuer that grants device sign-ins,
// rotates the refresh token on every refresh, and can refuse one, and a fake
// gateway that takes every access token it was not told to drop. The run goes
// through an old fx's ~/.fx/auth.json moved into the keyed store, a sign-in
// for a second team, a renewal under one key, a refused renewal with two chats
// waiting, a sign-in for the other team that must not wake them, one sign-in
// for their key that wakes both, and a second old record moved by a new fx.
// Then account X signs in on team A (the issuer's id_token names the
// account, and X is on both teams), two new chats start on it, one picks team
// B on the same working login, account Y signs in on team A, and X's token
// stops working: one renewal of X's credential must serve both of X's teams.
// Last, one fx process with two instances (FX_TEST_INSTANCES=2, chats p7 and
// p8) starts on Y's team A: p8 resumes p5's session, saved on X's team A,
// then picks team B, and X's token stops working again, which p8 renews.
// After each of p8's steps p7 must still send Y's login: each chat of a
// process keeps its own key.
//
// One ordered log holds what the fakes saw (each token sent, each refresh),
// what the driver read in the store files (~/.fx/logins/<key>.json,
// ~/.fx/credentials/<id>.json, ~/.fx/logins.json, ~/.fx/auth.json) after each
// step and before it logs each send and redeem, and which chats showed the
// sign-in wait. A send's team is its x-vercel-ai-gateway-team header. TLC checks it
// against tests/tla/auth/LoginPerTeamTrace.tla, which maps the run onto
// tests/tla/auth/LoginPerTeam.tla's design "B" and checks its rules. The run
// must be ACCEPTED. fx before the keyed store fails it.
//
// A login whose sign-in names no account has a credential of its own
// (~/.fx/credentials/<id>.json); an account's logins share the account's.
//
// Controls: a hand-written log of the run design B allows must be ACCEPTED,
// and the same log with one planted defect each (a lost login, a sign-in that
// writes another team's credential, a chat moved to another team, a refresh
// token redeemed twice, an old record kept, a chat woken by another team's
// sign-in, account Y's sign-in writing X's credential, a team pick that
// copies the token, an earlier credential left behind, a resume or a renewal
// in one instance that moves the other), an impossible
// record, and an empty log must not be.
import { afterEach, expect, test } from "bun:test";
import { chmodSync, existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, renameSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { bunSpawnFx } from "../../../e2e/fx-spawn";
import { bearer, unauthorized } from "../../../e2e/fx-login-fakes";
import { barrier } from "../../../e2e/shared-login-fakes";
import {
  FAKE_GATEWAY_MODEL,
  TmuxSession,
  fakeGatewayFinalText,
  shellQuote,
  startDynamicFakeGateway,
  tmuxAvailable,
} from "../../../e2e/tmux-helpers";
import { artifacts, binary } from "../lib/context";
import { TLA_ROOT, runTlc, sha256Text } from "../lib/tlc";

const TEAM_NAMES: Record<string, string> = { team_a: "Team A", team_b: "Team B" };
// Account X is on both teams, account Y on team A only.
const ACCOUNT_TEAMS: Record<string, string[]> = { acct_x: ["team_a", "team_b"], acct_y: ["team_a"] };
const ACCOUNTS = Object.keys(ACCOUNT_TEAMS);
// A login key: the team, or `<account>.<team>` once fx knows the account.
const keyOf = (team: string, account?: string) => (account ? `${account}.${team}` : team);
const KEYS = ["team_a", "team_b", ...ACCOUNTS.flatMap((a) => ACCOUNT_TEAMS[a]!.map((t) => keyOf(t, a)))];
const PROCS = ["p1", "p2", "p3", "p4", "p5", "p6", "p7", "p8"];
// Chats p7 and p8 are instances 1 and 2 of one fx process, h7; every other
// chat is a process of its own.
const HOST = "h7";
const INSTANCE: Record<string, number> = { p7: 1, p8: 2 };
const procOf = (p: string) => (p in INSTANCE ? HOST : p);
const CLIENT_ID = "test-client";
const NO_LEGACY = { k: "none", fam: 0, gen: 0 };
const ANSWER_MS = 20_000;
// What a chat shows while it waits for a sign-in.
const WAITING_FOR_SIGN_IN = /Gateway refused the login|Sign-in expired · waiting/;
const WAIT_MS = 30_000;
const HOLD_MS = 20_000;

type Value = string | number | boolean | { [key: string]: Value } | Value[];
/** A login: the team it was signed in for, its family, and its generation. */
type LoginId = { k: string; fam: number; gen: number };
type LoginRecord = { event: string; data: { [key: string]: Value } };

const access = (l: LoginId) => `lpt-${l.k}-${l.fam}-${l.gen}`;
const refresh = (l: LoginId) => `lpt-rt-${l.k}-${l.fam}-${l.gen}`;

/** The login a token of these fakes names, or null for any other token. */
function parseLogin(token: string): LoginId | null {
  const match = /^lpt-(?:rt-)?(team_[a-z])-(\d+)-(\d+)$/.exec(token);
  if (!match || !KEYS.includes(match[1]!)) return null;
  return { k: match[1]!, fam: Number(match[2]), gen: Number(match[3]) };
}

// ---------------------------------------------------------------- the trace check

type Verdict = {
  verdict: "ACCEPTED" | "VIOLATES" | "REJECTED" | "INCONCLUSIVE" | "TOOL_ERROR";
  records: number;
  broken: string[];
  firstBad?: { index: number; record: LoginRecord };
  detail?: string;
  dir: string;
  traceSha256: string;
};

/** TLA+ for a JSON value: arrays are sets and objects are records. */
function tla(value: Value): string {
  if (typeof value === "string") return JSON.stringify(value);
  if (typeof value === "boolean") return value ? "TRUE" : "FALSE";
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value) || Math.abs(value) >= 2 ** 31) throw new Error(`TLC integers are 32-bit: ${value}`);
    return String(value);
  }
  if (Array.isArray(value)) return `{${value.map(tla).join(", ")}}`;
  return `[${Object.entries(value).map(([key, item]) => `${key} |-> ${tla(item)}`).join(", ")}]`;
}

function traceObs(records: LoginRecord[]): string {
  return [
    "---- MODULE TraceObs ----",
    "EXTENDS Integers, Sequences",
    "ObsTrace == <<",
    records.map((r) => `    [event |-> ${tla(r.event)}, data |-> ${tla(r.data)}]`).join(",\n"),
    ">>",
    `ObsProcs == ${tla(PROCS)}`,
    `ObsProcOf == [c \\in ObsProcs |-> CASE ${PROCS.map((p) => `c = ${tla(p)} -> ${tla(procOf(p))}`).join(" [] ")}]`,
    `ObsKeys == ${tla(KEYS)}`,
    `ObsCreds == ${tla(credIds(records))}`,
    `ObsAccounts == ${tla(ACCOUNTS)}`,
    `ObsAcctOf == ${acctOf()}`,
    `ObsFams == ${tla(famsOf(records))}`,
    "====",
    "",
  ].join("\n");
}

/** Every credential id the store records name, and each account's. */
function credIds(records: LoginRecord[]): string[] {
  const ids = new Set<string>(ACCOUNTS);
  for (const r of records) {
    if (r.event !== "store") continue;
    for (const e of r.data.entries as { cred: string }[]) ids.add(e.cred);
    for (const c of r.data.creds as { c: string }[]) ids.add(c.c);
  }
  return [...ids].sort();
}

/** Each key's account, "none" for a key without one. */
function acctOf(): string {
  return `[k \\in ObsKeys |-> CASE ${KEYS.map((k) => `k = ${tla(k)} -> ${tla(k.includes(".") ? k.split(".")[0]! : "none")}`).join(" [] ")}]`;
}

/** Every login family the records name, and 0. */
function famsOf(records: LoginRecord[]): number[] {
  const fams = new Set<number>([0]);
  const add = (value: Value) => {
    if (Array.isArray(value)) value.forEach(add);
    else if (value && typeof value === "object") {
      for (const [key, item] of Object.entries(value)) {
        if (key === "fam" && typeof item === "number") fams.add(item);
        else add(item);
      }
    }
  };
  records.forEach((r) => add(r.data));
  return [...fams].sort((a, b) => a - b);
}

const MODULE = "LoginPerTeamTrace";

/** Checks one run's log against LoginPerTeamTrace.tla; writes everything under `dir`. */
async function checkLoginTrace(records: LoginRecord[], dir: string): Promise<Verdict> {
  mkdirSync(dir, { recursive: true, mode: 0o700 });
  const text = JSON.stringify(records, null, 2);
  writeFileSync(join(dir, "trace.json"), text);
  const verdict: Verdict = { verdict: "TOOL_ERROR", records: records.length, broken: [], dir, traceSha256: sha256Text(text) };
  const finish = (update: Partial<Verdict>) => {
    Object.assign(verdict, update);
    writeFileSync(join(dir, "verdict.json"), JSON.stringify(verdict, null, 2));
    return verdict;
  };
  if (records.length === 0) return finish({ verdict: "INCONCLUSIVE", detail: "empty trace" });

  const run = async (label: string, recs: LoginRecord[], invariant: string) => {
    const runDir = join(dir, label);
    mkdirSync(runDir, { recursive: true });
    writeFileSync(join(runDir, "TraceObs.tla"), traceObs(recs));
    writeFileSync(join(runDir, `${MODULE}.cfg`), `INIT TraceInit\nNEXT TraceNext\nINVARIANT ${invariant}\n`);
    return await runTlc(runDir, MODULE, `${MODULE}.cfg`, [`${MODULE}.tla`, "LoginPerTeam.tla"], join(TLA_ROOT, "auth"), ["-deadlock"]);
  };
  type Run = Awaited<ReturnType<typeof run>>;
  const matched = (r: Run, invariant: string) => r.exitCode === 12 && r.violated === invariant;
  const unmatched = (r: Run) => r.exitCode === 0 && /No error has been found/.test(r.output);

  const whole = await run("match", records, "NotDone");
  if (unmatched(whole)) {
    // The longest prefix that matches; the record after it is the first the spec can't take.
    let lo = 0;
    let hi = records.length - 1;
    while (lo < hi) {
      const mid = Math.ceil((lo + hi) / 2);
      const r = await run(`prefix-${mid}`, records.slice(0, mid), "NotDone");
      if (matched(r, "NotDone")) lo = mid;
      else if (unmatched(r)) hi = mid - 1;
      else return finish({ detail: `prefix ${mid}: exit ${r.exitCode}` });
    }
    return finish({ verdict: "REJECTED", firstBad: { index: lo, record: records[lo]! } });
  }
  if (!matched(whole, "NotDone")) {
    const errors = whole.output.split("\n").filter((line) => /Error|error|Unknown|not/.test(line)).slice(0, 5);
    return finish({ detail: `exit ${whole.exitCode}: ${errors.join(" | ")}` });
  }
  const clean = await run("clean", records, "NotDoneClean");
  if (matched(clean, "NotDoneClean")) return finish({ verdict: "ACCEPTED" });
  if (!unmatched(clean)) return finish({ detail: `clean: exit ${clean.exitCode}` });
  const dirty = await run("dirty", records, "NotDoneDirty");
  if (!matched(dirty, "NotDoneDirty")) return finish({ detail: `dirty: exit ${dirty.exitCode}` });
  const states = dirty.output.split(/^State \d+:/m);
  const last = states[states.length - 1] ?? "";
  const broken = [...(/\/\\ bad = \{([^}]*)\}/.exec(last)?.[1] ?? "").matchAll(/"(\w+)"/g)].map((m) => m[1]!);
  const at = Number(/\/\\ firstBad = (\d+)/.exec(last)?.[1] ?? "0");
  // A rule that only the last state breaks is not in `bad` yet.
  if (broken.length === 0) broken.push("(last state)");
  return finish({ verdict: "VIOLATES", broken, ...(at > 0 ? { firstBad: { index: at - 1, record: records[at - 1]! } } : {}) });
}

// ---------------------------------------------------------------- the fakes and the store

/** The login a store file holds; null when it is missing, or "bad" when it names no login of these fakes. */
function loginInFile(path: string): LoginId | null | "bad" {
  if (!existsSync(path)) return null;
  for (let attempt = 0; attempt < 3; attempt += 1) {
    try {
      const login = parseLogin(String(JSON.parse(readFileSync(path, "utf8")).access_token ?? ""));
      return login ?? "bad";
    } catch {
      // A file renamed away between the check and the read, or read mid-write.
      if (!existsSync(path)) return null;
    }
  }
  return "bad";
}

/** A credential id as fx makes them: an account id, or "c" and 16 hex digits. */
const CRED_ID = /^[A-Za-z0-9_-]{1,128}$/;

/** What the store files hold now, as LoginPerTeamTrace.tla's `store` record, and what it can't name. */
function readStore(home: string): { data: { [key: string]: Value }; unknown: string[] } {
  const fx = join(home, ".fx");
  const unknown: string[] = [];
  const entries: Value[] = [];
  const entriesDir = join(fx, "logins");
  if (existsSync(entriesDir)) {
    for (const name of readdirSync(entriesDir).sort()) {
      if (!name.endsWith(".json")) continue;
      const key = name.slice(0, -".json".length);
      const path = join(entriesDir, name);
      let cred: unknown;
      try {
        cred = JSON.parse(readFileSync(path, "utf8")).credential;
      } catch {
        // Renamed away between the listing and the read.
        if (!existsSync(path)) continue;
      }
      if (!KEYS.includes(key) || typeof cred !== "string" || !CRED_ID.test(cred)) unknown.push(`entry ${name}`);
      else entries.push({ k: key, cred });
    }
  }
  const creds: Value[] = [];
  const credsDir = join(fx, "credentials");
  if (existsSync(credsDir)) {
    for (const name of readdirSync(credsDir).sort()) {
      if (!name.endsWith(".json")) continue;
      const id = name.slice(0, -".json".length);
      const login = loginInFile(join(credsDir, name));
      if (login === null) continue;
      if (login === "bad" || !CRED_ID.test(id)) unknown.push(`credential ${name}`);
      else creds.push({ c: id, fam: login.fam, gen: login.gen });
    }
  }
  const index: string[] = [];
  let last = "";
  const indexPath = join(fx, "logins.json");
  if (existsSync(indexPath)) {
    try {
      const parsed = JSON.parse(readFileSync(indexPath, "utf8"));
      for (const key of parsed.keys ?? []) {
        if (KEYS.includes(key)) index.push(key);
        else unknown.push(`index key ${key}`);
      }
      if (typeof parsed.last === "string") {
        if (KEYS.includes(parsed.last)) last = parsed.last;
        else unknown.push(`index last ${parsed.last}`);
      }
    } catch {
      unknown.push("index unreadable");
    }
  }
  const old = loginInFile(join(fx, "auth.json"));
  if (old === "bad") unknown.push("auth.json");
  const legacy = old === null || old === "bad" ? NO_LEGACY : old;
  return { data: { entries, creds, index, last, legacy }, unknown };
}

function writeAtomic(path: string, text: string): void {
  const staged = `${path}.staged`;
  writeFileSync(staged, text, { mode: 0o600 });
  chmodSync(staged, 0o600);
  renameSync(staged, path);
}

/** An unsigned id_token naming `account`, as tests/e2e/login-per-team.test.ts makes them; fx reads its `sub`. */
function idToken(issuer: string, account: string): string {
  const part = (value: object) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const now = Math.floor(Date.now() / 1000);
  return [
    part({ alg: "RS256", typ: "JWT" }),
    part({ iss: issuer, aud: CLIENT_ID, sub: account, iat: now, exp: now + 3600 }),
    Buffer.from("test-signature").toString("base64url"),
  ].join(".");
}

function tokenAnswer(login: LoginId, issuer: string, account?: string): Response {
  return Response.json({
    access_token: access(login),
    refresh_token: refresh(login),
    expires_in: 3600,
    scope: "openid offline_access use:ai-gateway",
    token_type: "Bearer",
    ...(account ? { id_token: idToken(issuer, account) } : {}),
  });
}

type World = ReturnType<typeof startWorld>;

/** The profile in `home`, the fake issuer and gateway, and one ordered log of what they saw. */
function startWorld(home: string) {
  const log: LoginRecord[] = [];
  const note = (event: string, data: { [key: string]: Value }) => log.push({ event, data });
  const snapshot = () => {
    const { data, unknown } = readStore(home);
    if (unknown.length > 0) note("unknown", { what: unknown.join("; ") });
    note("store", data);
  };
  const revokedTokens = new Set<string>();
  const revokedFamilies = new Set<string>();
  const redeemed = new Set<string>();
  const refuseNext = new Set<string>();
  // The account each login family was signed in to, when the sign-in named one.
  const famAccount = new Map<number, string>();
  const state: { grant: (LoginId & { account?: string }) | null; hold: ((p: string, login: LoginId) => Promise<void>) | null } =
    { grant: null, hold: null };

  async function token(body: string): Promise<Response> {
    let params: URLSearchParams;
    try {
      params = new URLSearchParams(body.trim().startsWith("{") ? JSON.parse(body) : body);
    } catch {
      params = new URLSearchParams();
    }
    const grantType = params.get("grant_type") ?? "";
    if (grantType === "urn:ietf:params:oauth:grant-type:device_code") {
      const grant = state.grant;
      if (!grant) return Response.json({ error: "authorization_pending" }, { status: 400 });
      state.grant = null;
      if (grant.account) famAccount.set(grant.fam, grant.account);
      return tokenAnswer(grant, issuerUrl, grant.account);
    }
    const presented = params.get("refresh_token") ?? "";
    const login = parseLogin(presented);
    if (!login || !presented.startsWith("lpt-rt-")) {
      note("unknown", { what: `token request ${grantType} ${presented.slice(0, 40)}` });
      return Response.json({ error: "invalid_grant" }, { status: 400 });
    }
    // The redeeming fx holds the key's lock and has read its entry.
    snapshot();
    note("redeem", login);
    const family = `${login.k}-${login.fam}`;
    if (refuseNext.has(login.k) || revokedFamilies.has(family) || redeemed.has(presented)) {
      refuseNext.delete(login.k);
      revokedFamilies.add(family);
      note("refuse", login);
      return Response.json({ error: "invalid_grant", error_description: "refresh token revoked" }, { status: 400 });
    }
    redeemed.add(presented);
    const next = { ...login, gen: login.gen + 1 };
    note("issue", next);
    return tokenAnswer(next, issuerUrl, famAccount.get(next.fam));
  }

  const issuer = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    async fetch(request) {
      const url = new URL(request.url);
      const base = `http://127.0.0.1:${issuer.port}`;
      switch (url.pathname) {
        case "/.well-known/openid-configuration":
          return Response.json({
            issuer: base,
            device_authorization_endpoint: `${base}/oauth/device`,
            token_endpoint: `${base}/oauth/token`,
            revocation_endpoint: `${base}/oauth/revoke`,
          });
        case "/oauth/device":
          return Response.json({
            device_code: "device-code",
            user_code: "TEST-CODE",
            verification_uri: `${base}/verify`,
            verification_uri_complete: `${base}/verify?code=TEST-CODE`,
            expires_in: 300,
            interval: 1,
          });
        case "/oauth/token":
          return token(await request.text());
        case "/v2/teams": {
          // A login with no account is on the one team it was signed in for.
          const login = parseLogin(bearer(request.headers));
          if (!login) return unauthorized();
          const account = famAccount.get(login.fam);
          const teams = account ? ACCOUNT_TEAMS[account]! : [login.k];
          return Response.json({ teams: teams.map((id) => ({ id, slug: `${id}-slug`, name: TEAM_NAMES[id] })) });
        }
        case "/oauth/revoke":
          return Response.json({ revoked: true });
      }
      return new Response("not found", { status: 404 });
    },
  });
  const issuerUrl = `http://127.0.0.1:${issuer.port}`;

  const gateway = startDynamicFakeGateway(async (body) => {
    // serveFakeGateway records each request just before it calls this.
    const headers = gateway.requests[gateway.requests.length - 1]!.headers;
    const sent = bearer(headers);
    const mark = [...body.matchAll(/Q-(p\d)-(\d+)/g)].at(-1);
    const login = parseLogin(sent);
    if (!mark || !login || sent.startsWith("lpt-rt-")) {
      note("unknown", { what: `model request ${mark?.[0] ?? "?"} with ${sent.slice(0, 40)}` });
      return unauthorized();
    }
    const p = mark[1]!;
    // The chat's team is its team header; one login can serve two teams.
    const header = (headers.get("x-vercel-ai-gateway-team") ?? "").replace(/-slug$/, "");
    const team = header in TEAM_NAMES ? header : login.k;
    const key = keyOf(team, famAccount.get(login.fam));
    // What the store holds as p sends: what p read, or newer.
    snapshot();
    note("send", { p, k: key, fam: login.fam, gen: login.gen });
    await state.hold?.(p, login);
    const ok = !revokedTokens.has(sent) && !revokedFamilies.has(`${login.k}-${login.fam}`);
    note("answer", { p, ok });
    return ok ? fakeGatewayFinalText(`ANSWER-${p}-${mark[2]}`) : unauthorized();
  });

  const fxDir = join(home, ".fx");
  mkdirSync(fxDir, { recursive: true, mode: 0o700 });
  chmodSync(fxDir, 0o700);

  return {
    home,
    log,
    note,
    snapshot,
    state,
    refuseNext,
    issuerUrl,
    gateway,
    /** The gateway stops taking `login`'s access token. */
    revoke(login: LoginId) {
      revokedTokens.add(access(login));
      note("revoke", login);
    },
    /** Saves `login` in ~/.fx/auth.json, as an old fx's sign-in does. */
    writeOldRecord(login: LoginId) {
      note("oldsignin", login);
      writeAtomic(join(fxDir, "auth.json"), JSON.stringify({
        version: 1,
        issuer: issuerUrl,
        client_id: CLIENT_ID,
        access_token: access(login),
        refresh_token: refresh(login),
        expires_at_ms: Date.now() + 3_600_000,
        scope: "openid offline_access use:ai-gateway",
        token_type: "Bearer",
        team_id: login.k,
        team_slug: `${login.k}-slug`,
      }) + "\n");
      snapshot();
    },
    /** The names an fx on this profile gets. */
    env(): Record<string, string> {
      return {
        HOME: home,
        PATH: process.env.PATH ?? "/usr/bin:/bin",
        TERM: "xterm-256color",
        FX_SOUND: "0",
        FX_DISABLE_KEYCHAIN: "1",
        FX_TEST_SKIP_ONBOARDING: "1",
        FX_AUTO_UPGRADE: "0",
        FX_E2E_DISABLE_DOTENV: "1",
        FX_NO_OPEN_BROWSER: "1",
        FX_OAUTH_CLIENT_ID: CLIENT_ID,
        FX_TEST_OAUTH_ISSUER_URL: issuerUrl,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
        FX_MODEL: FAKE_GATEWAY_MODEL,
      };
    },
    stop() {
      gateway.stop();
      issuer.stop(true);
    },
  };
}

// ---------------------------------------------------------------- driving fx

const cleanups: Array<() => void | Promise<void>> = [];
afterEach(async () => {
  for (const cleanup of cleanups.splice(0).reverse()) {
    try {
      await cleanup();
    } catch {
      // Every cleanup runs; a session that already ended has nothing to stop.
    }
  }
});

async function untilTrue(condition: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (!condition()) {
    if (Date.now() > deadline) return false;
    await Bun.sleep(20);
  }
  return true;
}

// The agent list of a process with several fx instances (Ctrl+X), as
// tests/e2e/login-per-team.test.ts reads it: its rows, top to bottom, and the
// selected one, which the list draws bold.
const AGENT_LIST_HINT = "enter switch";

function instanceRows(paneEscapes: string): Array<{ name: string; selected: boolean }> {
  const rows: Array<{ name: string; selected: boolean }> = [];
  for (const line of paneEscapes.split("\n")) {
    const row = /^ {2}(fx \d+) {2,}\S/.exec(line.replace(/\x1b\[[0-9;]*m/g, ""));
    if (row) rows.push({ name: row[1]!, selected: line.includes("\x1b[1m") });
  }
  return rows;
}

/** Drives fx along the scenario and returns its log; each deadline that passes is a record, not a throw. */
async function driveRun(world: World, out: string): Promise<LoginRecord[]> {
  const { note, snapshot } = world;
  const chats = new Map<string, TmuxSession>();
  // The instance each multi-instance session shows.
  const shown = new Map<TmuxSession, number>();

  /** Shows p's instance on its process's screen, as a person does with Ctrl+X. */
  const show = async (p: string) => {
    const chat = chats.get(p)!;
    const want = INSTANCE[p];
    if (want === undefined || shown.get(chat) === want) return;
    const of = Object.keys(INSTANCE).length;
    await chat.sendKeys("C-x");
    await chat.waitForText(AGENT_LIST_HINT, 30_000);
    const pane = await chat.capturePaneEscapes();
    const rows = instanceRows(pane);
    const from = rows.findIndex((row) => row.selected);
    const to = rows.findIndex((row) => row.name === `fx ${want}`);
    if (from < 0 || to < 0) throw new Error(`no fx ${want} row in the agent list:\n${pane}`);
    for (let step = 0; step < Math.abs(to - from); step += 1) await chat.sendKeys(to > from ? "Down" : "Up");
    await chat.sendKeys("Enter");
    await chat.waitForPane((value) => !value.includes(AGENT_LIST_HINT) && value.includes(`fx ${want}/${of}`), 30_000);
    await chat.waitForComposer(30_000);
    shown.set(chat, want);
  };

  /** One fx process showing several instances, one chat each; instance 1 is on screen. */
  const startHost = async (ps: string[]) => {
    for (const p of ps) note("start", { p });
    const stderrPath = join(out, `${HOST}-stderr.log`);
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(binary),
      env: { ...world.env(), FX_TEST_INSTANCES: String(ps.length), FX_TRACE_LOG: join(out, `${HOST}-trace.log`) },
      stderrPath,
      width: 110,
      height: 32,
    });
    cleanups.push(async () => {
      writeFileSync(join(out, `${HOST}-pane.txt`), await session.capturePane().catch(() => ""));
      await session.kill();
    });
    for (const p of ps) chats.set(p, session);
    await session.waitForText(`fx 1/${ps.length}`, 30_000).catch(() => {});
    await session.waitForComposer(30_000).catch(() => {});
    shown.set(session, 1);
  };

  const startChat = async (p: string) => {
    note("start", { p });
    const stderrPath = join(out, `${p}-stderr.log`);
    writeFileSync(stderrPath, "");
    const session = await TmuxSession.create({
      cmd: shellQuote(binary),
      env: { ...world.env(), FX_TRACE_LOG: join(out, `${p}-trace.log`) },
      stderrPath,
      width: 110,
      height: 32,
    });
    cleanups.push(async () => {
      writeFileSync(join(out, `${p}-pane.txt`), await session.capturePane().catch(() => ""));
      await session.kill();
    });
    chats.set(p, session);
    await session.waitForComposer(30_000).catch(() => {});
    return session;
  };
  const answered = async (p: string, n: number) => {
    try {
      await chats.get(p)!.waitForReplyAndTurnEnd(`ANSWER-${p}-${n}`, ANSWER_MS);
      return true;
    } catch {
      note("noanswer", { p });
      return false;
    }
  };
  const ask = async (p: string, n: number) => {
    await show(p);
    await chats.get(p)!.sendText(`Q-${p}-${n}`);
    await answered(p, n);
    snapshot();
  };
  const waits = async (p: string) => {
    try {
      await chats.get(p)!.waitForText(WAITING_FOR_SIGN_IN, WAIT_MS);
      note("wait", { p });
    } catch {
      note("nowait", { p });
    }
  };
  /** `fx login vercel` granted login <<fam, 0>> for `team`, of `account` when given. */
  const signIn = async (team: string, fam: number, account?: string) => {
    const k = keyOf(team, account);
    const teams = account ? ACCOUNT_TEAMS[account]! : [team];
    world.state.grant = { k: team, fam, gen: 0, account };
    note("signin", { k, fam, acct: account ?? "none" });
    const logPath = join(out, `login-${k}-${fam}.log`);
    let code: number;
    if (teams.length === 1) {
      // One team: fx picks it with no terminal.
      const login = bunSpawnFx(["login", "vercel"], {
        bin: binary,
        cwd: world.home,
        env: world.env(),
        stdin: new Response(""),
        stdout: "pipe",
        stderr: "pipe",
      });
      const timer = setTimeout(() => login.kill("SIGKILL"), 60_000);
      const [exit, stdout, stderr] = await Promise.all([
        login.exited,
        new Response(login.stdout).text(),
        new Response(login.stderr).text(),
      ]);
      clearTimeout(timer);
      code = exit;
      writeFileSync(logPath, `exit ${code}\n-- stdout\n${stdout}\n-- stderr\n${stderr}`);
    } else {
      // Several teams: fx asks for one by its number, in a terminal.
      const stderrPath = join(out, `login-${k}-${fam}-stderr.log`);
      writeFileSync(stderrPath, "");
      const login = await TmuxSession.create({
        cmd: [binary, "login", "vercel"].map(shellQuote).join(" "),
        env: world.env(),
        stderrPath,
        width: 110,
        height: 32,
        remainOnExit: true,
      });
      cleanups.push(() => login.kill());
      try {
        await login.waitForText("Select a Vercel team for AI Gateway", 30_000);
        await login.sendLiteral(String(teams.indexOf(team) + 1));
        await login.waitForPane(() => !login.isPaneAlive(), 30_000);
        code = login.recordedExitStatus() ?? -1;
      } catch {
        code = -1;
      }
      writeFileSync(logPath, `exit ${code}\n-- pane\n${await login.capturePane().catch(() => "")}`);
    }
    world.state.grant = null;
    note("signed", { k, code });
    snapshot();
  };
  /** `/login` in p's chat, Vercel, and `team` in the team column, on its working login: no new sign-in. */
  const pickTeam = async (p: string, account: string, team: string, fam: number) => {
    const chat = chats.get(p)!;
    const k = keyOf(team, account);
    note("pick", { p, k, fam });
    let code = 0;
    try {
      await show(p);
      await chat.sendText("/login");
      await chat.waitForPane((pane) => pane.includes("vercel") && pane.includes("codex"), 30_000);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => pane.includes("oauth") && pane.includes("api-key"), 30_000);
      await chat.sendKeys("Enter");
      await chat.waitForText(`${team}-slug`, 30_000);
      // The column starts on the chat's team, the account's first.
      for (let i = 0; i < ACCOUNT_TEAMS[account]!.indexOf(team); i += 1) await chat.sendKeys("Down");
      await chat.sendKeys("Enter");
      await chat.waitForText(`Changed Vercel team to ${TEAM_NAMES[team]}`, 30_000);
    } catch {
      code = 1;
    }
    note("signed", { k, code });
    snapshot();
  };

  /** `/resume` in p's chat, and the session whose first prompt is `first`, saved on key k. */
  const resume = async (p: string, first: string, k: string) => {
    const chat = chats.get(p)!;
    note("resume", { p, k });
    try {
      await show(p);
      await chat.sendText("/resume");
      await chat.waitForPane((pane) => /Sessions \d+/.test(pane), 30_000);
      await chat.sendLiteralText(first);
      await chat.waitForPane((pane) => pane.includes("Sessions 1"), 30_000);
      await chat.sendKeys("Enter");
      await chat.waitForPane((pane) => pane.includes(first.replace(/^Q-/, "ANSWER-")), 30_000);
      await chat.waitForComposer(30_000);
    } catch {
      note("noresume", { p });
    }
    snapshot();
  };

  snapshot();
  // An old fx signed in to team_a; the first new fx moves its record.
  world.writeOldRecord({ k: "team_a", fam: 1, gen: 0 });
  await startChat("p1");
  await ask("p1", 1);
  await startChat("p2");
  await ask("p2", 1);

  // `fx login` for team_b keeps team_a's login and makes team_b the last.
  await signIn("team_b", 2);
  await startChat("p3");
  await ask("p3", 1);
  await ask("p1", 2);

  // team_a's token stops working: one renewal under team_a's lock.
  world.revoke({ k: "team_a", fam: 1, gen: 0 });
  await ask("p1", 3);
  await ask("p2", 3);

  // team_a's renewal is refused while both chats on it are past their send.
  world.revoke({ k: "team_a", fam: 1, gen: 1 });
  world.refuseNext.add("team_a");
  const both = barrier(2);
  const held = new Set<string>();
  world.state.hold = async (p, login) => {
    if (login.k !== "team_a" || login.fam !== 1 || login.gen !== 1 || held.has(p) || (p !== "p1" && p !== "p2")) return;
    held.add(p);
    await Promise.race([both(), Bun.sleep(HOLD_MS)]);
  };
  await chats.get("p2")!.sendText("Q-p2-4");
  await untilTrue(() => held.has("p2"), ANSWER_MS);
  await chats.get("p1")!.sendText("Q-p1-4");
  await waits("p2");
  await waits("p1");
  world.state.hold = null;
  snapshot();

  // A sign-in for team_b must not wake the chats on team_a.
  await signIn("team_b", 3);
  await Bun.sleep(3_000);
  snapshot();

  // One sign-in for team_a wakes both.
  await signIn("team_a", 4);
  await answered("p1", 4);
  await answered("p2", 4);
  snapshot();
  await ask("p3", 2);

  // An old fx signs in again; a new fx moves the record again.
  world.writeOldRecord({ k: "team_a", fam: 5, gen: 0 });
  note("start", { p: "p4" });
  const once = bunSpawnFx(["ask", "--no-save", "Q-p4-1"], {
    bin: binary,
    cwd: world.home,
    env: world.env(),
    stdout: "pipe",
    stderr: "pipe",
  });
  const timer = setTimeout(() => once.kill("SIGKILL"), 60_000);
  const [askCode, askOut, askErr] = await Promise.all([
    once.exited,
    new Response(once.stdout).text(),
    new Response(once.stderr).text(),
  ]);
  clearTimeout(timer);
  writeFileSync(join(out, "p4-ask.log"), `exit ${askCode}\n-- stdout\n${askOut}\n-- stderr\n${askErr}`);
  if (!askOut.includes("ANSWER-p4-1")) note("noanswer", { p: "p4" });
  snapshot();

  // Account X signs in on team A; two new chats start on it.
  await signIn("team_a", 6, "acct_x");
  await startChat("p5");
  await ask("p5", 1);
  await startChat("p6");
  await ask("p6", 1);
  // p6 picks team B on the same working login: an entry for X's credential.
  await pickTeam("p6", "acct_x", "team_b", 6);
  await ask("p6", 2);
  // Account Y signs in on team A: X's chats keep X's login.
  await signIn("team_a", 7, "acct_y");
  await ask("p5", 2);
  await ask("p6", 3);
  // X's token stops working: one renewal of X's credential serves both teams.
  world.revoke({ k: "team_a", fam: 6, gen: 0 });
  await ask("p5", 3);
  await ask("p6", 4);

  // One fx with two instances starts on Y's team A, the key chosen last. p5
  // ends, and instance 2 (p8) resumes p5's session, saved on X's team A.
  const p5 = chats.get("p5")!;
  await p5.sendText("/quit");
  await p5.waitForSessionEnd(30_000);
  await startHost(["p7", "p8"]);
  await ask("p7", 1);
  await resume("p8", "Q-p5-1", XA);
  await ask("p8", 1);
  await ask("p7", 2);
  // p8 picks team B on X's working login; p7 stays on Y's team A.
  await pickTeam("p8", "acct_x", "team_b", 6);
  await ask("p8", 2);
  await ask("p7", 3);
  // X's token stops working: p8 renews X's credential; p7 keeps Y's login.
  world.revoke({ k: "team_a", fam: 6, gen: 1 });
  await ask("p8", 3);
  await ask("p7", 4);
  return [...world.log];
}

function summary(verdict: Verdict) {
  return {
    verdict: verdict.verdict,
    broken: verdict.broken,
    firstBad: verdict.firstBad ? `record ${verdict.firstBad.index + 1}: ${JSON.stringify(verdict.firstBad.record)}` : null,
    detail: verdict.detail ?? null,
  };
}

test.skipIf(!tmuxAvailable())(
  "three fx TUIs and fx login keep one login per team along LoginPerTeam design B",
  async () => {
    const home = mkdtempSync(join(tmpdir(), "fx-tla-login-per-team-"));
    cleanups.push(() => rmSync(home, { recursive: true, force: true }));
    const out = join(artifacts, "login-per-team");
    mkdirSync(out, { recursive: true });
    const world = startWorld(home);
    cleanups.push(() => world.stop());
    const records = await driveRun(world, out);
    const verdict = await checkLoginTrace(records, out);
    console.log(`login per team driver: ${JSON.stringify(summary(verdict))}\nartifacts: ${out}`);
    expect(summary(verdict)).toEqual({ verdict: "ACCEPTED", broken: [], firstBad: null, detail: null });
  },
  300_000,
);

// ---------------------------------------------------------------- controls

const L = (k: string, fam: number, gen: number): LoginId => ({ k, fam, gen });
type Row = [key: string, cred: string, login: LoginId];
/** A store read: each key's entry, the credential it names, and that credential's login. */
const S = (rows: Row[], index: string[], last: string, legacy: LoginId | typeof NO_LEGACY = NO_LEGACY): LoginRecord => {
  const creds = new Map<string, LoginId>();
  for (const [, c, l] of rows) creds.set(c, l);
  return {
    event: "store",
    data: {
      entries: rows.map(([k, c]) => ({ k, cred: c })),
      creds: [...creds].map(([c, l]) => ({ c, fam: l.fam, gen: l.gen })),
      index,
      last,
      legacy,
    },
  };
};
const E = (event: string, data: { [key: string]: Value }): LoginRecord => ({ event, data });
const send = (p: string, k: string, l: LoginId, ok = true): LoginRecord[] =>
  [E("send", { p, k, fam: l.fam, gen: l.gen }), E("answer", { p, ok })];

/** The run design B allows, as the driver logs it; no account is known, so each login has its own credential. */
function allowedRun(): LoginRecord[] {
  const a10 = L("team_a", 1, 0), a11 = L("team_a", 1, 1), b20 = L("team_b", 2, 0), b30 = L("team_b", 3, 0);
  const a40 = L("team_a", 4, 0), a50 = L("team_a", 5, 0);
  const AB = ["team_a", "team_b"];
  const one: Row[] = [["team_a", "ca1", a10]];
  const two: Row[] = [["team_a", "ca1", a10], ["team_b", "cb2", b20]];
  const renewed: Row[] = [["team_a", "ca1", a11], ["team_b", "cb2", b20]];
  const signedA: Row[] = [["team_a", "ca4", a40], ["team_b", "cb3", b30]];
  return [
    S([], [], ""),
    E("oldsignin", a10), S([], [], "", a10),
    E("start", { p: "p1" }), S(one, ["team_a"], "team_a"), ...send("p1", "team_a", a10), S(one, ["team_a"], "team_a"),
    E("start", { p: "p2" }), S(one, ["team_a"], "team_a"), ...send("p2", "team_a", a10), S(one, ["team_a"], "team_a"),
    E("signin", { k: "team_b", fam: 2, acct: "none" }), E("signed", { k: "team_b", code: 0 }), S(two, AB, "team_b"),
    E("start", { p: "p3" }), S(two, AB, "team_b"), ...send("p3", "team_b", b20), S(two, AB, "team_b"),
    S(two, AB, "team_b"), ...send("p1", "team_a", a10), S(two, AB, "team_b"),
    E("revoke", a10),
    S(two, AB, "team_b"), ...send("p1", "team_a", a10, false),
    S(two, AB, "team_b"), E("redeem", a10), E("issue", a11),
    S(renewed, AB, "team_b"), ...send("p1", "team_a", a11), S(renewed, AB, "team_b"),
    S(renewed, AB, "team_b"), ...send("p2", "team_a", a10, false),
    S(renewed, AB, "team_b"), ...send("p2", "team_a", a11), S(renewed, AB, "team_b"),
    E("revoke", a11),
    S(renewed, AB, "team_b"), E("send", { p: "p2", k: "team_a", fam: 1, gen: 1 }),
    S(renewed, AB, "team_b"), E("send", { p: "p1", k: "team_a", fam: 1, gen: 1 }),
    E("answer", { p: "p2", ok: false }), E("answer", { p: "p1", ok: false }),
    S(renewed, AB, "team_b"), E("redeem", a11), E("refuse", a11),
    E("wait", { p: "p2" }), E("wait", { p: "p1" }), S([["team_b", "cb2", b20]], ["team_b"], "team_b"),
    E("signin", { k: "team_b", fam: 3, acct: "none" }), E("signed", { k: "team_b", code: 0 }), S([["team_b", "cb3", b30]], ["team_b"], "team_b"),
    S([["team_b", "cb3", b30]], ["team_b"], "team_b"),
    E("signin", { k: "team_a", fam: 4, acct: "none" }), S(signedA, ["team_b", "team_a"], "team_a"),
    ...send("p1", "team_a", a40), E("signed", { k: "team_a", code: 0 }), S(signedA, ["team_b", "team_a"], "team_a"),
    ...send("p2", "team_a", a40), S(signedA, ["team_b", "team_a"], "team_a"),
    S(signedA, ["team_b", "team_a"], "team_a"), ...send("p3", "team_b", b30), S(signedA, ["team_b", "team_a"], "team_a"),
    E("oldsignin", a50), S(signedA, ["team_b", "team_a"], "team_a", a50),
    E("start", { p: "p4" }), S([["team_a", "ca5", a50], ["team_b", "cb3", b30]], ["team_b", "team_a"], "team_a"),
    ...send("p4", "team_a", a50),
    S([["team_a", "ca5", a50], ["team_b", "cb3", b30]], ["team_b", "team_a"], "team_a"),
    ...accountPart([["team_a", "ca5", a50], ["team_b", "cb3", b30]], ["team_b", "team_a"]),
    ...hostPart([["team_a", "ca5", a50], ["team_b", "cb3", b30]], ["team_b", "team_a"]),
  ];
}

const XA = "acct_x.team_a", XB = "acct_x.team_b", YA = "acct_y.team_a";

/** The account part of the run: X on team A, a team B pick in p6, Y on team A, and a renewal of X's credential. */
function accountPart(base: Row[], baseIndex: string[]): LoginRecord[] {
  const x60 = L("team_a", 6, 0), x61 = L("team_a", 6, 1), y70 = L("team_a", 7, 0);
  const x: Row[] = [...base, [XA, "acct_x", x60]];
  const xi = [...baseIndex, XA];
  const picked: Row[] = [...x, [XB, "acct_x", x60]];
  const pi = [...xi, XB];
  const y: Row[] = [...picked, [YA, "acct_y", y70]];
  const yi = [...pi, YA];
  const renewed: Row[] = [...base, [XA, "acct_x", x61], [XB, "acct_x", x61], [YA, "acct_y", y70]];
  return [
    E("signin", { k: XA, fam: 6, acct: "acct_x" }), E("signed", { k: XA, code: 0 }), S(x, xi, XA),
    E("start", { p: "p5" }), S(x, xi, XA), ...send("p5", XA, x60), S(x, xi, XA),
    E("start", { p: "p6" }), S(x, xi, XA), ...send("p6", XA, x60), S(x, xi, XA),
    E("pick", { p: "p6", k: XB, fam: 6 }), E("signed", { k: XB, code: 0 }), S(picked, pi, XB),
    S(picked, pi, XB), ...send("p6", XB, x60), S(picked, pi, XB),
    E("signin", { k: YA, fam: 7, acct: "acct_y" }), E("signed", { k: YA, code: 0 }), S(y, yi, YA),
    S(y, yi, YA), ...send("p5", XA, x60), S(y, yi, YA),
    S(y, yi, YA), ...send("p6", XB, x60), S(y, yi, YA),
    E("revoke", x60),
    S(y, yi, YA), ...send("p5", XA, x60, false),
    S(y, yi, YA), E("redeem", x60), E("issue", x61),
    S(renewed, yi, YA), ...send("p5", XA, x61), S(renewed, yi, YA),
    S(renewed, yi, YA), ...send("p6", XB, x60, false),
    S(renewed, yi, YA), ...send("p6", XB, x61), S(renewed, yi, YA),
  ];
}

/** The two-instance part: p7 on Y's team A, p8 resumes X's team A, picks team B, and renews X's credential. */
function hostPart(base: Row[], baseIndex: string[]): LoginRecord[] {
  const x61 = L("team_a", 6, 1), x62 = L("team_a", 6, 2), y70 = L("team_a", 7, 0);
  const rows: Row[] = [...base, [XA, "acct_x", x61], [XB, "acct_x", x61], [YA, "acct_y", y70]];
  const renewed: Row[] = [...base, [XA, "acct_x", x62], [XB, "acct_x", x62], [YA, "acct_y", y70]];
  const index = [...baseIndex, XA, XB, YA];
  return [
    E("start", { p: "p7" }), E("start", { p: "p8" }), S(rows, index, YA),
    ...send("p7", YA, y70), S(rows, index, YA),
    E("resume", { p: "p8", k: XA }), S(rows, index, YA),
    S(rows, index, YA), ...send("p8", XA, x61), S(rows, index, YA),
    S(rows, index, YA), ...send("p7", YA, y70), S(rows, index, YA),
    E("pick", { p: "p8", k: XB, fam: 6 }), E("signed", { k: XB, code: 0 }), S(rows, index, XB),
    S(rows, index, XB), ...send("p8", XB, x61), S(rows, index, XB),
    S(rows, index, XB), ...send("p7", YA, y70), S(rows, index, XB),
    E("revoke", x61),
    S(rows, index, XB), ...send("p8", XB, x61, false),
    S(rows, index, XB), E("redeem", x61), E("issue", x62),
    S(renewed, index, XB), ...send("p8", XB, x62), S(renewed, index, XB),
    S(renewed, index, XB), ...send("p7", YA, y70), S(renewed, index, XB),
  ];
}

/** The index of chat p's first send after the first record that `after` picks. */
function sendAfter(run: LoginRecord[], after: (r: LoginRecord) => boolean, p: string): number {
  const from = run.findIndex(after);
  return run.findIndex((r, i) => i > from && r.event === "send" && r.data.p === p);
}

/** `run` with the record that `match` picks first replaced by `make(record)`. */
function plant(run: LoginRecord[], match: (r: LoginRecord, i: number) => boolean, make: (r: LoginRecord) => LoginRecord[]): LoginRecord[] {
  const at = run.findIndex(match);
  if (at < 0) throw new Error("no record to plant at");
  return [...run.slice(0, at), ...make(run[at]!), ...run.slice(at + 1)];
}

const storeHolds = (r: LoginRecord, fam: number) =>
  r.event === "store" && (r.data.creds as { fam: number }[]).some((c) => c.fam === fam);

const controls: { name: string; records: () => LoginRecord[]; expect: Verdict["verdict"]; broken?: string }[] = [
  { name: "allowed", records: allowedRun, expect: "ACCEPTED" },
  {
    // fx before the keyed store: a sign-in for team_b replaces team_a's login.
    name: "lost-login",
    records: () => plant(allowedRun(), (r) => storeHolds(r, 2), () => [S([["team_b", "cb2", L("team_b", 2, 0)]], ["team_b"], "team_b")]),
    expect: "VIOLATES",
    broken: "NoLostLogin",
  },
  {
    // A sign-in for team_b writes team_a's credential.
    name: "sign-in-writes-other-credential",
    records: () => plant(allowedRun(), (r) => storeHolds(r, 2), () =>
      [S([["team_a", "ca1", L("team_b", 2, 0)], ["team_b", "ca1", L("team_b", 2, 0)]], ["team_a", "team_b"], "team_b")]),
    expect: "VIOLATES",
    broken: "StoreStepB",
  },
  {
    // p1 sends for team_b after the team_b sign-in.
    name: "chat-moved",
    records: () => {
      const run = allowedRun();
      const p3 = run.findIndex((r) => r.event === "send" && r.data.p === "p3");
      const at = run.findIndex((r, i) => i > p3 && r.event === "send" && r.data.p === "p1");
      run[at] = E("send", { p: "p1", k: "team_b", fam: 2, gen: 0 });
      return run;
    },
    expect: "VIOLATES",
    broken: "NoSilentMove",
  },
  {
    // The second chat redeems the refused refresh token again.
    name: "spent-refresh",
    records: () => plant(allowedRun(), (r) => r.event === "refuse", (r) => [r, E("redeem", L("team_a", 1, 1)), E("refuse", L("team_a", 1, 1))]),
    expect: "VIOLATES",
    broken: "NoSpentRefresh",
  },
  {
    // The move copies the old record and keeps it, until the renewal.
    name: "old-record-kept",
    records: () => {
      const run = allowedRun();
      const moved = run.findIndex((r, i) => i > 2 && r.event === "store" && (r.data.index as string[]).length > 0);
      const renewal = run.findIndex((r) => r.event === "redeem");
      return run.map((r, i) =>
        i >= moved && i < renewal && r.event === "store" ? { event: "store", data: { ...r.data, legacy: L("team_a", 1, 0) } } : r);
    },
    expect: "VIOLATES",
    broken: "MoveOldRecord",
  },
  {
    // A waiting chat on team_a goes on with team_b's new login.
    name: "woke-on-other-key",
    records: () => plant(allowedRun(), (r) => storeHolds(r, 3), (r) => [r, ...send("p1", "team_b", L("team_b", 3, 0))]),
    expect: "VIOLATES",
    broken: "WakeOnOwnKey",
  },
  {
    // Account Y's sign-in writes account X's credential.
    name: "y-writes-x-credential",
    records: () => {
      const run = allowedRun();
      const at = run.findIndex((r) => r.event === "signed" && r.data.k === YA) + 1;
      const store = run[at]!;
      const y70 = { c: "acct_x", fam: 7, gen: 0 };
      run[at] = {
        event: "store",
        data: {
          ...store.data,
          entries: (store.data.entries as { k: string; cred: string }[]).map((e) => (e.k === YA ? { k: YA, cred: "acct_x" } : e)),
          creds: (store.data.creds as { c: string }[]).filter((c) => c.c !== "acct_y").map((c) => (c.c === "acct_x" ? y70 : c)),
        },
      };
      return run;
    },
    expect: "VIOLATES",
    broken: "NoLostLogin",
  },
  {
    // p6's team pick copies X's token into a credential of its own, and p6 later redeems that copy too.
    name: "pick-copies-token",
    records: () => {
      const run = allowedRun();
      const pick = run.findIndex((r) => r.event === "pick");
      const copied = run.map((r, i) => {
        if (i <= pick || r.event !== "store") return r;
        const entries = r.data.entries as { k: string; cred: string }[];
        const creds = r.data.creds as { c: string; fam: number; gen: number }[];
        if (!entries.some((e) => e.k === XB)) return r;
        return {
          event: "store",
          data: {
            ...r.data,
            entries: entries.map((e) => (e.k === XB ? { k: XB, cred: "c00000000000000aa" } : e)),
            creds: [...creds, { c: "c00000000000000aa", fam: 6, gen: 0 }],
          },
        };
      });
      const refused = copied.findIndex((r, i) => i > pick && r.event === "answer" && r.data.p === "p6" && r.data.ok === false);
      return [...copied.slice(0, refused + 1), E("redeem", L("team_a", 6, 0)), ...copied.slice(refused + 1)];
    },
    expect: "VIOLATES",
    broken: "NoSpentRefresh",
  },
  {
    // The second team_b sign-in leaves team_b's earlier credential behind.
    name: "unused-credential",
    records: () => {
      const run = allowedRun();
      const at = run.findIndex((r) => r.event === "signed" && r.data.k === "team_b" && run.indexOf(r) > 40) + 1;
      const store = run[at]!;
      run[at] = { event: "store", data: { ...store.data, creds: [...(store.data.creds as Value[]), { c: "cb2", fam: 2, gen: 0 }] } };
      return run;
    },
    expect: "VIOLATES",
    broken: "NoUnusedCredential",
  },
  {
    // The resume in instance 2 moves instance 1 too: p7 sends on X's team A (/104).
    name: "resume-moves-other-chat",
    records: () => {
      const run = allowedRun();
      run[sendAfter(run, (r) => r.event === "resume", "p7")] = E("send", { p: "p7", k: XA, fam: 6, gen: 1 });
      return run;
    },
    expect: "VIOLATES",
    broken: "NoSilentMove",
  },
  {
    // p8's renewal of X's login becomes the process's: p7 sends X's new token on team B.
    name: "renewal-moves-other-chat",
    records: () => {
      const run = allowedRun();
      run[sendAfter(run, (r) => r.event === "issue" && r.data.gen === 2, "p7")] = E("send", { p: "p7", k: XB, fam: 6, gen: 2 });
      return run;
    },
    expect: "VIOLATES",
    broken: "NoSilentMove",
  },
  {
    name: "impossible-record",
    records: () => plant(allowedRun(), (r) => r.event === "revoke", (r) => [r, E("unknown", { what: "a model request with another token" })]),
    expect: "REJECTED",
  },
  { name: "empty", records: () => [], expect: "INCONCLUSIVE" },
];

for (const control of controls) {
  test(`control: ${control.name} is ${control.expect}${control.broken ? ` (${control.broken})` : ""}`, async () => {
    const verdict = await checkLoginTrace(control.records(), join(artifacts, `control-${control.name}`));
    expect(verdict.verdict).toBe(control.expect);
    if (control.broken) expect(verdict.broken).toContain(control.broken);
  }, 120_000);
}
