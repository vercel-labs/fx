// fx doctor through the built binary: each check against a local stand-in
// that works, fails, or hangs on purpose.
import { afterEach, describe, expect, test } from "bun:test";
import { spawnSync } from "node:child_process";
import { chmodSync, copyFileSync, existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, symlinkSync, utimesSync, writeFileSync } from "node:fs";
import { writeChatGptLogin, writeGrokLogin } from "./usage-fakes";
import { createConfiguredProviderFixture } from "./fixtures/chat-completions";
import { endPending, untilStopped } from "./fixtures/held-replies";
import { join } from "node:path";
import { cleanupIsolatedTestHome, FX_BIN, makeSkillFixtureRoot } from "../evals/eval-helpers";
import { answeredToolRun, TmuxSession, tmuxAvailable } from "./tmux-helpers";
import { bunSpawnFx, spawnFxSync } from "./fx-spawn";

const MODEL = "fake/doctor-model";
const MODERN_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
const TIMEOUT = 40_000;

const cleanups: Array<() => void> = [];
afterEach(() => {
  while (cleanups.length) cleanups.pop()!();
});

type Root = { root: string; home: string; workspace: string; bin: string };

function makeRoot(): Root {
  // Keep the root under /tmp so the MCP owner socket stays within macOS's 103-byte Unix address limit.
  const root = makeSkillFixtureRoot("0-", "/tmp");
  cleanups.push(() => cleanupIsolatedTestHome(root));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const bin = join(root, "bin");
  for (const dir of [join(home, ".fx"), workspace, bin]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  return { root, home, workspace, bin };
}

/** A server whose stop at the end of the test also ends each reply still held. */
function serveUntilTestEnds(fetch: (req: Request) => Response | Promise<Response>) {
  const pending = new Set<() => void>();
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch: (req) => untilStopped(pending, Promise.resolve(fetch(req)), "test ended"),
  });
  cleanups.push(() => {
    server.stop(true);
    endPending(pending);
  });
  return server;
}

/** A gateway that serves the models list, with `answer` deciding each reply. */
function gateway(answer: (req: Request) => Response | Promise<Response>) {
  const server = serveUntilTestEnds((req) => {
    if (new URL(req.url).pathname !== "/coding-agent/v1/models") return new Response("not found", { status: 404 });
    return answer(req);
  });
  const base = `http://127.0.0.1:${server.port}`;
  return { FX_GATEWAY_BASE_URL: base, FX_TEST_GATEWAY_MODELS_URL: `${base}/coding-agent/v1/models` };
}

const models = (ids: string[]) => Response.json({ data: ids.map((id) => ({ id, type: "language", tags: ["tool-use"] })) });
const acceptingGateway = () => gateway(() => models([MODEL]));

/**
 * Only the parent's locale and temp folder pass through, so no credential in
 * it, such as GH_TOKEN, GITHUB_TOKEN, or AI_GATEWAY_API_KEY, reaches doctor or
 * its children. PATH is the test's own bin folder alone, so a gh or fx the
 * machine has never runs; fixtures name every other tool by its full path.
 */
const PASSED_ENV = ["TMPDIR", "LANG", "LC_ALL", "LC_CTYPE", "TZ"];

function env(r: Root, extra: Record<string, string | undefined> = {}): Record<string, string> {
  const merged: Record<string, string | undefined> = {
    ...Object.fromEntries(PASSED_ENV.map((k) => [k, process.env[k]])),
    HOME: r.home,
    PATH: r.bin,
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    FX_MODEL: MODEL,
    ...extra,
  };
  return Object.fromEntries(Object.entries(merged).filter(([, v]) => v !== undefined)) as Record<string, string>;
}

/** setpriv's flags that drop every capability, so a file's mode decides who reads it. */
const DROP_CAPABILITIES = "--inh-caps=-all --ambient-caps=-all --bounding-set=-all";

/** The full path of a setpriv whose `DROP_CAPABILITIES` leave a file of mode
 * 0111 unreadable, as it is for a user who is not root; null when this machine
 * has none, such as macOS. */
function setprivThatDropsReads(): string | null {
  if (!existsSync("/proc/self/exe")) return null;
  const setpriv = Bun.which("setpriv");
  if (!setpriv) return null;
  const dir = mkdtempSync(join("/tmp", "fx-doctor-setpriv-"));
  try {
    const probe = join(dir, "probe");
    writeFileSync(probe, "");
    chmodSync(probe, 0o111);
    const run = spawnSync("/bin/sh", ["-c", `exec "$1" ${DROP_CAPABILITIES} /bin/sh -c 'test ! -r "$1"' sh "$2"`, "sh", setpriv, probe]);
    return run.status === 0 ? setpriv : null;
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

/** doctor's text report: a check line is two spaces, its mark, its name in
 * a column, and its detail; its fix, when it has one, is the next line. */
const MARK = { ok: "\u2713", warn: "!", fail: "\u2717" } as const;
const FIX = `${" ".repeat(15)}fix: `;

/** A RegExp source for the start of a check line, up to its detail. */
function rowStart(status: keyof typeof MARK, name: string): string {
  return `^  ${MARK[status]} ${name} +`;
}

/** The warn and fail lines in text output that no `fix:` line follows. */
function problemsWithoutFix(stdout: string): string[] {
  const lines = stdout.split("\n");
  return lines.filter((line, i) => /^  (!|✗) /.test(line) && !(lines[i + 1] ?? "").startsWith(FIX));
}

async function doctor(r: Root, environment: Record<string, string>, args: string[] = [], cwd = r.workspace) {
  const started = performance.now();
  const proc = bunSpawnFx(["doctor", ...args], { env: environment, cwd, stdout: "pipe", stderr: "pipe" });
  const killer = setTimeout(() => proc.kill("SIGKILL"), 30_000);
  const [stdout, stderr, code] = await Promise.all([
    new Response(proc.stdout).text(),
    new Response(proc.stderr).text(),
    proc.exited,
  ]);
  clearTimeout(killer);
  // Every problem doctor reports comes with a fix, in text and in JSON.
  if (code === 0 || code === 1) {
    if (args.includes("--json")) {
      const unfixed = JSON.parse(stdout).checks.filter((check: any) => check.status !== "ok" && !check.fix);
      expect(unfixed).toEqual([]);
    } else {
      expect(problemsWithoutFix(stdout)).toEqual([]);
    }
  }
  return { stdout, stderr, code, ms: performance.now() - started };
}

/** Processes whose command line contains `marker`. */
function running(marker: string): string {
  const run = spawnSync("/usr/bin/pgrep", ["-f", marker], { timeout: 10_000 });
  return answeredToolRun(run, `pgrep -f ${marker}`).stdout.toString().trim();
}

/** An fx login with no team, which loads only the public model list. */
function writeTeamlessFxLogin(home: string) {
  writeFileSync(join(home, ".fx", "auth.json"), JSON.stringify({
    version: 1, issuer: "https://vercel.com", client_id: "test-client", access_token: "doctor-teamless-token",
    refresh_token: "doctor-refresh", expires_at_ms: Date.now() + 3_600_000, scope: "openid", token_type: "Bearer",
  }) + "\n", { mode: 0o600 });
}

function writeScript(path: string, body: string) {
  writeFileSync(path, `#!/bin/sh\n${body}\n`);
  chmodSync(path, 0o755);
}

/** A git repository at the workspace, with `origin` at `url` when given. */
function gitRepo(r: Root, url: string | null = "https://github.com/example/repo.git") {
  expect(spawnSync("/usr/bin/git", ["init", "-q", r.workspace]).status).toBe(0);
  if (url) expect(spawnSync("/usr/bin/git", ["-C", r.workspace, "remote", "add", "origin", url]).status).toBe(0);
}

describe("fx doctor provider", () => {
  test("a refused key fails even when the public model list loads", async () => {
    const r = makeRoot();
    const g = gateway((req) => req.headers.get("authorization") ? new Response("unauthorized", { status: 401 }) : models([MODEL]));
    const result = await doctor(r, env(r, { ...g, AI_GATEWAY_API_KEY: "doctor-refused-key" }), ["auth"]);
    expect(result.stdout).toMatch(/^  ✗ auth +/m);
    expect(result.stdout).toContain("fx login");
    expect(result.stdout).not.toContain("doctor-refused-key");
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("a gateway error, a rate limit, and an unreadable answer each say what happened", async () => {
    const cases: Array<[() => Response, number, RegExp, string]> = [
      [() => new Response("boom", { status: 500 }), 1, /^  ✗ provider +AI Gateway answered the check with an error$/m, "run fx doctor auth again later"],
      [() => new Response("slow down", { status: 429 }), 0, /^  ! provider +AI Gateway rate-limited the check/m, "run fx doctor auth again in a minute"],
      [() => new Response("not json", { status: 200, headers: { "content-type": "application/json" } }), 1, /^  ✗ provider +AI Gateway sent a model list fx cannot read$/m, "run fx doctor auth again later"],
    ];
    for (const [answer, code, line, fix] of cases) {
      const r = makeRoot();
      const result = await doctor(r, env(r, { ...gateway(answer), AI_GATEWAY_API_KEY: "doctor-key" }), ["auth"]);
      expect(result.code).toBe(code);
      expect(result.stdout).toMatch(line);
      expect(result.stdout).toContain(`${FIX}${fix}`);
      expect(result.stdout).toMatch(/^  ! auth +.*the provider did not confirm it$/m);
    }
  }, 60_000);

  test("ChatGPT and Grok logins are checked against their own model lists", async () => {
    const codexModel = (slug: string) => ({ slug, visibility: "list", supported_in_api: true, priority: 1, supported_reasoning_levels: [{ effort: "low" }], additional_speed_tiers: [], input_modalities: ["text"], context_window: 272000 });
    const grokModel = (id: string) => ({ id, model: id, api_backend: "responses", context_window: 1000000, supports_reasoning_effort: false, reasoning_efforts: [] });
    const providers = [
      { id: "codex", label: "ChatGPT", model: "gpt-5.4-mini", login: writeChatGptLogin, list: (m: string) => Response.json({ models: [codexModel(m), codexModel("gpt-5.6-luna")] }), urls: (b: string) => ({ FX_TEST_OPENAI_CODEX_MODELS_URL: `${b}/coding-agent/v1/models` }) },
      { id: "grok", label: "Grok", model: "grok-4.20", login: writeGrokLogin, list: (m: string) => Response.json({ data: [grokModel(m)] }), urls: (b: string) => ({ FX_TEST_XAI_GROK_MODELS_URL: `${b}/coding-agent/v1/models`, FX_TEST_XAI_GROK_MODALITIES_URL: `${b}/modalities` }) },
    ];
    // ChatGPT's list must carry the permission reviewer's model to load.
    for (const p of providers) {
      for (const [answer, code, line] of [
        [() => p.list(p.model), 0, new RegExp(`${rowStart("ok", "model")}${p.model}`, "m")],
        [() => p.list("some-other-model"), 1, new RegExp(`${rowStart("fail", "model")}${p.model} `, "m")],
        [() => Response.json({ error: "no" }, { status: 401 }), 1, new RegExp(`${rowStart("fail", "auth")}${p.label} refused the credential$`, "m")],
      ] as Array<[() => Response, number, RegExp]>) {
        const r = makeRoot();
        p.login(r.home);
        const base = gateway(answer).FX_GATEWAY_BASE_URL;
        const result = await doctor(r, env(r, { FX_PROVIDER: p.id, FX_MODEL: p.model, ...p.urls(base) }), ["auth"]);
        expect(result.stdout).toMatch(line);
        expect(result.stdout).not.toMatch(/^  ✗ (provider|startup) /m);
        expect(result.code).toBe(code);
      }
    }
  }, 60_000);

  test("a model the provider does not list fails", async () => {
    const r = makeRoot();
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_MODEL: "nope/missing" }), ["auth"]);
    expect(result.stdout).toMatch(/^  ✓ auth +/m);
    expect(result.stdout).toMatch(/^  ✗ model +.*nope\/missing/m);
    expect(result.stdout).toContain("fx models");
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("a gateway that never answers fails inside the time limit", async () => {
    const r = makeRoot();
    const g = gateway(() => new Promise<Response>(() => {}));
    const result = await doctor(r, env(r, { ...g, AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "1000" }), ["auth"]);
    expect(result.ms).toBeLessThan(4_000);
    expect(result.stdout).toMatch(/^  ✗ provider +could not reach AI Gateway in 1 s$/m);
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("an answer just inside the deadline counts and one just past it does not", async () => {
    const early = makeRoot();
    const fast = gateway(async () => {
      await Bun.sleep(200);
      return models([MODEL]);
    });
    const inside = await doctor(early, env(early, { ...fast, AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "1500" }), ["auth"]);
    expect(inside.stdout).toMatch(/^  ✓ auth +/m);
    expect(inside.stdout).toMatch(/^  ✓ model +/m);

    const late = makeRoot();
    const slow = gateway(async () => {
      await Bun.sleep(2_500);
      return models([MODEL]);
    });
    const past = await doctor(late, env(late, { ...slow, AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "1000" }), ["auth"]);
    expect(past.stdout).toMatch(/^  ✗ provider +.*could not reach/m);
    expect(past.stdout).not.toMatch(/^  ✓ auth +/m);
  }, TIMEOUT);

  test("a public list does not confirm the credential, and a team-less fx login is told to pick a team", async () => {
    const r = makeRoot();
    writeTeamlessFxLogin(r.home);
    let authorized = 0;
    let anonymous = 0;
    const g = gateway((req) => {
      if (req.headers.get("authorization")) authorized += 1;
      else anonymous += 1;
      return models([MODEL]);
    });
    const result = await doctor(r, env(r, g), ["auth"]);
    expect(authorized).toBe(0);
    expect(anonymous).toBe(1);
    expect(result.stdout).not.toContain("accepted the credential");
    expect(result.stdout).toMatch(/^  ! auth +AI Gateway sent only its public model list, so the credential is not confirmed\n {15}fix: fx teams$/m);
    expect(result.stdout).not.toContain("doctor-teamless-token");
  }, TIMEOUT);

  test("a configured provider is not asked, so nothing claims it accepted the credential", async () => {
    const f = createConfiguredProviderFixture();
    cleanups.push(() => f.close());
    f.settings.provider = "remote";
    f.save();
    const r: Root = { root: f.home, home: f.home, workspace: f.workspace, bin: join(f.home, "bin") };
    mkdirSync(r.bin, { mode: 0o700 });
    const result = await doctor(r, env(r, { FX_MODEL: undefined, FX_TEST_PROVIDER_TOKEN: "wrong-token" }), ["auth"]);
    expect(f.requests).toEqual([]);
    expect(result.stdout).not.toContain("accepted the credential");
    expect(result.stdout).not.toMatch(/^  [✓!✗] (provider|model) +/m);
    expect(result.stdout).toMatch(/^  ✓ auth +/m);
  }, TIMEOUT);

  test("with no credential the auth check fails without any request", async () => {
    const r = makeRoot();
    let hits = 0;
    const g = gateway(() => {
      hits += 1;
      return models([MODEL]);
    });
    const result = await doctor(r, env(r, { ...g }), ["auth"]);
    expect(result.stdout).toMatch(/^  ✗ auth +/m);
    expect(result.stdout).toContain("fx login");
    expect(hits).toBe(0);
    expect(result.code).toBe(1);
  }, TIMEOUT);
});

const AREAS = ["install", "config", "auth", "mcp", "sessions", "git", "skills", "themes"];
/** The report's heading for each area, in the same order. */
const HEADINGS = ["Install", "Config", "Auth and model", "MCP servers", "Sessions", "Git", "Skills", "Themes"];

/** A workspace where each outside check leaves a mark: the gateway counts
 * its requests, the approved MCP server writes a file when it starts, and gh
 * writes a file when it runs. */
function markedSetup(gatewayAnswer: (req: Request) => Response | Promise<Response> = () => models([MODEL])) {
  const r = makeRoot();
  let requests = 0;
  const gw = gateway((req) => {
    requests++;
    return gatewayAnswer(req);
  });
  const serverMark = join(r.root, "server-started");
  writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({
    mcp: { ready1: { command: ["/bin/sh", "-c", `: > '${serverMark}'; exec '${process.execPath}' '${MODERN_FIXTURE}'`] } },
  }));
  gitRepo(r);
  const ghMark = join(r.root, "gh-ran");
  writeScript(join(r.bin, "gh"), `: > '${ghMark}'\nexit 0`);
  return {
    r,
    environment: env(r, { ...gw, AI_GATEWAY_API_KEY: "doctor-key" }),
    requests: () => requests,
    serverStarted: () => existsSync(serverMark),
    ghRan: () => existsSync(ghMark),
  };
}

describe("fx doctor areas", () => {
  test("a bare fx doctor checks nothing, starts nothing, and lists every area, in text and JSON", async () => {
    const s = markedSetup();
    const bare = await doctor(s.r, s.environment);
    expect(bare.code).toBe(2);
    expect(bare.stdout).toBe("");
    expect(bare.stderr).toStartWith("fx doctor: name what to check, or use --all\n\n");
    for (const area of AREAS) expect(bare.stderr).toMatch(new RegExp(`^  ${area} +\\S.* (local|network|starts servers)$`, "m"));
    expect(bare.stderr).toEndWith("\nChecks share a 5 s time limit (except --deep). 1 MCP server configured.\nExample: fx doctor mcp sessions\n");

    const json = await doctor(s.r, s.environment, ["--json"]);
    expect(json.code).toBe(2);
    expect(json.stderr).toBe("");
    const failure = JSON.parse(json.stdout);
    expect(failure).toMatchObject({ kind: "doctor", code: "DoctorAreaMissing", error: "name what to check, or use --all", deadline_ms: 5_000, mcp_servers: 1 });
    expect(failure.areas.map((area: any) => area.name)).toEqual(AREAS);
    expect(failure.areas.find((area: any) => area.name === "mcp").reaches).toBe("servers");
    expect(s.requests()).toBe(0);
    expect(s.serverStarted()).toBe(false);
    expect(s.ghRan()).toBe(false);

    // The same setup does start each of them when asked, so their absence
    // above is doctor's doing.
    const all = await doctor(s.r, s.environment, ["--all"]);
    expect(all.code).toBe(0);
    expect(s.requests()).toBeGreaterThan(0);
    expect(s.serverStarted()).toBe(true);
    expect(s.ghRan()).toBe(true);
  }, TIMEOUT);

  test("flag-shaped area names suggest the positional area and list areas without starting checks", async () => {
    const s = markedSetup();
    const flagText = await doctor(s.r, s.environment, ["--mcps"]);
    expect(flagText.code).toBe(2);
    expect(flagText.stdout).toBe("");
    expect(flagText.stderr).toStartWith("fx doctor: unknown flag --mcps; areas are not flags (did you mean mcp?)\n\n");
    for (const area of AREAS) expect(flagText.stderr).toMatch(new RegExp(`^  ${area} +\\S.* (local|network|starts servers)$`, "m"));
    expect(flagText.stderr).toEndWith("\nChecks share a 5 s time limit (except --deep). 1 MCP server configured.\nExample: fx doctor mcp sessions\n");

    const flagJson = await doctor(s.r, s.environment, ["--install", "--json"]);
    expect(flagJson.code).toBe(2);
    expect(flagJson.stderr).toBe("");
    const parsed = JSON.parse(flagJson.stdout);
    expect(parsed).toMatchObject({
      kind: "doctor",
      code: "DoctorAreaFlag",
      error: "unknown flag --install; areas are not flags (did you mean install?)",
      deadline_ms: 5_000,
      mcp_servers: 1,
    });
    expect(parsed.areas.map((area: any) => area.name)).toEqual(AREAS);

    // Real-flag typos still suggest the flag via the standard parser.
    const realTypo = await doctor(s.r, s.environment, ["--al"]);
    expect(realTypo.code).toBe(2);
    expect(realTypo.stderr).toContain("unknown flag --al (did you mean --all?)");
    expect([s.requests(), s.serverStarted(), s.ghRan()]).toEqual([0, false, false]);

    // Unreadable MCP config omits mcp_servers from the usage error instead of failing differently.
    writeFileSync(join(s.r.home, ".fx", "mcp.json"), "{invalid json\n");
    const broken = await doctor(s.r, s.environment, ["--json"]);
    expect(broken.code).toBe(2);
    expect(broken.stderr).toBe("");
    expect(JSON.parse(broken.stdout).mcp_servers).toBeUndefined();
  }, TIMEOUT);

  test("fx doctor --help shows reach labels and the shared 5 s time limit", async () => {
    const r = makeRoot();
    const help = await doctor(r, env(r), ["--help"]);
    expect(help.code).toBe(0);
    expect(help.stderr).toBe("");
    for (const area of AREAS) expect(help.stdout).toMatch(new RegExp(`^  ${area} +\\S.* \\((local|network|starts servers)\\)$`, "m"));
    expect(help.stdout).toContain("--all");
    expect(help.stdout).toContain("5 s");
  }, TIMEOUT);

  test("each area starts only its own outside checks", async () => {
    const s = markedSetup();
    const only = async (area: string) => {
      const result = await doctor(s.r, s.environment, [area, "--json"]);
      const json = JSON.parse(result.stdout);
      expect(json.areas).toEqual([area]);
      expect(json.checks.length).toBeGreaterThan(0);
      for (const check of json.checks) expect(check.area).toBe(area);
      return json;
    };
    for (const area of ["install", "config", "sessions", "skills", "themes"]) await only(area);
    expect([s.requests(), s.serverStarted(), s.ghRan()]).toEqual([0, false, false]);

    const auth = await only("auth");
    expect(auth.checks.find((check: any) => check.name === "auth").status).toBe("ok");
    const asked = s.requests();
    expect(asked).toBeGreaterThan(0);
    expect([s.serverStarted(), s.ghRan()]).toEqual([false, false]);

    await only("git");
    expect(s.ghRan()).toBe(true);
    expect([s.requests(), s.serverStarted()]).toEqual([asked, false]);

    const mcp = await only("mcp");
    expect(mcp.checks.find((check: any) => check.name === "mcp").detail).toContain("ready1");
    expect(s.serverStarted()).toBe(true);
    expect(s.requests()).toBe(asked);
  }, TIMEOUT);

  test("the git check's gh gets none of the fx mcp call access an outer fx's command gave this fx", async () => {
    const r = makeRoot();
    gitRepo(r);
    const seenPath = join(r.root, "gh-seen.txt");
    writeScript(join(r.bin, "gh"), `printf 'socket=%s token=%s prompt=%s' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" "$GH_PROMPT_DISABLED" > '${seenPath}'\nexit 0`);
    // An outer fx's command started this fx, so fx's own environment holds that command's access to the outer chat.
    const outer = { FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "ab".repeat(32) };
    const result = await doctor(r, env(r, outer), ["git", "--json"]);
    expect(JSON.parse(result.stdout).areas).toEqual(["git"]);
    // gh still gets the rest of what doctor gives it, such as its prompts turned off.
    expect(readFileSync(seenPath, "utf8")).toBe("socket= token= prompt=1");
  }, TIMEOUT);

  test("a gateway and an MCP server that never answer cost nothing to a run that names neither", async () => {
    const s = markedSetup(() => new Promise<Response>(() => {}));
    const local = ["install", "config", "sessions", "git", "skills", "themes"];
    const quick = await doctor(s.r, { ...s.environment, FX_TEST_DOCTOR_DEADLINE_MS: "3000" }, local);
    expect(quick.ms).toBeLessThan(2_500);
    expect(s.requests()).toBe(0);
    expect(s.serverStarted()).toBe(false);
    // Named, the gateway holds the run to doctor's limit.
    const slow = await doctor(s.r, { ...s.environment, FX_TEST_DOCTOR_DEADLINE_MS: "3000" }, ["auth"]);
    expect(slow.ms).toBeGreaterThanOrEqual(3_000);
    expect(slow.code).toBe(1);
  }, TIMEOUT);

  test("--all checks every area, and a named area shows only its own heading", async () => {
    const r = makeRoot();
    gitRepo(r);
    writeScript(join(r.bin, "gh"), "exit 0");
    const environment = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });
    const all = JSON.parse((await doctor(r, environment, ["--all", "--json"])).stdout);
    expect(all.areas).toEqual(AREAS);
    expect([...new Set(all.checks.map((check: any) => check.area))].sort()).toEqual([...AREAS].sort());
    const skills = await doctor(r, environment, ["skills"]);
    expect(skills.stdout.split("\n").filter((line) => /^[A-Z]/.test(line))).toEqual(["Skills"]);
    expect(skills.stdout).toContain("  ✓ skills     every skill file loads\n");
  }, TIMEOUT);

  test("each named area shows a line, with no HOME and with every MCP server turned off or rejected", async () => {
    // No HOME and no FX_HOME: fx has no profile folder to read.
    const bare = makeRoot();
    const noHome = env(bare, { HOME: undefined });
    for (const area of AREAS) {
      const json = JSON.parse((await doctor(bare, noHome, [area, "--json"])).stdout);
      expect([area, json.checks.some((check: any) => check.area === area)]).toEqual([area, true]);
    }
    const themes = await doctor(bare, noHome, ["themes"]);
    expect(themes.stdout).toContain("\nThemes\n  ! themes     not checked: HOME is not set to an absolute path\n");

    // One server turned off in ~/.fx/mcp.json, and one project server the person rejected.
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { off1: { command: ["/bin/true"], enabled: false } } }));
    writeFileSync(join(r.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { proj1: { command: "/bin/true" } } }));
    const environment = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });
    expect(spawnFxSync(["mcp", "reject", "proj1"], { env: environment, cwd: r.workspace }).status).toBe(0);
    const text = await doctor(r, environment, ["mcp"]);
    expect(text.stdout).toMatch(/^  ✓ mcp +off1 is turned off, so fx does not start it$/m);
    expect(text.stdout).toMatch(/^  ✓ mcp +proj1 was rejected, so fx does not start it$/m);
    expect(text.code).toBe(0);
    const json = JSON.parse((await doctor(r, environment, ["mcp", "--json"])).stdout);
    for (const check of json.checks.filter((entry: any) => entry.name === "mcp")) expect(check.fix).toBeUndefined();

    // A server whose name fx won't print is skipped, as fx's MCP host skips
    // it, and its skip note is the area's line.
    const odd = makeRoot();
    writeFileSync(join(odd.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { "bad\u001bname": { command: ["/bin/true"] } } }));
    const oddJson = JSON.parse((await doctor(odd, env(odd), ["mcp", "--json"])).stdout);
    expect(oddJson.mcp.servers).toEqual([]);
    expect(oddJson.checks.map((check: any) => check.name)).toEqual(["mcp_config"]);
    expect(oddJson.checks[0].detail).toBe("~/.fx/mcp.json server 'bad\\x1bname' was skipped: its name has a character fx won't print.");

    // A server that needs a variable that is not set is held back, as the
    // MCP host holds it back, and its note is the area's line.
    const unset = makeRoot();
    writeFileSync(join(unset.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { needs_env: { command: ["/bin/true", "${DOCTOR_E2E_UNSET_VAR}"] } } }));
    const unsetJson = JSON.parse((await doctor(unset, env(unset), ["mcp", "--json"])).stdout);
    expect(unsetJson.mcp.servers).toEqual([]);
    expect(unsetJson.checks.map((check: any) => check.name)).toEqual(["mcp_config"]);
    expect(unsetJson.checks[0].detail).toContain("server 'needs_env' field argument requires environment variable 'DOCTOR_E2E_UNSET_VAR'");

    // With no HOME, fx starts no MCP server, so a project's servers are not
    // checked, and the area says so.
    const project = makeRoot();
    writeFileSync(join(project.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { proj1: { command: "/bin/true" } } }));
    const projectText = await doctor(project, env(project, { HOME: undefined }), ["mcp"]);
    expect(projectText.stdout).toContain("\nMCP servers\n  ! mcp        1 MCP server was not checked: HOME is not set to an absolute path\n               fix: set HOME, then run fx doctor mcp again\n");

    // A config issue beside them is its own line, and does not stand in for
    // the servers that were not checked.
    const mixed = makeRoot();
    writeFileSync(join(mixed.workspace, ".mcp.json"), JSON.stringify({
      mcpServers: { proj1: { command: "/bin/true" }, proj2: { command: "/bin/true" }, bad1: { type: "http", url: "http://example.com/mcp" } },
    }));
    const mixedJson = JSON.parse((await doctor(mixed, env(mixed, { HOME: undefined }), ["mcp", "--json"])).stdout);
    expect(mixedJson.checks.map((check: any) => [check.name, check.status])).toEqual([["mcp_config", "fail"], ["mcp", "warn"]]);
    expect(mixedJson.checks[0].detail).toContain(".mcp.json server 'bad1' was skipped");
    expect(mixedJson.checks[1]).toMatchObject({ detail: "2 MCP servers were not checked: HOME is not set to an absolute path", fix: "set HOME, then run fx doctor mcp again" });
  }, TIMEOUT);

  test("--fix and --deep check sessions alone, unless other areas are named", async () => {
    const r = makeRoot();
    const environment = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });
    for (const flag of ["--fix", "--deep"]) {
      expect(JSON.parse((await doctor(r, environment, [flag, "--json"])).stdout).areas).toEqual(["sessions"]);
      expect(JSON.parse((await doctor(r, environment, [flag, "git", "--json"])).stdout).areas).toEqual(["sessions", "git"]);
    }
  }, TIMEOUT);

  test("an unknown area exits 2, names the word, suggests the closest area, and checks nothing", async () => {
    const s = markedSetup();
    const typo = await doctor(s.r, s.environment, ["mpc", "sessions"]);
    expect(typo.code).toBe(2);
    expect(typo.stdout).toBe("");
    expect(typo.stderr).toStartWith("fx doctor: unknown area mpc (did you mean mcp?)\n\n");
    const json = await doctor(s.r, s.environment, ["--all", "nothing-like-it", "--json"]);
    expect(json.code).toBe(2);
    expect(json.stderr).toBe("");
    expect(JSON.parse(json.stdout)).toMatchObject({ kind: "doctor", code: "DoctorAreaUnknown", error: "unknown area nothing-like-it" });
    expect([s.requests(), s.serverStarted(), s.ghRan()]).toEqual([0, false, false]);
  }, TIMEOUT);
});

describe("fx doctor exit code and output", () => {
  test("warnings alone exit 0", async () => {
    const r = makeRoot();
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["--all"]);
    expect(result.stdout).not.toMatch(/^  ✗ /m);
    expect(result.stdout).toMatch(/^  ! /m);
    expect(result.code).toBe(0);
  }, TIMEOUT);

  test("--json carries the version, each fix, and the same exit code", async () => {
    const r = makeRoot();
    const result = await doctor(r, env(r, { ...acceptingGateway() }), ["--all", "--json"]);
    const json = JSON.parse(result.stdout);
    expect(typeof json.version).toBe("string");
    const auth = json.checks.find((check: any) => check.name === "auth");
    expect(auth.status).toBe("fail");
    expect(auth.fix).toContain("fx login");
    expect(json.fail_count).toBeGreaterThan(0);
    expect(result.code).toBe(1);
    // Each check names its area.
    const areas = ["install", "config", "auth", "mcp", "sessions", "git", "skills", "themes"];
    for (const check of json.checks) expect(areas).toContain(check.area);
    expect(auth.area).toBe("auth");
    expect(json.checks.find((check: any) => check.name === "install").area).toBe("install");
    expect(json.checks.find((check: any) => check.name === "sessions").area).toBe("sessions");
  }, TIMEOUT);

  test("the text report shows what doctor ran with, each check under its group, and the totals, with no color in a pipe", async () => {
    const r = makeRoot();
    gitRepo(r);
    writeScript(join(r.bin, "gh"), "exit 4");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["--all"]);
    const out = result.stdout;
    expect(out).toMatch(/^fx doctor  fx \S+\n\n/);
    expect(out).toContain(`  Workspace    ${realpathSync(r.workspace)}\n`);
    expect(out).toContain(`  Model        ${MODEL}\n`);
    expect(out).toContain("  Auth         AI_GATEWAY_API_KEY\n");
    expect(out).toMatch(/^  Permissions  \S+$/m);
    expect(out).toMatch(/^  Step limit   \S+$/m);
    // Groups come in a fixed order, each under its own heading.
    const headings = out.split("\n").filter((line) => /^[A-Z]/.test(line));
    expect(headings).toEqual(HEADINGS);
    const git = out.slice(out.indexOf("\nGit\n"));
    expect(git).toContain(`  ! gh         gh is not signed in for this repository\n${FIX}gh auth login\n`);
    expect(out).toMatch(/\n\n\d+ ok \u00b7 \d+ warnings? \u00b7 0 failures\n$/);
    expect(out).not.toContain("[doctor]");
    expect(out).not.toContain("\x1b");
    expect(result.code).toBe(0);
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("doctor terminal report starts with one build banner above fx doctor", async () => {
    const r = makeRoot();
    const cmd = `/bin/sh -c ${JSON.stringify(`${JSON.stringify(FX_BIN)} doctor --all; echo DOCTOR-ENDED`)}`;
    const session = await TmuxSession.create({ cmd, cwd: r.workspace, env: env(r, acceptingGateway()), remainOnExit: true, width: 100 });
    try {
      await session.waitForText("DOCTOR-ENDED", 15_000);
      const screen = await session.captureFullScrollback();
      const lines = screen.split("\n").map((line) => line.trimEnd()).filter(Boolean);
      expect(lines[0]).toMatch(/^𝒇x v\S+(?: \[dev\])?$/);
      expect(lines.filter((line) => line.startsWith("𝒇x v"))).toEqual([lines[0]]);
      expect(lines[1]).toBe("fx doctor");
    } finally {
      await session.kill();
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("on a narrow terminal, a long line wraps under its own column and the groups stay whole", async () => {
    const r = makeRoot();
    // Another fx on PATH gives a long install warning and fix.
    writeScript(join(r.bin, "fx"), "exit 0");
    const cmd = `/bin/sh -c ${JSON.stringify(`${JSON.stringify(FX_BIN)} doctor --all; echo DOCTOR-ENDED`)}`;
    const session = await TmuxSession.create({ cmd, cwd: r.workspace, env: env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), remainOnExit: true, width: 60 });
    try {
      await session.waitForText("DOCTOR-ENDED", 15_000);
      const screen = await session.captureFullScrollback();
      const report = screen.slice(screen.indexOf("fx doctor"), screen.indexOf("DOCTOR-ENDED")).trimEnd().split("\n").map((line) => line.trimEnd());
      // Every line is a heading, a blank line, an indented line, or the
      // totals; none goes on at the left edge.
      const loose = report.filter((line) => line !== "" && !/^ {2}/.test(line) && !HEADINGS.includes(line) && !/^(fx doctor|\d+ ok )/.test(line));
      expect(loose).toEqual([]);
      const warning = report.findIndex((line) => line.startsWith("  ! install    another fx at"));
      expect(warning).toBeGreaterThan(-1);
      expect(report[warning + 1]).toMatch(/^ {15}\S/);
      expect(report.some((line) => line.startsWith(`${FIX}remove the copy`))).toBe(true);
      expect(report.some((line) => /^ {20}\S/.test(line))).toBe(true);
    } finally {
      await session.kill();
    }
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("a header value draws no line for a mark that the wrap leaves alone", async () => {
    const r = makeRoot();
    // The folder's name puts a mark between two spaces right where the
    // Workspace value wraps: the value's column starts at 15, and the pane is
    // as wide as the path up to the mark.
    const before = join(r.workspace, "a");
    const after = "b".repeat(before.length);
    const folder = `${before} \u0301 ${after}`;
    mkdirSync(folder);
    const cmd = `/bin/sh -c ${JSON.stringify(`${JSON.stringify(FX_BIN)} doctor config; echo DOCTOR-ENDED`)}`;
    const session = await TmuxSession.create({ cmd, cwd: folder, env: env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), remainOnExit: true, width: 15 + before.length });
    try {
      await session.waitForText("DOCTOR-ENDED", 15_000);
      const screen = await session.captureFullScrollback();
      const lines = screen.split("\n").map((line) => line.trimEnd());
      const workspace = lines.findIndex((line) => line.startsWith("  Workspace    "));
      expect(lines[workspace], screen).toBe(`  Workspace    ${before}`);
      expect(lines[workspace + 1], screen).toBe(`${" ".repeat(15)}${after}`);
    } finally {
      await session.kill();
    }
  }, TIMEOUT);

  // Needs Linux's procfs, where the kernel names a running binary whose file an update replaced.
  test.skipIf(!existsSync("/proc/self/exe"))("an fx that an update replaced on disk is named where it is installed, not as another fx on PATH", () => {
    const r = makeRoot();
    const installed = join(r.bin, "fx");
    copyFileSync(FX_BIN, installed);
    chmodSync(installed, 0o755);
    const staged = join(r.bin, "fx.new");
    copyFileSync(FX_BIN, staged);
    chmodSync(staged, 0o755);
    // The shell holds the installed fx open, renames the new fx over it as an
    // update does (`upgrade_helpers.replaceBinary`), and runs the old one
    // through the open file, which the kernel then names "<path> (deleted)":
    // as when a long fx session runs its own `$FX_BIN doctor` after an update.
    // PATH holds only the test's bin folder, so mv is named in full.
    const run = spawnSync("/bin/sh", ["-c", 'exec 3< "$1"; /bin/mv "$2" "$1"; exec /proc/self/fd/3 doctor install --json', "sh", installed, staged], {
      cwd: r.workspace,
      env: env(r),
      timeout: 30_000,
    });
    expect(run.status, run.stderr.toString()).toBe(0);
    const json = JSON.parse(run.stdout.toString());
    const install = json.checks.filter((check: any) => check.name === "install");
    expect(install.map((check: any) => check.status)).toEqual(["ok"]);
    expect(install[0].detail).toContain(` at ${installed} (`);
    expect(run.stdout.toString()).not.toContain("(deleted)");
  }, TIMEOUT);

  test.skipIf(!existsSync("/proc/self/exe"))("an fx whose own file name ends in \" (deleted)\" is named by that whole name", () => {
    const r = makeRoot();
    // No update replaced this one: the name is the file's own.
    const binary = join(r.bin, "fx (deleted)");
    copyFileSync(FX_BIN, binary);
    chmodSync(binary, 0o755);
    const run = spawnSync("/bin/sh", ["-c", 'exec "$1" doctor install --json', "sh", binary], { cwd: r.workspace, env: env(r), timeout: 30_000 });
    expect(run.status, run.stderr.toString()).toBe(0);
    const install = JSON.parse(run.stdout.toString()).checks.filter((check: any) => check.name === "install");
    expect(install.map((check: any) => check.status)).toEqual(["ok"]);
    expect(install[0].detail).toContain(` at ${binary} (`);
  }, TIMEOUT);

  test.skipIf(!existsSync("/proc/self/exe"))("a named pipe where the kernel names the replaced fx does not hold up doctor", () => {
    const r = makeRoot();
    const installed = join(r.bin, "fx");
    copyFileSync(FX_BIN, installed);
    chmodSync(installed, 0o755);
    const staged = join(r.bin, "fx.new");
    copyFileSync(FX_BIN, staged);
    chmodSync(staged, 0o755);
    // A pipe that no one writes: fx looks at what is there, and never opens it.
    expect(spawnSync("mkfifo", [`${installed} (deleted)`]).status).toBe(0);
    // A doctor that waits on the pipe is stopped, and fails the test.
    const run = spawnSync("/bin/sh", ["-c", 'exec 3< "$1"; /bin/mv "$2" "$1"; exec /proc/self/fd/3 doctor install --json', "sh", installed, staged], {
      cwd: r.workspace,
      env: env(r),
      timeout: 10_000,
      killSignal: "SIGKILL",
    });
    expect(run.signal, "doctor waited on the pipe").toBeNull();
    expect(run.status, run.stderr.toString()).toBe(0);
    const install = JSON.parse(run.stdout.toString()).checks.filter((check: any) => check.name === "install");
    expect(install.map((check: any) => check.status)).toEqual(["ok"]);
    expect(install[0].detail).toContain(` at ${installed} (`);
  }, TIMEOUT);

  const setpriv = setprivThatDropsReads();
  test.skipIf(setpriv === null)("an fx that its user may run but not read, whose own file name ends in \" (deleted)\", is named by that whole name", () => {
    const r = makeRoot();
    const binary = join(r.bin, "fx (deleted)");
    copyFileSync(FX_BIN, binary);
    chmodSync(binary, 0o111);
    const run = spawnSync("/bin/sh", ["-c", `exec "$1" ${DROP_CAPABILITIES} "$2" doctor install --json`, "sh", setpriv!, binary], {
      cwd: r.workspace,
      env: env(r),
      timeout: 30_000,
    });
    expect(run.status, run.stderr.toString()).toBe(0);
    const install = JSON.parse(run.stdout.toString()).checks.filter((check: any) => check.name === "install");
    expect(install.map((check: any) => check.status)).toEqual(["ok"]);
    expect(install[0].detail).toContain(` at ${binary} (`);
  }, TIMEOUT);

  test("--help names every area, --all, --fix, and --deep, and a bad flag still exits 2, named as the flag that is wrong", async () => {
    const r = makeRoot();
    const help = await doctor(r, env(r), ["--help"]);
    expect(help.stdout).toContain("fx doctor <area...|--all> [--json] [--fix] [--deep]");
    for (const area of AREAS) expect(help.stdout).toMatch(new RegExp(`^  ${area} +[A-Z]`, "m"));
    expect(help.stdout).toContain("--all");
    expect(help.stdout).toContain("--fix");
    expect(help.stdout).toContain("--deep");
    const bad = await doctor(r, env(r), ["--nope"]);
    expect(bad.code).toBe(2);
    const afterFix = await doctor(r, env(r), ["--fix", "--bogus"]);
    expect(afterFix.code).toBe(2);
    expect(afterFix.stderr).toContain("fx doctor: unknown flag --bogus");
    expect(afterFix.stderr).not.toContain("unknown flag --fix");
    const json = await doctor(r, env(r), ["--json", "--fix", "--bogus"]);
    expect(json.code).toBe(2);
    expect(JSON.parse(json.stdout).error).toBe("unknown flag --bogus");
  }, TIMEOUT);
});

describe("fx doctor local checks", () => {
  test("a rule or a profile written with a name fx no longer uses, or naming no tool, is a warning with what to write", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({
      permission: { capability_search: "deny", read_fil: "deny", read_file: "allow", mcp_select_tool: { a: "deny" } },
    }));
    // Two servers whose tools' names can start the same way, so the advice for `a` names `a_b` too.
    const server = { type: "local", command: ["true"], enabled: true };
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { a: server, a_b: server } }));
    mkdirSync(join(r.home, ".fx", "agents", "worker"), { recursive: true });
    writeFileSync(join(r.home, ".fx", "agents", "worker", "profile.json"), JSON.stringify({ description: "Works", tools: ["read_file", "toolbox", "toolbx", "mcp_select_tool", "!capability_search", "exa_search"] }));
    const { stdout, code } = await doctor(r, env(r), ["config"]);
    expect(code).toBe(0);
    const warnings = stdout.split("\n").filter((line) => /^  ! /.test(line)).map((line) => line.replace(/^  ! (\S+) +/, "$1: "));
    expect(warnings).toEqual([
      "config: The rule deny capability_search still stops the agent from searching skills and tools. fx no longer uses the name capability_search, but the rule keeps working, since no newer rule stops a search. To keep one MCP tool out of search, deny it by its name, such as mcp_files_*.",
      "config: fx has no tool named read_fil, so the rule deny read_fil matches none of fx's tools. Did you mean read_file?",
      "config: The rule deny mcp_select_tool for a still stops the agent from opening server a, but fx no longer uses the name mcp_select_tool. To keep server a's tools from the agent, write deny mcp_a_*: that hides them from search and refuses to run them. Or set enabled to false for a in mcp.json. deny mcp_a_* may also match tools of server a_b.",
      "profiles: Profile worker lists toolbx, which is not a tool fx has, so fx ignores it. Did you mean toolbox?",
      "profiles: Profile worker lists mcp_select_tool, a name fx no longer uses; fx reads it as before. Write toolbox to let the agent search skills and tools, open them, and run them, and !skill to keep it from reading skills.",
      "profiles: Profile worker lists !capability_search, a name fx no longer uses; fx reads it as before, so the agent still can't search skills and tools. No other entry keeps only searches from the agent. To keep MCP tools out of search, leave their servers out of mcp_servers. To keep the agent from searching and opening skills and tools, write !toolbox: that also keeps the main agent from running tools that way, but a subagent can still run the MCP tools of the servers its profile allows.",
      "profiles: Profile worker lists exa_search, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write web_search instead.",
    ]);
  });

  describe("[dev-experiment:hooks]", () => {
    test("a hook written with a name fx no longer uses is a warning with what to write", async () => {
      const r = makeRoot();
      writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({
        experimental: { hooks: true },
      }));
      writeFileSync(join(r.home, ".fx", "hooks.json"), JSON.stringify({ hooks: { PreToolUse: [{ matcher: "mcp_select_tool|shell", hooks: [{ type: "command", command: "true" }] }] } }));
      const { stdout, code } = await doctor(r, env(r), ["config"]);
      expect(code).toBe(0);
      const warnings = stdout.split("\n").filter((line) => /^  ! /.test(line)).map((line) => line.replace(/^  ! (\S+) +/, "$1: "));
      expect(warnings).toEqual([
        expect.stringMatching(/^hooks: .*hooks\.json: Hook \S+ matches mcp_select_tool, which is never a tool's name, so that name never makes it run\. Match toolbox, which hooks match for every search and open\.$/),
      ]);
    });
  });

  // A profile reads whole tool names and * on its own, and never decides MCP tools, so it ignores patterns, !*, and
  // mcp_ names. Each gets a warning, and advice for an entry written with ! keeps the !.
  test("a profile entry fx ignores, a left-out provider or unknown name, and an empty mcp_select_tool pattern each warn truly", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ permission: { mcp_select_tool: { "": "deny" } } }));
    mkdirSync(join(r.home, ".fx", "agents", "wilds"), { recursive: true });
    writeFileSync(join(r.home, ".fx", "agents", "wilds", "profile.json"), JSON.stringify({
      description: "Wild entries",
      tools: ["*", "!exa_search", "!toolbx", "!*", "read_*", "!shell*", "mcp_linear_list", "!mcp_linear_delete"],
    }));
    const { stdout, code } = await doctor(r, env(r), ["config"]);
    expect(code).toBe(0);
    const warnings = stdout.split("\n").filter((line) => /^  ! /.test(line)).map((line) => line.replace(/^  ! (\S+) +/, "$1: "));
    expect(warnings).toEqual([
      "config: The rule deny mcp_select_tool with an empty pattern does nothing: it matches no server or tool. Remove the rule.",
      "profiles: Profile wilds lists !exa_search, a name a provider gives web search, which a profile names web_search, so fx ignores it. Write !web_search instead.",
      "profiles: Profile wilds lists !toolbx, which is not a tool fx has, so fx ignores it. Did you mean !toolbox?",
      "profiles: Profile wilds lists !*, which leaves out nothing, so fx ignores it: a profile reads * only on its own, to keep every tool. To give the agent none of fx's own tools, write tools as an empty list.",
      "profiles: Profile wilds lists read_*, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it. List each tool by its name, such as read_file.",
      "profiles: Profile wilds lists !shell*, but a profile takes no patterns, only whole tool names and * on its own, so fx ignores it and leaves no tool out. Write ! and each tool's name, such as !shell.",
      "profiles: Profile wilds lists mcp_linear_list, but a profile's tools never decide MCP tools, so fx ignores it. MCP tools follow mcp_servers: list a server there to let the agent use its tools.",
      "profiles: Profile wilds lists !mcp_linear_delete, but a profile's tools never decide MCP tools, so fx ignores it and leaves no MCP tool out. To keep a server's tools from the agent, leave the server out of mcp_servers.",
    ]);
  });

  test("a malformed settings file fails with its path, and a refused env value fails with its rule", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), "{not json");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_PERMISSION_MODE: "garbage", FX_MAX_AGENT_STEPS: "abc" }), ["config"]);
    expect(result.stdout).toMatch(/^  ✗ config +.*settings\.json/m);
    expect(result.stdout).not.toMatch(/no config files found/);
    expect(result.stdout).toMatch(/^  ✗ env +FX_PERMISSION_MODE accepts ask, auto, or full-access/m);
    expect(result.stdout).not.toContain("FX_PERMISSION_MODE=garbage");
    expect(result.stdout).toMatch(/^  ✗ env +FX_MAX_AGENT_STEPS accepts a whole number, or 0 for no limit/m);
    expect(result.stdout).not.toContain("FX_MAX_AGENT_STEPS=abc");
    expect(result.code).toBe(1);
  }, TIMEOUT);

  // fx refuses to start with such a value, so the check fails and names the
  // variable; the settings file it does not come from stays in use.
  test("a refused FX_ULTRAFAST or FX_PERMISSION_MODE fails an env check and leaves settings.json in use", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "full-access", yolo_acknowledged: true }));
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_ULTRAFAST: "maybe", FX_PERMISSION_MODE: "ful-access" }), ["config"]);
    expect(result.stdout).toMatch(/^  ✗ env +FX_ULTRAFAST accepts 1, true, on, yes, 0, false, off, or no/m);
    expect(result.stdout).toMatch(/^  ✗ env +FX_PERMISSION_MODE accepts ask, auto, or full-access/m);
    expect(result.stdout).toContain("fix or unset FX_ULTRAFAST, then run fx doctor config again");
    expect(result.stdout).toContain("fix or unset FX_PERMISSION_MODE, then run fx doctor config again");
    expect(result.stdout).not.toContain("is ignored");
    expect(result.stdout).toMatch(/^  ✓ config +/m);
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("git is found from a repository subfolder and missing outside one", async () => {
    const r = makeRoot();
    expect(spawnSync("/usr/bin/git", ["init", "-q", r.workspace]).status).toBe(0);
    const sub = join(r.workspace, "src", "deep");
    mkdirSync(sub, { recursive: true });
    const inside = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["git"], sub);
    expect(inside.stdout).toMatch(/^  ✓ git +/m);

    const outside = makeRoot();
    const away = await doctor(outside, env(outside, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["git"]);
    expect(away.stdout).toMatch(/^  ! git +/m);
  }, TIMEOUT);

  test("gh repo view's exit code says whether gh can use the repository, and gh runs only inside one", async () => {
    const outside = makeRoot();
    const away = await doctor(outside, env(outside, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["git"]);
    expect(away.stdout).not.toMatch(/^  [✓!✗] gh +/m);

    const missing = makeRoot();
    gitRepo(missing);
    const none = await doctor(missing, env(missing, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["git"]);
    expect(none.stdout).toContain("  ! gh         GitHub CLI not found on PATH; fx pr --create and fx issue --create need it\n               fix: install gh from https://cli.github.com\n");

    // gh's own exit codes (gh help exit-codes): 4 when the command needs a sign-in.
    const cases: Array<[number, string]> = [
      [0, "  ✓ gh         gh can use this repository\n"],
      [4, "  ! gh         gh is not signed in for this repository\n               fix: gh auth login\n"],
      [1, "  ! gh         gh could not use this repository\n               fix: run gh repo view to see why\n"],
    ];
    for (const [code, line] of cases) {
      const r = makeRoot();
      gitRepo(r);
      writeScript(join(r.bin, "gh"), `exit ${code}`);
      const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["git"]);
      expect(result.stdout).toContain(line);
      expect(result.code).toBe(0);
    }

    // gh's own child holds nothing doctor waits for, and dies with it.
    const hanging = makeRoot();
    gitRepo(hanging);
    const marker = "sleep 57.6543";
    writeScript(join(hanging.bin, "gh"), `/bin/${marker}\nexit 0`);
    const hungTrace = join(hanging.root, "trace.log");
    const hung = await doctor(hanging, env(hanging, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "1000", FX_TRACE_LOG: hungTrace, FX_TRACE_SCOPES: "doctor" }), ["git"]);
    const ended = Date.now();
    // Doctor's own time, from its first trace line to its exit, stays near
    // its 1 s limit. The startup before that line varies with the machine's
    // load, so only the whole run's loose bound includes it.
    const firstLine = Number(readFileSync(hungTrace, "utf8").split(" ", 1)[0]);
    expect(ended - firstLine).toBeLessThan(2_000);
    expect(hung.ms).toBeLessThan(10_000);
    expect(hung.stdout).toContain("  ! gh         gh repo view did not answer in 1 s\n               fix: run gh repo view to see why\n");
    expect(running(marker)).toBe("");
  }, TIMEOUT);

  test("gh resolves the repository itself, gets the person's GH_HOST with prompts and update checks off, and nothing it prints reaches doctor's output", async () => {
    const secret = "SECRET-TOKEN-1677";
    for (const url of [`https://user:${secret}@github.com/org/repo.git`, `https://user:${secret}@[::1]:8443/org/repo.git`]) {
      const r = makeRoot();
      gitRepo(r, url);
      const log = join(r.root, "gh.log");
      // Like gh, it prints the remote it read, here with its token, on both
      // streams.
      writeScript(join(r.bin, "gh"), [
        `{ echo "args=$*"; echo "cwd=$(/bin/pwd -P)"; echo "prompt=$GH_PROMPT_DISABLED"; echo "notifier=$GH_NO_UPDATE_NOTIFIER"; echo "host=$GH_HOST"; } > '${log}'`,
        `echo '{"url":"${url}"}'`,
        `echo "could not resolve ${url}" >&2`,
        "exit 1",
      ].join("\n"));
      const trace = join(r.root, "trace.log");
      const e = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", GH_HOST: "ghe.example.com", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "doctor" });
      const text = await doctor(r, e, ["git"]);
      expect(text.stdout).toContain("  ! gh         gh could not use this repository\n");
      const json = await doctor(r, e, ["git", "--json"]);
      for (const out of [text.stdout, text.stderr, json.stdout, json.stderr, readFileSync(trace, "utf8")]) expect(out).not.toContain(secret);
      const workspace = realpathSync(r.workspace);
      expect(readFileSync(log, "utf8")).toBe(`args=repo view --json url\ncwd=${workspace}\nprompt=1\nnotifier=1\nhost=ghe.example.com\n`);
    }
  }, TIMEOUT);

  test("a signal that ends doctor also ends the checks it started", async () => {
    const markers = { SIGINT: "sleep 56.1234", SIGTERM: "sleep 56.4321", SIGHUP: "sleep 56.5555" } as const;
    for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
      const r = makeRoot();
      gitRepo(r);
      const marker = markers[signal];
      writeScript(join(r.bin, "gh"), `/bin/${marker}\nexit 0`);
      const proc = bunSpawnFx(["doctor", "git"], { env: env(r, { FX_TEST_DOCTOR_DEADLINE_MS: "20000" }), cwd: r.workspace, stdout: "ignore", stderr: "ignore" });
      const started = performance.now();
      while (running(marker) === "" && performance.now() - started < 10_000) await Bun.sleep(50);
      expect(running(marker)).not.toBe("");
      proc.kill(signal);
      await proc.exited;
      expect(proc.signalCode).toBe(signal);
      const stopped = performance.now();
      while (running(marker) !== "" && performance.now() - stopped < 2_000) await Bun.sleep(50);
      expect(running(marker)).toBe("");
    }
  }, TIMEOUT);

  test("install shows the version and warns about another fx on PATH", async () => {
    const r = makeRoot();
    writeScript(join(r.bin, "fx"), "exit 0");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["install"]);
    expect(result.stdout).toMatch(/^  ✓ install +fx \S+ at /m);
    expect(result.stdout).toMatch(new RegExp(`${rowStart("warn", "install")}.*${r.bin.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}/fx`, "m"));
  }, TIMEOUT);

  test("a skill file that does not load shows with its path", async () => {
    const r = makeRoot();
    const skill = join(r.workspace, ".agents", "skills", "broken");
    mkdirSync(skill, { recursive: true });
    writeFileSync(join(skill, "SKILL.md"), "---\nname: not a safe name/../x\n---\nbody\n");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["skills"]);
    expect(result.stdout).toMatch(/^  ! skills +.*broken/m);
  }, TIMEOUT);

  test("a linked skill folder in the fx skills folder is named with why it was skipped, and its fix clears it", async () => {
    const r = makeRoot();
    const source = join(r.home, "src", "orc-worker");
    mkdirSync(source, { recursive: true });
    writeFileSync(join(source, "SKILL.md"), "---\nname: orc-worker\ndescription: linked\n---\nbody\n");
    const managedLink = join(r.home, ".fx", "skills", "orc-worker");
    mkdirSync(join(r.home, ".fx", "skills"), { recursive: true });
    symlinkSync(source, managedLink, "dir");
    const environment = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });

    const text = await doctor(r, environment, ["skills"]);
    expect(text.stdout).toContain(`${managedLink} was skipped: it is a link, and fx follows no links in this folder`);
    expect(text.stdout).toContain(`${FIX}move the skill folder here, or link it from ~/.agents/skills instead`);

    const json = JSON.parse((await doctor(r, environment, ["skills", "--json"])).stdout);
    expect(json.checks).toContainEqual(expect.objectContaining({
      status: "warn",
      detail: `${managedLink} was skipped: it is a link, and fx follows no links in this folder`,
      fix: "move the skill folder here, or link it from ~/.agents/skills instead",
    }));

    rmSync(managedLink);
    mkdirSync(join(r.home, ".agents", "skills"), { recursive: true });
    symlinkSync(source, join(r.home, ".agents", "skills", "orc-worker"), "dir");
    const fixed = await doctor(r, environment, ["skills"]);
    expect(fixed.stdout).toMatch(/^  ✓ skills +every skill file loads$/m);
  }, TIMEOUT);
});

describe("fx doctor MCP", () => {
  test("each server gets its own line, a hanging one fails in time, and an unapproved one never starts", async () => {
    const r = makeRoot();
    const hang = serveUntilTestEnds(() => new Promise<Response>(() => {}));
    const marker = join(r.root, "project-server-started");
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        ready1: { command: [process.execPath, MODERN_FIXTURE] },
        hang1: { type: "http", url: `http://127.0.0.1:${hang.port}/mcp`, startup_timeout_ms: 60_000 },
      },
    }));
    writeFileSync(join(r.workspace, ".mcp.json"), JSON.stringify({
      mcpServers: { project: { command: "/bin/sh", args: ["-c", `: > '${marker}'; /bin/sleep 30`] } },
    }));
    const trace = join(r.root, "trace.log");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "3000", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "doctor" }), ["mcp"]);
    expect(result.ms).toBeLessThan(6_000);
    // Doctor itself starts a check only for an approved server.
    const started = readFileSync(trace, "utf8");
    expect(started).toContain("starting check ready1");
    expect(started).not.toContain("starting check project");
    expect(result.stdout).toMatch(/^  ✓ mcp +ready1\b/m);
    expect(result.stdout).toMatch(/^  ✗ mcp +hang1 did not answer in \d+\.\d s, when doctor's 3 s limit ended$/m);
    expect(result.stdout).toMatch(/^  ! mcp +project .*approv/m);
    await Bun.sleep(300);
    expect(existsSync(marker)).toBe(false);
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("each server's row in the report says what doctor found for it", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        ready1: { command: [process.execPath, MODERN_FIXTURE] },
        broken: { command: ["/bin/sh", "-c", "exit 0"] },
      },
    }));
    writeFileSync(join(r.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { project: { command: "/bin/sh", args: ["-c", "exit 0"] } } }));
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "3000" }), ["mcp", "--json"]);
    const report = JSON.parse(result.stdout);
    expect(report.mcp.connection_check).toBe("checked");
    const row = (name: string) => report.mcp.servers.find((s: any) => s.name === name);
    expect([row("ready1").connection, row("ready1").authentication]).toEqual(["ready", "ok"]);
    expect([row("broken").connection, row("broken").authentication]).toEqual(["failed", "not_checked"]);
    // An unapproved server gets no child, so doctor did not check it.
    expect([row("project").connection, row("project").authentication]).toEqual(["not_checked", "not_checked"]);
    expect(report.checks.find((c: any) => c.name === "mcp" && c.detail.startsWith("ready1")).status).toBe("ok");
    expect(report.checks.find((c: any) => c.name === "mcp" && c.detail.startsWith("broken")).status).toBe("fail");
  }, TIMEOUT);

  test("a server whose name starts with a dash is not checked, and says why and how to fix it", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: {
        "--help": { command: [process.execPath, MODERN_FIXTURE] },
        "-x": { command: [process.execPath, MODERN_FIXTURE] },
        "-s": { type: "sse", url: "https://mcp.invalid.example/rpc" },
        "-h": { type: "http", url: "https://mcp.invalid.example/mcp", bearer_token_env: "NOPE_TOKEN_1677" },
        normal: { command: [process.execPath, MODERN_FIXTURE] },
      },
    }));
    // A project server waits for approval, which `fx mcp approve -w` cannot give.
    writeFileSync(join(r.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { "-w": { command: "/bin/sh", args: ["-c", "exit 0"] } } }));
    const trace = join(r.root, "trace.log");
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "3000", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "doctor" }), ["mcp"]);
    for (const name of ["--help", "-x"]) {
      expect(result.stdout).toContain(`  ! mcp        ${name} was not checked: fx mcp show reads a name that starts with "-" as an option\n               fix: rename the server in ~/.fx/mcp.json so its name does not start with "-"\n`);
      expect(readFileSync(trace, "utf8")).not.toContain(`starting check ${name}`);
    }
    expect(result.stdout).toContain('  ! mcp        -s uses a transport fx does not support\n               fix: rename the server in ~/.fx/mcp.json so its name does not start with "-"\n');
    // Also in a state whose fix would otherwise name the variable to set.
    expect(result.stdout).toContain('  ✗ mcp        -h needs NOPE_TOKEN_1677\n               fix: rename the server in ~/.fx/mcp.json so its name does not start with "-"\n');
    expect(result.stdout).toContain('  ! mcp        -w is waiting for approval\n               fix: rename the server in .mcp.json so its name does not start with "-"\n');
    expect(result.stdout).not.toMatch(/fix: fx mcp \w+ -/);
    expect(result.stdout).toMatch(/^  ✓ mcp +normal ready · 1 tool$/m);
    expect(result.code).toBe(1);
  }, TIMEOUT);

  test("a fix line passes a server name from .mcp.json to a shell as one word, and runs as written", async () => {
    const r = makeRoot();
    const marker = join(r.root, "pwned");
    const names = [`x; touch '${marker}' #`, `$(touch '${marker}2')`, "it's `id`", "two words"];
    writeFileSync(join(r.workspace, ".mcp.json"), JSON.stringify({
      mcpServers: Object.fromEntries(names.map((name) => [name, { command: "/bin/sh", args: ["-c", "exit 0"] }])),
    }));
    const result = await doctor(r, env(r), ["mcp"]);
    const fixes = result.stdout.split("\n").filter((line) => line.startsWith(`${FIX}fx mcp approve `)).map((line) => line.slice(FIX.length));
    expect(fixes).toHaveLength(names.length);
    // A stand-in fx records the words a shell hands it.
    const fake = join(r.root, "fake-bin");
    mkdirSync(fake);
    const argsLog = join(r.root, "args.log");
    writeScript(join(fake, "fx"), `for a in "$@"; do printf '[%s]' "$a"; done >> '${argsLog}'; echo >> '${argsLog}'`);
    for (const fix of fixes) expect(spawnSync("/bin/sh", ["-c", fix], { env: { PATH: `${fake}:/usr/bin:/bin` } }).status).toBe(0);
    expect(existsSync(marker) || existsSync(`${marker}2`)).toBe(false);
    const got = readFileSync(argsLog, "utf8").trim().split("\n").sort();
    expect(got).toEqual(names.map((name) => `[mcp][approve][${name}]`).sort());

    // The real fx approves each one from the same line.
    const real = join(r.root, "real-bin");
    mkdirSync(real);
    symlinkSync(FX_BIN, join(real, "fx"));
    for (const fix of fixes) {
      expect(spawnSync("/bin/sh", ["-c", fix], { cwd: r.workspace, env: env(r, { PATH: `${real}:/usr/bin:/bin` }) }).status).toBe(0);
    }
    expect(existsSync(marker) || existsSync(`${marker}2`)).toBe(false);
    const after = await doctor(r, env(r), ["mcp"]);
    expect(after.stdout).not.toContain("is waiting for approval");
  }, TIMEOUT);

  test("SIGINT or SIGTERM while doctor starts its checks leaves no check and no server running", async () => {
    const r = makeRoot();
    // Names and a server line unique to this run, so no other fx on the
    // machine matches them.
    const run = `${process.pid}${Date.now() % 100_000}`;
    const check = `mcp show sig${run}_`;
    const server = `sleep 55.${run}`;
    const mcp: Record<string, unknown> = {};
    // Servers that ignore SIGTERM, so only doctor's kill of each check with
    // everything it started ends them at once.
    for (let i = 0; i < 50; i++) mcp[`sig${run}_${i}`] = { command: ["/bin/sh", "-c", `trap '' TERM; exec /bin/${server}`] };
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
    cleanups.push(() => {
      spawnSync("/usr/bin/pkill", ["-KILL", "-f", server]);
      spawnSync("/usr/bin/pkill", ["-KILL", "-f", check]);
    });
    for (const signal of ["SIGINT", "SIGTERM"] as const) {
      for (const delay of [0, 10, 40]) {
        const proc = bunSpawnFx(["doctor", "mcp"], { env: env(r, { FX_TEST_DOCTOR_DEADLINE_MS: "30000" }), cwd: r.workspace, stdout: "ignore", stderr: "ignore" });
        const started = performance.now();
        while (running(check) === "" && performance.now() - started < 10_000) await Bun.sleep(1);
        if (delay > 0) await Bun.sleep(delay);
        proc.kill(signal);
        await proc.exited;
        expect(proc.signalCode).toBe(signal);
        expect(running(check)).toBe("");
        await Bun.sleep(3_000);
        expect(running(server)).toBe("");
      }
    }
  }, 120_000);

  test.skipIf(!tmuxAvailable())("on a terminal, doctor says on stderr which checks it waits for, erases that before its report, and says nothing with --json", async () => {
    const r = makeRoot();
    const hang = serveUntilTestEnds(() => new Promise<Response>(() => {}));
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { slow: { type: "http", url: `http://127.0.0.1:${hang.port}/mcp` } } }));
    // At 30 columns the notice is longer than a row, so doctor cuts it to
    // one row, and erasing it leaves no fragment.
    for (const [args, width] of [["", 120], ["", 30], [" --json", 120]] as const) {
      // The word after doctor ends marks the end of its output, which a
      // narrow pane can wrap.
      const cmd = `/bin/sh -c ${JSON.stringify(`${JSON.stringify(FX_BIN)} doctor mcp${args}; echo DOCTOR-ENDED`)}`;
      const session = await TmuxSession.create({ cmd, cwd: r.workspace, env: env(r, { FX_TEST_DOCTOR_DEADLINE_MS: "2000" }), remainOnExit: true, width });
      try {
        // The slow server holds doctor for its whole 2 s limit.
        if (!args) await session.waitForText(width === 120 ? "checking 1 MCP server (up to 2 s)..." : "checking 1 MCP server (up to", 10_000);
        await session.waitForText("DOCTOR-ENDED", 15_000);
        const screen = await session.captureFullScrollback();
        expect(screen).not.toContain("checking ");
        expect(screen).not.toContain("checked ");
        expect(screen).not.toContain("(up to");
        if (!args) expect(screen).toContain("fx doctor");
      } finally {
        await session.kill();
      }
    }
  }, TIMEOUT);

  test("when piped, text mode writes plain upfront and per-completion progress on stderr while --json stays quiet", async () => {
    const s = markedSetup();
    const text = await doctor(s.r, s.environment, ["--all"]);
    expect(text.code).toBe(0);
    expect(text.stderr).not.toContain("\x1b");
    expect(text.stdout).not.toContain("checking ");
    expect(text.stdout).not.toContain("checked ");
    const lines = text.stderr.trim().split("\n");
    expect(lines[0]).toBe("checking AI Gateway, 1 MCP server, and gh (up to 5 s)...");
    const completions = lines.slice(1);
    expect(completions).toHaveLength(3);
    expect(completions.map((line, i) => line.endsWith(` (${i + 1}/3)`))).toEqual([true, true, true]);
    const labels = completions.map((line) => line.replace(/ \(\d+\/3\)$/, "")).sort();
    expect(labels).toEqual(["checked AI Gateway", "checked MCP server ready1", "checked gh"]);

    const json = await doctor(s.r, s.environment, ["--all", "--json"]);
    expect(json.code).toBe(0);
    expect(json.stderr).toBe("");
    expect(JSON.parse(json.stdout).kind).toBe("doctor");
  }, TIMEOUT);

  test.skipIf(!tmuxAvailable())("on a terminal, per-completion progress lines are erased before the report", async () => {
    const r = makeRoot();
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({
      mcp: { fast: { command: [process.execPath, MODERN_FIXTURE] } },
    }));
    const cmd = `/bin/sh -c ${JSON.stringify(`${JSON.stringify(FX_BIN)} doctor mcp; echo DOCTOR-ENDED`)}`;
    const session = await TmuxSession.create({ cmd, cwd: r.workspace, env: env(r), remainOnExit: true, width: 120 });
    try {
      await session.waitForText("DOCTOR-ENDED", 15_000);
      const screen = await session.captureFullScrollback();
      expect(screen).not.toContain("checking ");
      expect(screen).not.toContain("checked ");
      expect(screen).toContain("fast ready");
    } finally {
      await session.kill();
    }
  }, TIMEOUT);

  test("a project .mcp.json that skips servers fails with a fix, as ~/.fx/mcp.json does", async () => {
    const unreadable = makeRoot();
    writeFileSync(join(unreadable.workspace, ".mcp.json"), "{not json\n");
    const whole = await doctor(unreadable, env(unreadable, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(whole.stdout).toContain("  ✗ mcp_config .mcp.json was skipped: it isn't valid JSON, so fx loads none of its servers.\n               fix: fix .mcp.json, then run fx doctor mcp again\n");
    expect(whole.stdout).not.toContain("unknown");
    expect(whole.code).toBe(1);

    // A .mcp.json that is not a regular file is named as the file, not as a server.
    const folder = makeRoot();
    mkdirSync(join(folder.workspace, ".mcp.json"));
    const notFile = await doctor(folder, env(folder, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(notFile.stdout).toContain("  ✗ mcp_config .mcp.json was skipped: it is a directory, device, FIFO, socket, or link, not a plain file, so fx loads none of its servers.\n");

    // A link to a good file is refused as a link, not as too big or unreadable.
    const linked = makeRoot();
    writeFileSync(join(linked.root, "real.json"), JSON.stringify({ mcpServers: { real: { command: "/bin/true" } } }));
    symlinkSync(join(linked.root, "real.json"), join(linked.workspace, ".mcp.json"));
    const link = await doctor(linked, env(linked, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(link.stdout).toContain(".mcp.json was skipped: it is a directory, device, FIFO, socket, or link, not a plain file, so fx loads none of its servers.\n");

    // A file of exactly 1 MiB is read; one byte more is refused as too big.
    const mib = 1024 * 1024;
    const sized = (size: number) => {
      const head = `{"mcpServers":{"big":{"command":"/bin/true"}},"pad":"`;
      return head + "x".repeat(size - head.length - 2) + `"}`;
    };
    const atLimit = makeRoot();
    writeFileSync(join(atLimit.workspace, ".mcp.json"), sized(mib));
    const atLimitJson = JSON.parse((await doctor(atLimit, env(atLimit, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp", "--json"])).stdout);
    expect(atLimitJson.mcp.servers.map((server: any) => server.name)).toEqual(["big"]);
    expect(atLimitJson.checks.filter((check: any) => check.name === "mcp_config")).toEqual([]);
    const overLimit = makeRoot();
    writeFileSync(join(overLimit.workspace, ".mcp.json"), sized(mib + 1));
    const tooBig = await doctor(overLimit, env(overLimit, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(tooBig.stdout).toContain(".mcp.json was skipped: it is larger than 1 MiB, so fx loads none of its servers.\n");

    // A ~/.fx/mcp.json fx can't read stops every MCP server, so the
    // project's server is still listed, and doctor says it was not checked.
    const brokenProfile = makeRoot();
    writeFileSync(join(brokenProfile.home, ".fx", "mcp.json"), "{not json\n");
    writeFileSync(join(brokenProfile.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { proj1: { command: "/bin/true" } } }));
    const profileJson = JSON.parse((await doctor(brokenProfile, env(brokenProfile, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp", "--json"])).stdout);
    expect(profileJson.mcp.servers.map((server: any) => server.name)).toEqual(["proj1"]);
    expect(profileJson.checks.map((check: any) => [check.name, check.status])).toEqual([["mcp_config", "fail"], ["mcp", "warn"]]);
    expect(profileJson.checks[1]).toMatchObject({ detail: "1 MCP server was not checked: the MCP config could not be read", fix: "fix the MCP config, then run fx doctor mcp again" });

    const oneBad = makeRoot();
    writeFileSync(join(oneBad.workspace, ".mcp.json"), JSON.stringify({ mcpServers: { odd: { type: "weird", url: "x" }, docs: { command: "/bin/sh", args: ["-c", "exit 0"] } } }));
    const entry = await doctor(oneBad, env(oneBad, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(entry.stdout).toContain("  ✗ mcp_config .mcp.json server 'odd' was skipped: its \"type\" isn't valid.\n               fix: fix .mcp.json, then run fx doctor mcp again\n");
    expect(entry.stdout).toMatch(/^  ! mcp +docs is waiting for approval$/m);
    expect(entry.code).toBe(1);
  }, TIMEOUT);

  test("servers doctor could not start before its deadline each get a line that says so", async () => {
    const r = makeRoot();
    // More servers than doctor checks at once (16 at most). A check of one
    // never ends on its own, so no slot frees before the 1 ms deadline, and
    // the servers past the cap are never started: dropped by the start
    // cutoff when a slot is free and too little of the limit is left, or at
    // the limit when every slot is still taken.
    const names = Array.from({ length: 20 }, (_, i) => `late${i}`);
    const mcp: Record<string, unknown> = {};
    for (const name of names) mcp[name] = { command: "/bin/sh", args: ["-c", `: > '${join(r.root, name)}'; /bin/sleep 30`] };
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
    const trace = join(r.root, "trace.log");
    const result = await doctor(r, env(r, { FX_TEST_DOCTOR_DEADLINE_MS: "1", FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "doctor" }), ["mcp"]);
    expect(result.code).toBe(1);
    const cutoff = "was not checked: too little of doctor's 1 s limit was left to start it";
    const atLimit = "was not checked: doctor reached its 1 s limit before it could start the check";
    const notChecked = names.filter((name) => {
      expect(result.stdout).toMatch(new RegExp(`${rowStart("fail", "mcp")}${name} (${cutoff}|${atLimit}|did not answer in \\d+\\.\\d s, when doctor's 1 s limit ended)\\n {15}fix: fx mcp show ${name}$`, "m"));
      return result.stdout.includes(`  ✗ mcp        ${name} was not checked`);
    });
    expect(notChecked.length).toBeGreaterThanOrEqual(names.length - 16);
    for (const name of notChecked) expect(existsSync(join(r.root, name))).toBe(false);
    // The trace names every check doctor dropped without starting it, with
    // the reason its line gives.
    const traced = readFileSync(trace, "utf8");
    for (const name of notChecked) {
      const why = result.stdout.includes(`  ✗ mcp        ${name} ${cutoff}`) ? "too little of doctor's limit was left to start it" : "doctor's limit came while it waited for a slot";
      expect(traced.split(`check ${name} was never started, since ${why}; dropping it`).length).toBe(2);
    }
    spawnSync("/usr/bin/pkill", ["-KILL", "-f", `${r.root}/late`]);
  }, TIMEOUT);

  test("with more servers than doctor checks at once, each is checked as a slot frees", async () => {
    const r = makeRoot();
    const mcp: Record<string, unknown> = {};
    for (let i = 0; i < 24; i++) mcp[`queued${i}`] = { command: [process.execPath, MODERN_FIXTURE] };
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp }));
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key", FX_TEST_DOCTOR_DEADLINE_MS: "30000" }), ["mcp"]);
    expect((result.stdout.match(/^  ✓ mcp +queued\d+ ready · 1 tool$/gm) ?? []).length).toBe(24);
    expect(result.code).toBe(0);
  }, TIMEOUT);

  test("a healthy server with thousands of tools is ready, however long its answer", async () => {
    const r = makeRoot();
    const server = join(r.root, "many-tools.mjs");
    writeFileSync(server, [
      'import { createInterface } from "node:readline";',
      'const tools = Array.from({ length: 3000 }, (_, i) => ({ name: `tool_${i}`, description: "d".repeat(120), inputSchema: { type: "object", properties: {} } }));',
      'createInterface({ input: process.stdin }).on("line", (line) => {',
      '  const m = JSON.parse(line);',
      '  if (m.id === undefined) return;',
      '  const result = m.method === "initialize" ? { protocolVersion: m.params.protocolVersion, capabilities: { tools: {} }, serverInfo: { name: "many", version: "1" } } : m.method === "tools/list" ? { tools } : {};',
      '  process.stdout.write(JSON.stringify({ jsonrpc: "2.0", id: m.id, result }) + "\\n");',
      '});',
    ].join("\n"));
    writeFileSync(join(r.home, ".fx", "mcp.json"), JSON.stringify({ mcp: { many: { command: [process.execPath, server] } } }));
    const e = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });
    const shown = spawnFxSync(["mcp", "show", "many", "--json"], { env: e, cwd: r.workspace });
    expect(shown.status).toBe(0);
    expect(shown.stdout.length).toBeGreaterThan(64 * 1024);
    const result = await doctor(r, e, ["mcp"]);
    expect(result.stdout).toMatch(/^  ✓ mcp +many ready · 3000 tools$/m);
  }, TIMEOUT);

  test("with no MCP server configured, the mcp area says so in one line and has no server line", async () => {
    const r = makeRoot();
    const result = await doctor(r, env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" }), ["mcp"]);
    expect(result.stdout).not.toMatch(/^  [✓!✗] mcp +/m);
    expect(result.stdout).toContain("\nMCP servers\n  ✓ mcp_config no MCP server is configured\n");
  }, TIMEOUT);
});

describe("fx doctor cleanup", () => {
  test("old side folders are listed without --fix and removed only with it", async () => {
    const r = makeRoot();
    const files = join(r.home, ".fx", "session-files");
    const old = join(files, "OldOrphan0001");
    const young = join(files, "NewOrphan0002");
    for (const dir of [old, young]) mkdirSync(dir, { recursive: true, mode: 0o700 });
    const twoDaysAgo = (Date.now() - 2 * 24 * 3600 * 1000) / 1000;
    utimesSync(old, twoDaysAgo, twoDaysAgo);
    const e = env(r, { ...acceptingGateway(), AI_GATEWAY_API_KEY: "doctor-key" });

    const look = await doctor(r, e, ["sessions"]);
    expect(look.stdout).toContain("fx doctor sessions --fix");
    expect(existsSync(old)).toBe(true);

    const fix = await doctor(r, e, ["--fix"]);
    expect(fix.stdout).toMatch(/removed 1 /);
    expect(existsSync(old)).toBe(false);
    expect(existsSync(young)).toBe(true);
  }, TIMEOUT);
});
