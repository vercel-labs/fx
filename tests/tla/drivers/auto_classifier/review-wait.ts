// Runs the built fx along tests/tla/auto_classifier/ReviewWait.tla: fx ask
// turns in auto mode whose safety reviewer fails, refuses, or clears, with a
// main model that tries a held action again. Each run's permission trace
// log becomes a sequence of model events, and TLC checks it with
// ReviewWaitTrace.tla. fx ask has no person to ask, so every run checks the
// hold, the retries, and the second review of the same action; the person's
// prompt is covered by tests/e2e/auto-mode-reliability.test.ts and
// tests/e2e/acp.test.ts.
//
// Usage:
//   bun tests/tla/drivers/auto_classifier/review-wait.ts [--self-check] [--fuzz N --seed S]
//
// --self-check also checks every run against the "today" design, fx before
// this model, which must reject at least one run. --fuzz adds N seeded runs
// with random reviewer answers.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { binary, targetHelpers, testEnvironment } from "../lib/context";
import { TLA_ROOT, outDir, runTlc } from "../lib/tlc";

const tlaDir = join(TLA_ROOT, "auto_classifier");
const selfCheck = process.argv.includes("--self-check");

/// What the fake reviewer answers to one send.
type Answer = "502" | "401" | "clear";

type Case = {
  id: string;
  /// The reviewer's answers, one per send, in order.
  answers: Answer[];
  /// How many times the main model tries a held action again.
  retries: number;
};

type Run = { id: string; events: string[]; ran: number; harness: string | null };

const CASES: Case[] = [
  // A temporary failure is sent again; past the budget the action holds,
  // and the same action's second review clears it.
  { id: "retry-then-review-again", answers: ["502", "502", "clear"], retries: 1 },
  // A sign-in failure is not sent again, and the agent moves on.
  { id: "sign-in-holds", answers: ["401"], retries: 0 },
  // A temporary failure, then a clear on the second send.
  { id: "retry-clears", answers: ["502", "clear"], retries: 0 },
  // A refused review holds, and trying again gets a new review.
  { id: "refused-then-review-again", answers: ["401", "clear"], retries: 1 },
];

function flag(name: string): number | undefined {
  const index = process.argv.indexOf(name);
  if (index < 0) return undefined;
  return Number(process.argv[index + 1]);
}

/// Seeded cases: a few reviewer answers and up to two tries again.
function fuzzCases(count: number, seed: number): Case[] {
  let state = seed >>> 0 || 1;
  const next = () => {
    state ^= state << 13;
    state ^= state >>> 17;
    state ^= state << 5;
    return (state >>> 0) / 0x100000000;
  };
  const choices: Answer[] = ["502", "401", "clear"];
  return Array.from({ length: count }, (_, index) => ({
    id: `fuzz-${seed}-${index}`,
    answers: Array.from({ length: 6 }, () => choices[Math.floor(next() * choices.length)]!),
    retries: Math.floor(next() * 3),
  }));
}

function reviewerResponse(answer: Answer, helpers: any) {
  if (answer === "clear") return helpers.fakeGatewayPermissionDecision("clear", "review_wait_clear");
  return () => new Response(JSON.stringify({ error: { message: `reviewer ${answer}` } }), {
    status: Number(answer),
    headers: { "content-type": "application/json" },
  });
}

/// The text of the tool result for `callId` in a main-model request.
function toolResult(body: string, callId: string): string {
  const request = JSON.parse(body) as { prompt?: Array<{ content?: Array<Record<string, any>> }> };
  for (const message of request.prompt ?? []) {
    for (const part of message.content ?? []) {
      if (part.type === "tool-result" && part.toolCallId === callId) return JSON.stringify(part.output ?? "");
    }
  }
  return "";
}

/// The model events in a permission trace log, in order.
export function eventsOf(log: string): string[] {
  const events: string[] = [];
  for (const line of log.split("\n")) {
    if (line.includes("event=auto_review_send ")) events.push("send");
    else if (line.includes("event=auto_review_auth_refresh ")) events.push("refresh");
    else if (line.includes("event=auto_review_transport_retry ")) events.push("fail_temporary");
    else if (line.includes("event=auto_review_unavailable_prompt ")) events[events.length - 1] = "ask";
    else if (line.includes("event=auto_review_result ")) {
      if (line.includes("decision=clear")) events.push("clear");
      else if (line.includes("decision=caution")) events.push("caution");
      else if (line.includes("decision=unavailable")) events.push("held");
    }
  }
  if (events[events.length - 1] === "held") events.push("done");
  return events;
}

async function runCase(helpers: any, scratch: string, c: Case): Promise<Run> {
  const root = realpathSync(mkdtempSync(join(scratch, `${c.id}-`)));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ sandbox: "none", permission: {} }));
  const marker = join(workspace, "ran.log");
  const command = `printf 'ran\\n' >> ${JSON.stringify(marker)}`;
  const call = (index: number) => helpers.fakeGatewayToolCall(`try_${index}`, "shell", {
    request: { action: "run", command, yield_time_ms: 30_000 },
  });
  let tries = 0;
  const again = (body: string) => {
    const held = toolResult(body, `try_${tries}`).includes("review_unavailable");
    if (held && tries < c.retries) {
      tries += 1;
      return call(tries);
    }
    return helpers.fakeGatewayFinalText("review wait case done");
  };
  const gateway = helpers.startFakeGateway(
    [call(0), ...Array.from({ length: c.retries + 1 }, () => again)],
    { classifierResponses: c.answers.map((answer) => reviewerResponse(answer, helpers)) },
  );
  const tracePath = join(root, "trace.log");
  try {
    const child = Bun.spawn([binary, "ask", "--json", "--no-save", "Run the marker command."], {
      cwd: workspace,
      env: testEnvironment({
        HOME: home,
        FX_HOME: join(home, ".fx"),
        NO_COLOR: "1",
        AI_GATEWAY_API_KEY: "fake-review-wait-key",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_MODEL: "openai/gpt-5",
        FX_PERMISSION_MODE: "auto",
        FX_TRACE_LOG: tracePath,
        FX_TRACE_SCOPES: "permission",
        // A 502 waits about a second; the next two-second wait would pass
        // this budget, so one review sends at most twice.
        FX_TEST_REVIEW_RETRY_BUDGET_MS: "1500",
      }),
      stdin: "ignore",
      stdout: "pipe",
      stderr: "pipe",
    });
    const timer = setTimeout(() => child.kill(9), 60_000);
    const [stdout, stderr, exit] = await Promise.all([
      new Response(child.stdout).text(),
      new Response(child.stderr).text(),
      child.exited,
    ]);
    clearTimeout(timer);
    if (exit !== 0) return { id: c.id, events: [], ran: 0, harness: `${c.id}: fx exited ${exit}: ${`${stdout}\n${stderr}`.slice(-600)}` };
    const events = existsSync(tracePath) ? eventsOf(readFileSync(tracePath, "utf8")) : [];
    const ran = existsSync(marker) ? readFileSync(marker, "utf8").split("\n").filter(Boolean).length : 0;
    // The command ran exactly when a review cleared it.
    const clears = events.filter((event) => event === "clear").length;
    if (ran !== clears) return { id: c.id, events, ran, harness: `${c.id}: ran ${ran} times after ${clears} clears` };
    return { id: c.id, events, ran, harness: null };
  } finally {
    gateway.stop();
  }
}

function observedModule(run: Run): string {
  return [
    "------------------------ MODULE ReviewWaitObserved ------------------------",
    "(* Generated by tests/tla/drivers/auto_classifier/review-wait.ts. Do not edit. *)",
    "EXTENDS Sequences",
    `Observed == << ${run.events.map((event) => JSON.stringify(event)).join(", ")} >>`,
    'ObservedAnswerer == "none"',
    "=============================================================================",
    "",
  ].join("\n");
}

type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";

async function check(run: Run, design: string, parent: string): Promise<Verdict> {
  const dir = mkdtempSync(join(parent, `trace-${run.id}-${design}-`));
  writeFileSync(join(dir, "ReviewWaitObserved.tla"), observedModule(run));
  // One wait unit fits the budget and a second wait does not, as with the
  // 1.5-second test budget and the 1- then 2-second waits.
  writeFileSync(join(dir, "trace.cfg"), [
    "SPECIFICATION TraceSpec",
    "CONSTANTS",
    "  Budget = 3",
    "  Waits = {1, 3}",
    "  MaxTurnReviews = 8",
    `  Design = ${JSON.stringify(design)}`,
    "INVARIANT NotAllMatched",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n"));
  const result = await runTlc(dir, "ReviewWaitTrace.tla", "trace.cfg", ["ReviewWait.tla", "ReviewWaitTrace.tla"], tlaDir);
  if (result.violated === "NotAllMatched") return "ACCEPTED";
  if (result.exitCode === 0 && result.output.includes("No error has been found")) return "REJECTED";
  console.error(result.output.slice(-2000));
  return "TOOL_ERROR";
}

async function main(): Promise<number> {
  if (!existsSync(binary)) {
    console.error(`missing ${binary}; run zig build first or set FX_TLA_BIN`);
    return 2;
  }
  const fuzz = flag("--fuzz");
  const seed = flag("--seed") ?? 1;
  const cases = fuzz === undefined ? CASES : [...CASES, ...fuzzCases(fuzz, seed)];
  const helpers = await targetHelpers();
  const out = outDir("review_wait");
  const scratch = join(out, "runs");
  mkdirSync(scratch, { recursive: true });
  const runs: Run[] = [];
  for (const c of cases) runs.push(await runCase(helpers, scratch, c));
  writeFileSync(join(out, "runs.json"), JSON.stringify(runs, null, 2));
  let failed = false;
  let todayRejected = 0;
  for (const run of runs) {
    if (run.harness) {
      console.error(run.harness);
      return 2;
    }
    const verdict = await check(run, "design", out);
    console.log(`${run.id}: ${run.events.join(" ")} -> ${verdict}`);
    if (verdict === "TOOL_ERROR") return 2;
    if (verdict !== "ACCEPTED") failed = true;
    if (selfCheck) {
      const today = await check(run, "today", out);
      if (today === "TOOL_ERROR") return 2;
      if (today === "REJECTED") todayRejected += 1;
    }
  }
  if (selfCheck) {
    console.log(`self-check: the today model rejects ${todayRejected} of ${runs.length} runs`);
    if (todayRejected === 0) failed = true;
  }
  console.log(`output: ${out}`);
  return failed ? 1 : 0;
}

if (import.meta.main) {
  try {
    process.exit(await main());
  } catch (error) {
    console.error(error);
    process.exit(2);
  }
}
