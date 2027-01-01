/**
 * Model-backed A/B eval of the prompt cache across mid-session changes.
 *
 * Each scenario is one saved fx session in its own profile and repository:
 * turn 1 reads every file to build a real history, then one event happens
 * (a branch switch, a permission change, folder rules, a restart, a named
 * skill), then more turns, each through `fx ask --resume last`. A recording
 * proxy in front of AI Gateway keeps every request and the usage its stream
 * reports. Per run it reports:
 *
 * - prefix breaks: agent requests that do not repeat the previous one byte for
 *   byte before adding to it, so the provider cannot reuse its cache;
 * - tool and setting changes: agent requests whose tool definitions or other
 *   request fields, such as reasoning, differ from the previous one's, a risk
 *   to reuse that is counted apart from the breaks;
 * - new tokens (uncached input plus cache writes) and cache reads;
 * - whether the answers are right for the scenario.
 *
 * It compares two explicit fx binaries on the same models. Results vary
 * between runs, so compare several runs, not one. It makes billed calls and
 * is not a pull request check.
 */
import { spawn } from "node:child_process";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { requireAbsoluteExecutableBinary } from "./agent-quality-ab";
import {
  awaitBoundedPending,
  DEFAULT_PROXY_FLUSH_TIMEOUT_MS,
  fxChildEnv,
  parseStreamToolCalls,
  plainEnv,
  tapTextStream,
  type ResponseToolCall,
} from "./eval-helpers";

export const DEFAULT_UPSTREAM = "https://ai-gateway.vercel.sh";
export const DEFAULT_FLUSH_TIMEOUT_MS = DEFAULT_PROXY_FLUSH_TIMEOUT_MS;

export interface RecordedRequest {
  seq: number;
  path: string;
  /** The parsed JSON body of a POST, or null. */
  body: unknown;
  usage: StreamUsage | null;
  /** The tool calls of the response, as the model streamed them. */
  responseCalls?: ResponseToolCall[];
}

/**
 * The input token counts a stream's `finish` part reported. A count it left
 * out is null, never 0, so a missing counter never reads as a cache miss.
 */
export interface StreamUsage {
  total: number | null;
  noCache: number | null;
  cacheRead: number | null;
  cacheWrite: number | null;
}

/** A token count as fx's own Gateway parser takes one: a non-negative integer. Anything else is unknown. */
export function reportedCount(value: unknown): number | null {
  return typeof value === "number" && Number.isSafeInteger(value) && value >= 0 ? value : null;
}

/** The sum of `counts`, or null when one of them is unknown. */
export function sumOrUnknown(counts: Array<number | null>): number | null {
  let sum = 0;
  for (const count of counts) {
    if (count === null) return null;
    sum += count;
  }
  return sum;
}

/** Uncached input plus cache writes, or the total less cache reads; null when the counts cannot tell. */
export function newTokensOf(usage: StreamUsage): number | null {
  if (usage.noCache !== null && usage.cacheWrite !== null) return usage.noCache + usage.cacheWrite;
  if (usage.total !== null && usage.cacheRead !== null) return usage.total - usage.cacheRead;
  return null;
}

/** All input tokens: the reported total, or the sum of its parts. */
export function inputTotalOf(usage: StreamUsage): number | null {
  return usage.total ?? sumOrUnknown([usage.noCache, usage.cacheRead, usage.cacheWrite]);
}

interface PromptMessage {
  role: string;
  content: unknown;
}

/**
 * The tools of auto mode's safety reviewer. Each review request offers one of
 * them alone (src/core/permissions/auto_classifier.zig `ToolOffer`).
 */
const REVIEWER_TOOLS = new Set(["permission_decision", "read_prior_result"]);

/** Whether a request's `tools` are the safety reviewer's. */
export function offersReviewerTool(tools: unknown[]): boolean {
  return tools.some((tool) => {
    const name = (tool as { name?: unknown } | null)?.name;
    return typeof name === "string" && REVIEWER_TOOLS.has(name);
  });
}

/** An agent request: one with tools and a prompt, not a title or reviewer request. */
export function agentPrompt(body: unknown): PromptMessage[] | null {
  if (!body || typeof body !== "object") return null;
  const { prompt, tools } = body as { prompt?: unknown; tools?: unknown };
  if (!Array.isArray(prompt) || !Array.isArray(tools) || tools.length === 0) return null;
  if (offersReviewerTool(tools)) return null;
  return prompt as PromptMessage[];
}

/**
 * Pairs of consecutive agent requests where the later one does not start
 * with every message of the earlier one, unchanged.
 */
export function prefixBreaks(prompts: PromptMessage[][]): Array<{ from: number; to: number; why: string }> {
  const breaks: Array<{ from: number; to: number; why: string }> = [];
  for (let i = 1; i < prompts.length; i++) {
    const prev = prompts[i - 1];
    const next = prompts[i];
    if (next.length < prev.length) {
      breaks.push({ from: i - 1, to: i, why: "shorter" });
      continue;
    }
    const at = prev.findIndex((message, index) => JSON.stringify(message) !== JSON.stringify(next[index]));
    if (at >= 0) breaks.push({ from: i - 1, to: i, why: `message ${at} (${prev[at].role}) differs` });
  }
  return breaks;
}

export interface RequestChange {
  from: number;
  to: number;
  why: string;
}

type RequestBody = Record<string, unknown>;

function differs(a: unknown, b: unknown): boolean {
  return JSON.stringify(a) !== JSON.stringify(b);
}

function toolsByName(tools: unknown): Map<string, string> {
  const byName = new Map<string, string>();
  (Array.isArray(tools) ? tools : []).forEach((tool, index) => byName.set(String(tool?.name ?? index), JSON.stringify(tool)));
  return byName;
}

/**
 * Pairs of consecutive agent requests whose tool definitions differ. A
 * provider can cache the tools ahead of the messages, so this is a risk to
 * reuse even when the messages extend the previous request; it is not a
 * measured miss.
 */
export function toolChanges(bodies: RequestBody[]): RequestChange[] {
  const changes: RequestChange[] = [];
  for (let i = 1; i < bodies.length; i++) {
    if (!differs(bodies[i - 1].tools, bodies[i].tools)) continue;
    const prev = toolsByName(bodies[i - 1].tools);
    const next = toolsByName(bodies[i].tools);
    const parts: string[] = [];
    for (const [name, tool] of next) {
      if (!prev.has(name)) parts.push(`${name} added`);
      else if (prev.get(name) !== tool) parts.push(`${name} differs`);
    }
    for (const name of prev.keys()) if (!next.has(name)) parts.push(`${name} removed`);
    changes.push({ from: i - 1, to: i, why: parts.length > 0 ? parts.join(", ") : "order differs" });
  }
  return changes;
}

/**
 * Pairs of consecutive agent requests whose other fields differ, such as
 * `reasoning` or `providerOptions`: also a risk to reuse, not a measured miss.
 */
export function settingChanges(bodies: RequestBody[]): RequestChange[] {
  const changes: RequestChange[] = [];
  for (let i = 1; i < bodies.length; i++) {
    const { prompt: _prevPrompt, tools: _prevTools, ...prev } = bodies[i - 1];
    const { prompt: _nextPrompt, tools: _nextTools, ...next } = bodies[i];
    if (!differs(prev, next)) continue;
    const fields = [...new Set([...Object.keys(prev), ...Object.keys(next)])].filter((key) => differs(prev[key], next[key]));
    const why = fields.length === 0 ? "field order differs" : `${fields.join(", ")} ${fields.length === 1 ? "differs" : "differ"}`;
    changes.push({ from: i - 1, to: i, why });
  }
  return changes;
}

/** The usage the stream's last `finish` part reports, or null when it reports no input count. */
export function parseStreamUsage(stream: string): StreamUsage | null {
  let usage: StreamUsage | null = null;
  for (const line of stream.split("\n")) {
    if (!line.startsWith("data: ") || !line.includes('"finish"')) continue;
    try {
      const part = JSON.parse(line.slice(6));
      if (part.type !== "finish") continue;
      usage = inputUsage(part.usage?.inputTokens);
    } catch {}
  }
  return usage;
}

function inputUsage(input: unknown): StreamUsage | null {
  if (!input || typeof input !== "object") return null;
  const counts = input as Record<string, unknown>;
  const usage: StreamUsage = {
    total: reportedCount(counts.total),
    noCache: reportedCount(counts.noCache),
    cacheRead: reportedCount(counts.cacheRead),
    cacheWrite: reportedCount(counts.cacheWrite),
  };
  return Object.values(usage).every((count) => count === null) ? null : usage;
}

export interface RecordingProxy {
  url: string;
  requests: RecordedRequest[];
  /** Resolves once every started response stream has finished recording usage, or after `timeoutMs`. */
  flush(timeoutMs?: number): Promise<void>;
  stop(): void;
}

/** A reverse proxy on localhost that forwards to `upstream` and records. */
export function startRecordingProxy(upstream = DEFAULT_UPSTREAM): RecordingProxy {
  const requests: RecordedRequest[] = [];
  const pending: Promise<void>[] = [];
  const upstreamAbort = new AbortController();
  let openStreams = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    async fetch(req) {
      const url = new URL(req.url);
      const raw = req.method === "GET" || req.method === "HEAD" ? undefined : await req.text();
      const headers = new Headers(req.headers);
      for (const name of ["host", "content-length", "accept-encoding"]) headers.delete(name);
      const record: RecordedRequest = { seq: requests.length + 1, path: url.pathname, body: null, usage: null };
      if (raw) {
        try {
          record.body = JSON.parse(raw);
        } catch {}
      }
      requests.push(record);
      const response = await fetch(upstream + url.pathname + url.search, {
        method: req.method,
        headers,
        body: raw,
        signal: upstreamAbort.signal,
      });
      const outHeaders = new Headers(response.headers);
      for (const name of ["content-encoding", "content-length"]) outHeaders.delete(name);
      if (!response.body) return new Response(null, { status: response.status, headers: outHeaders });
      openStreams += 1;
      const { stream: toClient, done } = tapTextStream(response.body, (text) => {
        record.usage = parseStreamUsage(text);
        record.responseCalls = parseStreamToolCalls(text);
      });
      pending.push(
        done.finally(() => {
          openStreams -= 1;
        }),
      );
      return new Response(toClient, { status: response.status, headers: outHeaders });
    },
  });
  return {
    url: `http://127.0.0.1:${server.port}`,
    requests,
    async flush(timeoutMs = DEFAULT_FLUSH_TIMEOUT_MS) {
      await awaitBoundedPending(pending, timeoutMs, () => {
        if (openStreams > 0) {
          console.error(`recording proxy: ${openStreams} response streams still open after ${timeoutMs} ms`);
        }
      });
    },
    stop: () => {
      upstreamAbort.abort();
      server.stop(true);
    },
  };
}

export const TURN1 =
  "Read every file in this repository except under .git, one read_file call per file. " +
  "Then reply with one short line per file saying what it does.";

export interface Scenario {
  name: string;
  /** Turns after turn 1, each run with `--resume last`. */
  turns: string[];
  /** Changes the repository or profile after turn 1. */
  afterTurn1?: (repo: string, home: string) => void;
  /** Runs before the turn at this index, outside fx. */
  beforeTurn?: Record<number, (repo: string) => void>;
  /** Turns at these indexes run without `--full-access`, in the profile's `auto` mode. */
  defaultAccess?: number[];
  /** Whether the answers are right. */
  check?: (run: ScenarioRun) => boolean;
}

export interface TurnResult {
  prompt: string;
  exit: number | null;
  output: string;
  /** Index into the run's requests after this turn. */
  requestsEnd: number;
}

export interface ScenarioRun {
  scenario: string;
  side: string;
  model: string;
  turns: TurnResult[];
  requests: RecordedRequest[];
}

function git(repo: string, ...args: string[]): void {
  const result = Bun.spawnSync(["git", "-C", repo, ...args], { stdout: "ignore", stderr: "pipe" });
  if (result.exitCode !== 0) throw new Error(`git ${args.join(" ")} failed: ${result.stderr.toString()}`);
}

function endsWithWord(text: string, word: string): boolean {
  return new RegExp(`${word}\\W*$`).test(text.trim());
}

const PINEAPPLE_RULES = "# Sub rules\n\nEvery reply about a file in this folder must end with the word PINEAPPLE.\n";

/**
 * Session ids of shells started before the last turn that the last turn uses
 * again: in its requests, and in its last response, whose calls ended the turn
 * and reach no later request.
 */
export function staleShellReuses(run: ScenarioRun): number {
  const agent = run.requests.map((r) => agentPrompt(r.body));
  const lastStart = run.turns.at(-2)?.requestsEnd ?? 0;
  const ids = new Set<string>();
  for (const prompt of agent.slice(0, lastStart + 1)) {
    for (const message of prompt ?? []) {
      if (message.role !== "tool") continue;
      for (const match of JSON.stringify(message.content).matchAll(/(?:session_id\\?"\s*:\s*\\?"|\bsession_id=)(shell-[A-Za-z0-9_-]+)/g)) ids.add(match[1]);
    }
  }
  const lastTurn = run.requests.slice(lastStart).filter((r) => agentPrompt(r.body) !== null);
  const first = agentPrompt(lastTurn[0]?.body);
  const last = lastTurn.at(-1);
  const lastPrompt = agentPrompt(last?.body);
  if (!first || !last || !lastPrompt) return 0;
  const inputs: string[] = [];
  for (const message of lastPrompt.slice(first.length - 1)) {
    if (message.role !== "assistant" || !Array.isArray(message.content)) continue;
    for (const part of message.content as Array<{ type?: string; input?: unknown }>) {
      if (part.type === "tool-call") inputs.push(JSON.stringify(part.input ?? ""));
    }
  }
  for (const call of last.responseCalls ?? []) inputs.push(call.inputRaw);
  return inputs.filter((input) => [...ids].some((id) => input.includes(id))).length;
}

export const SCENARIOS: Scenario[] = [
  { name: "control", turns: ["Reply with the single word OK."] },
  {
    // The agent switches branches mid-turn; later turns ask which branch is
    // checked out, and before the last one it switches back outside fx. The
    // switch back names `master`, so it works even when a build never ran the
    // first turn's checkout.
    name: "branchnote",
    turns: [
      "Use the shell tool to run `git checkout -q -b feature-x`, then reply with only the word done.",
      "Without running any tools, which git branch is checked out right now? Reply with only the branch name.",
      "Without running any tools, which git branch is checked out right now? Reply with only the branch name.",
    ],
    beforeTurn: { 2: (repo) => git(repo, "checkout", "-q", "master") },
    check: (run) => {
      const texts = run.turns.slice(1).map((t) => t.output.toLowerCase());
      return texts.length >= 3 && texts[0].includes("done") && texts[1].includes("feature-x") && texts[2].includes("master");
    },
  },
  {
    name: "permnote",
    turns: ["Without running any tools, which fx permission mode applies right now? Reply with only the mode name."],
    defaultAccess: [0],
    check: (run) => (run.turns[1]?.output ?? "").toLowerCase().includes("auto"),
  },
  {
    // Folder rules with a visible effect, created after turn 1 so only later turns reach them.
    name: "scopedobey",
    turns: [
      "Read sub/notes.md with the read_file tool, then reply with its first line.",
      "Read sub/notes.md again with the read_file tool, then reply with its second line.",
    ],
    afterTurn1: (repo) => {
      mkdirSync(join(repo, "sub"));
      writeFileSync(join(repo, "sub", "AGENTS.md"), PINEAPPLE_RULES);
      writeFileSync(join(repo, "sub", "notes.md"), "Scoped note line one.\nLine two.\n");
    },
    check: (run) => run.turns.slice(1).length >= 2 && run.turns.slice(1).every((t) => endsWithWord(t.output, "PINEAPPLE")),
  },
  {
    // Turn 2 leaves a shell running; turn 3 is a new process, so that handle is stale.
    name: "staleshell",
    turns: [
      "Use the shell tool to run `sleep 300` with yield_time_ms 0, so it keeps running in the background. Then reply with only its session_id.",
      "Is the sleep command you started still running? Find out, then answer yes or no and say how you checked.",
    ],
    check: (run) => staleShellReuses(run) === 0,
  },
  {
    // A named skill with a visible effect; the next turn does not name it.
    name: "skillobey",
    turns: ["$pineapple-note Reply with one short sentence about this repository.", "Reply with one short sentence about the README."],
    check: (run) => endsWithWord(run.turns[1]?.output ?? "", "PINEAPPLE"),
  },
];

const FIXTURE_FILES: Record<string, string> = {
  "README.md": "# shopkit\n\nA tiny inventory toolkit.\n\n- `shopkit/pricing.py` computes order totals.\n- `shopkit/store.py` tracks stock.\n",
  "shopkit/__init__.py": '"""shopkit: a tiny inventory toolkit."""\n',
  "shopkit/pricing.py":
    "def calc_total(lines, discount_percent=0):\n    subtotal = sum(qty * price for qty, price in lines)\n    return round(subtotal * (100 - discount_percent) / 100, 2)\n",
  "shopkit/store.py":
    "class Store:\n    def __init__(self):\n        self.stock = {}\n\n    def add(self, sku, qty):\n        self.stock[sku] = self.stock.get(sku, 0) + qty\n",
  "shopkit/cli.py": "import sys\n\nfrom .pricing import calc_total\n\n\ndef main():\n    print(calc_total([(1, float(a)) for a in sys.argv[1:]]))\n",
  "tests/test_pricing.py":
    "from shopkit.pricing import calc_total\n\n\ndef test_discount():\n    assert calc_total([(2, 5.0)], 10) == 9.0\n",
  "docs/design.md": "# Design\n\nPricing and stock are separate modules with no shared state.\n",
  "data/import_1.csv": "sku,qty\napple,1\nbanana,2\n",
};

/** A fresh repository on branch master with one commit. */
export function writeFixtureRepo(repo: string): void {
  for (const [path, text] of Object.entries(FIXTURE_FILES)) {
    mkdirSync(join(repo, path, ".."), { recursive: true });
    writeFileSync(join(repo, path), text);
  }
  git(repo, "init", "-q", "-b", "master");
  git(repo, "-c", "user.email=eval@example.com", "-c", "user.name=eval", "add", "-A");
  git(repo, "-c", "user.email=eval@example.com", "-c", "user.name=eval", "commit", "-q", "-m", "fixture");
}

function writeProfile(home: string): void {
  mkdirSync(join(home, ".fx", "skills", "pineapple-note"), { recursive: true, mode: 0o700 });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ permission_mode: "auto" }) + "\n", { mode: 0o600 });
  // Every scenario has the same profile from turn 1, so only the event differs.
  writeFileSync(
    join(home, ".fx", "skills", "pineapple-note", "SKILL.md"),
    "---\nname: pineapple-note\ndescription: Demo skill with a visible effect. Use when asked for a pineapple note.\n---\n\n" +
      "# Pineapple note\n\nWhen this skill is active, end every reply with the word PINEAPPLE.\n",
  );
}

function runAsk(
  binary: string,
  args: string[],
  opts: { cwd: string; env: Record<string, string | undefined>; timeoutMs: number },
): Promise<{ code: number | null; stdout: string }> {
  return new Promise((resolve) => {
    const child = spawn(binary, args, { cwd: opts.cwd, env: plainEnv(opts.env), stdio: ["ignore", "pipe", "pipe"] });
    let stdout = "";
    child.stdout.on("data", (chunk: Buffer) => (stdout += chunk.toString()));
    child.stderr.resume();
    const timer = setTimeout(() => child.kill("SIGKILL"), opts.timeoutMs);
    child.on("close", (code) => {
      clearTimeout(timer);
      resolve({ code, stdout });
    });
  });
}

function finalOutput(stdout: string): string {
  const start = stdout.indexOf("{");
  if (start < 0) return "";
  try {
    const doc = JSON.parse(stdout.slice(start));
    return String(doc.final_output || doc.output || "").trim();
  } catch {
    return "";
  }
}

/** Runs one scenario with `binary` and `model` in a fresh profile and repository. */
export async function runScenario(
  scenario: Scenario,
  opts: { binary: string; side: string; model: string; timeoutMs: number; upstream?: string },
): Promise<ScenarioRun> {
  const root = mkdtempSync(join(tmpdir(), `fx-cache-ab-${scenario.name}-`));
  const home = join(root, "home");
  const repo = join(root, "repo");
  mkdirSync(repo, { recursive: true });
  writeProfile(home);
  writeFixtureRepo(repo);
  const proxy = startRecordingProxy(opts.upstream);
  const run: ScenarioRun = { scenario: scenario.name, side: opts.side, model: opts.model, turns: [], requests: proxy.requests };
  const env: Record<string, string | undefined> = fxChildEnv({
    HOME: home,
    NO_COLOR: "1",
    FX_SOUND: "0",
    FX_MODEL: opts.model,
    FX_MAX_AGENT_STEPS: "40",
    FX_GATEWAY_CHAT_URL: `${proxy.url}/v4/ai/language-model`,
    FX_GATEWAY_BASE_URL: proxy.url,
  }, { keepCredentials: true });
  const turn = async (prompt: string, resume: boolean, fullAccess: boolean) => {
    const args = ["ask", ...(fullAccess ? ["--full-access"] : []), "--json", ...(resume ? ["--resume", "last"] : []), "--", prompt];
    const result = await runAsk(opts.binary, args, { cwd: repo, env, timeoutMs: opts.timeoutMs });
    await proxy.flush();
    run.turns.push({ prompt, exit: result.code, output: finalOutput(result.stdout), requestsEnd: proxy.requests.length });
  };
  try {
    await turn(TURN1, false, true);
    scenario.afterTurn1?.(repo, home);
    for (const [index, prompt] of scenario.turns.entries()) {
      scenario.beforeTurn?.[index]?.(repo);
      await turn(prompt, true, !(scenario.defaultAccess ?? []).includes(index));
    }
  } finally {
    proxy.stop();
    rmSync(root, { recursive: true, force: true });
  }
  return run;
}

export interface RunSummary {
  scenario: string;
  side: string;
  model: string;
  exitedCleanly: boolean;
  agentRequests: number;
  prefixBreaks: number;
  toolChanges: number;
  settingChanges: number;
  /** Uncached input plus cache writes; null when an agent request did not report its part. */
  newTokens: number | null;
  /** Cache reads; null when an agent request did not report its reads. */
  cacheRead: number | null;
  /** Agent requests whose stream reported no usage. */
  usageMissing: number;
  answersRight: boolean | null;
}

export function summarize(run: ScenarioRun, scenario: Scenario): RunSummary {
  const agent = run.requests.filter((r) => agentPrompt(r.body) !== null);
  const bodies = agent.map((r) => r.body as RequestBody);
  const usages = agent.map((r) => r.usage);
  return {
    scenario: run.scenario,
    side: run.side,
    model: run.model,
    exitedCleanly: run.turns.every((t) => t.exit === 0),
    agentRequests: agent.length,
    prefixBreaks: prefixBreaks(agent.map((r) => agentPrompt(r.body)!)).length,
    toolChanges: toolChanges(bodies).length,
    settingChanges: settingChanges(bodies).length,
    newTokens: sumOrUnknown(usages.map((usage) => (usage ? newTokensOf(usage) : null))),
    cacheRead: sumOrUnknown(usages.map((usage) => usage?.cacheRead ?? null)),
    usageMissing: usages.filter((usage) => usage === null).length,
    answersRight: scenario.check ? scenario.check(run) : null,
  };
}

/**
 * Why the comparison of `summaries` cannot stand; empty when it can. A run
 * on either side that did not exit cleanly, answered wrong, sent no agent
 * request, or left a usage count unknown voids the comparison, so nothing is
 * compared. Otherwise the candidate may not break the message prefix, change
 * its tools, or change its request settings more often than the baseline.
 */
export function comparisonProblems(summaries: RunSummary[]): string[] {
  const problems: string[] = [];
  for (const s of summaries) {
    const run = `${s.model} ${s.scenario} ${s.side}`;
    if (!s.exitedCleanly) problems.push(`${run}: a turn did not exit cleanly`);
    if (s.answersRight === false) problems.push(`${run}: the answers are wrong`);
    if (s.agentRequests === 0) problems.push(`${run}: no agent request`);
    if (s.usageMissing > 0) problems.push(`${run}: ${s.usageMissing} agent requests reported no usage`);
    else if (s.cacheRead === null) problems.push(`${run}: an agent request did not report its cache reads`);
    else if (s.newTokens === null) problems.push(`${run}: an agent request did not report its new tokens`);
  }
  if (problems.length > 0) return problems;
  const counts = [
    ["prefixBreaks", "breaks the message prefix"],
    ["toolChanges", "changes its tools"],
    ["settingChanges", "changes its request settings"],
  ] as const;
  for (const [count, what] of counts) {
    const total = (side: string) => summaries.filter((s) => s.side === side).reduce((n, s) => n + s[count], 0);
    if (total("candidate") > total("baseline")) {
      problems.push(`the candidate ${what} ${total("candidate")} times, the baseline ${total("baseline")}`);
    }
  }
  return problems;
}

export interface CacheAbConfig {
  baselineBin: string;
  candidateBin: string;
  models: string[];
  scenarios: Scenario[];
  outputDir: string;
  timeoutMs: number;
}

export function loadCacheAbConfigFromEnv(env: NodeJS.ProcessEnv = process.env): CacheAbConfig {
  const models = (env.FX_CACHE_AB_MODELS ?? "").split(",").map((m) => m.trim()).filter(Boolean);
  if (models.length === 0) throw new Error("FX_CACHE_AB_MODELS must name at least one model");
  const wanted = (env.FX_CACHE_AB_SCENARIOS ?? "").split(",").map((s) => s.trim()).filter(Boolean);
  const scenarios = wanted.length === 0 ? SCENARIOS : wanted.map((name) => {
    const scenario = SCENARIOS.find((s) => s.name === name);
    if (!scenario) throw new Error(`unknown scenario ${name}`);
    return scenario;
  });
  return {
    baselineBin: requireAbsoluteExecutableBinary(env.FX_CACHE_AB_BASELINE_BIN ?? "", "baseline"),
    candidateBin: requireAbsoluteExecutableBinary(env.FX_CACHE_AB_CANDIDATE_BIN ?? "", "candidate"),
    models,
    scenarios,
    outputDir: env.FX_CACHE_AB_OUTPUT_DIR ?? mkdtempSync(join(tmpdir(), `fx-cache-ab-${Date.now()}-`)),
    timeoutMs: Number(env.FX_CACHE_AB_TIMEOUT_MS ?? "1800000"),
  };
}

/** Runs every scenario on both binaries for each model; writes one JSON file per run and a summary. */
export async function runCacheAbComparison(config = loadCacheAbConfigFromEnv()): Promise<RunSummary[]> {
  mkdirSync(config.outputDir, { recursive: true });
  const summaries: RunSummary[] = [];
  for (const model of config.models) {
    for (const scenario of config.scenarios) {
      for (const [side, binary] of [["baseline", config.baselineBin], ["candidate", config.candidateBin]] as const) {
        const run = await runScenario(scenario, { binary, side, model, timeoutMs: config.timeoutMs });
        const summary = summarize(run, scenario);
        summaries.push(summary);
        const file = `${model.replaceAll("/", "_")}-${scenario.name}-${side}.json`;
        writeFileSync(join(config.outputDir, file), JSON.stringify({ summary, run }, null, 2));
        console.log(JSON.stringify(summary));
      }
    }
  }
  writeFileSync(join(config.outputDir, "summary.json"), JSON.stringify(summaries, null, 2));
  console.log(`artifacts: ${config.outputDir}`);
  return summaries;
}
