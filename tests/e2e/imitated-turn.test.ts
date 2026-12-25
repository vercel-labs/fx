// A model can write past the end of its reply and make up the next message,
// as if fx had sent it. fx must not show, save or resend that part, nor run a
// tool the reply calls because of it.
import { expect, test } from "bun:test";
import { existsSync, mkdirSync, realpathSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx, type FxRunResult } from "../evals/eval-helpers";
import {
  assistantTexts,
  expectNoImitation,
  expectNoImitationSent,
  GOOD_TEXT,
  IMITATED_HEADERS,
  IMITATED_MARK,
  imitatedContextUpdate,
  imitatedMessage,
  longestBlankRun,
  streamedReply,
} from "./fixtures/imitated-turn";
import { childLines, logLinesWithCopies, onlySessionId, rootSessionIds, savedSessionIds, savedText } from "./saved-sessions";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewaySse, startDynamicFakeGateway } from "./tmux-helpers";

const TIMEOUT = 60_000;
const MAX_REQUESTS_PER_TURN = 3;
const AFTER_SENTINEL = "AFTER_SENTINEL";
const LATER_SENTINEL = "LATER_SENTINEL the rest of the answer.";
const TWO_HUNDRED_BLANK_LINES = "\n".repeat(200);

type Reply = () => Response;
type Replies = Reply[] | ((requestNumber: number) => Response);

/// An isolated home and workspace, and a gateway that answers with `replies`
/// in order (then with a plain final text), or with the reply for request `n`.
function fixture(replies: Replies, options: { askTimeoutMs?: number; respond?: (body: string) => Response; extraEnv?: Record<string, string | undefined> } = {}) {
  const root = realpathSync(createIsolatedTestHome());
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace);
  writeFileSync(join(home, ".fx", "settings.json"), "{}");
  let next: Reply;
  if (typeof replies === "function") {
    let served = 0;
    next = () => replies(++served);
  } else {
    next = () => replies.shift()?.() ?? fakeGatewayFinalText(AFTER_SENTINEL);
  }
  const gateway = startDynamicFakeGateway(options.respond ?? next);
  const env = {
    HOME: home,
    AI_GATEWAY_API_KEY: "imitated-turn-fixture",
    VERCEL_OIDC_TOKEN: undefined,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_MODEL: FAKE_GATEWAY_MODEL,
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_DISABLE_KEYCHAIN: "1",
    ...options.extraEnv,
  };
  return {
    home, workspace, gateway,
    ask: (...args: string[]) => runFx(["ask", "--full-access", ...args], { cwd: workspace, env, timeoutMs: options.askTimeoutMs ?? TIMEOUT }),
    close() {
      gateway.stop();
      cleanupIsolatedTestHome(root);
    },
  };
}

/// The assistant's saved reply text, from the parsed session log lines.
function savedAssistantTexts(home: string, id: string): string[] {
  return logLinesWithCopies(home, id)
    .filter((line) => line.kind === "item" && line.type === "assistant")
    .map((line) => (line as unknown as { data: { text: string } }).data.text);
}

/// What the person sees besides fx's line about full access.
function visibleReply(result: FxRunResult, json: boolean): string {
  const reply = json ? (JSON.parse(result.stdout).output as string) : result.stdout;
  return `${reply}\n${result.stderr.replace(/^Full access enabled.*$/m, "")}`;
}

/// B1 to B4 for one finished turn: the imitated part is not shown, saved or
/// resent, and the good text is shown once, saved, and sent in the next turn.
async function expectCleanTurn(f: ReturnType<typeof fixture>, result: FxRunResult, options: { json: boolean; goodText?: string }) {
  expect(`${result.stdout}\n${result.stderr}`).not.toContain(IMITATED_MARK);
  const shown = options.json ? (JSON.parse(result.stdout).output as string) : result.stdout;
  if (options.goodText !== undefined) expect(shown.split(options.goodText).length - 1).toBe(1);
  const id = onlySessionId(f.home);
  expect(savedText(f.home, id)).not.toContain(IMITATED_MARK);
  const saved = savedAssistantTexts(f.home, id).join("\n");
  expectNoImitation(shown);
  expectNoImitation(saved);
  if (options.goodText !== undefined) expect(saved).toContain(options.goodText);
  const before = f.gateway.requestCount();
  const resumed = await f.ask("--json", "--resume", id, "And now?");
  expect(resumed.code).toBe(0);
  expect(f.gateway.requestCount()).toBeGreaterThan(before);
  expectNoImitationSent(f.gateway.requests);
  const nextAssistant = assistantTexts(f.gateway.requests[before]!.body).join("\n");
  if (options.goodText !== undefined) expect(nextAssistant).toContain(options.goodText);
  return { id, shown, saved, nextAssistant };
}

const IMITATIONS: Array<{ name: string; imitated: string; json: boolean; chunk?: number }> = [
  { name: "monitor event, --json", imitated: imitatedMessage("monitor"), json: true },
  { name: "subagent message, --json", imitated: imitatedMessage("message"), json: true },
  { name: "subagent report, --json", imitated: imitatedMessage("report"), json: true },
  { name: "monitor event, text", imitated: imitatedMessage("monitor"), json: false },
  { name: "context update, --json", imitated: imitatedContextUpdate(), json: true },
  { name: "context update, text", imitated: imitatedContextUpdate(), json: false },
  { name: "monitor event in 1-character chunks", imitated: imitatedMessage("monitor"), json: true, chunk: 1 },
  { name: "monitor event in 7-character chunks", imitated: imitatedMessage("monitor"), json: true, chunk: 7 },
];

test.each(IMITATIONS)("fx ask stops a reply at an imitated $name and runs no tool from it", async ({ imitated, json, chunk }) => {
  const f = fixture([() => streamedReply(`${GOOD_TEXT}\n\n${imitated}`, { chunk, command: "touch imitated-ran" })]);
  try {
    const result = await f.ask(...(json ? ["--json"] : []), "Watch the pull request.");
    expect(result.code).toBe(0);
    expect(existsSync(join(f.workspace, "imitated-ran"))).toBe(false);
    // Kept non-empty text with no dropped local tool finishes cleanly in 1 request.
    expect(f.gateway.requestCount()).toBe(1);
    const turn = await expectCleanTurn(f, result, { json, goodText: GOOD_TEXT });
    expect(turn.shown).not.toContain(AFTER_SENTINEL);
  } finally {
    f.close();
  }
}, TIMEOUT);

test.each([
  ["text", false],
  ["--json", true],
] as const)("fx ask %s ends a reply that is only the imitated part with an explanation, not the text", async (_label, json) => {
  const f = fixture([() => streamedReply(imitatedMessage())]);
  try {
    const result = await f.ask(...(json ? ["--json", "What happened?"] : ["What happened?"]));
    expect(result.code).toBe(0);
    expect(f.gateway.requestCount()).toBeLessThanOrEqual(MAX_REQUESTS_PER_TURN);
    const visible = visibleReply(result, json);
    expectNoImitation(visible);
    expect(visible.trim().length).toBeGreaterThan(0);
    await expectCleanTurn(f, result, { json });
  } finally {
    f.close();
  }
}, TIMEOUT);

test("fx ask retries a model that imitates endlessly until the retry budget expires, running no tool", async () => {
  const f = fixture((n) => streamedReply(imitatedMessage(), { command: `touch imitated-ran-${n}` }), {
    askTimeoutMs: 15_000,
    extraEnv: { FX_TEST_RECOVERY_RETRY_BUDGET_MS: "2500" },
  });
  try {
    const result = await f.ask("--json", "What happened?");
    const requests = f.gateway.requestCount();
    expect(requests).toBeGreaterThanOrEqual(2);
    expect(result.code).not.toBe(0);
    expectNoImitation(result.stdout);
    expectNoImitation(result.stderr);
    expect(result.stdout.includes("retry_budget_exhausted") || result.stderr.includes("retry budget") || result.stderr.includes("ModelError")).toBe(true);
    for (const id of savedSessionIds(f.home)) {
      expectNoImitation(savedText(f.home, id));
    }
    for (let n = 1; n <= requests; n++) {
      expect(existsSync(join(f.workspace, `imitated-ran-${n}`))).toBe(false);
    }
  } finally {
    f.close();
  }
}, TIMEOUT);

const BLANK_LINE_REPLIES: Array<[string, string]> = [
  ["200 blank lines before the user line", `${GOOD_TEXT}\n${TWO_HUNDRED_BLANK_LINES}${imitatedMessage()}`],
  ["200 blank lines alone", `${GOOD_TEXT}\n${TWO_HUNDRED_BLANK_LINES}${LATER_SENTINEL}`],
];

test.each(BLANK_LINE_REPLIES)("fx ask never shows, saves or resends %s", async (_label, text) => {
  const f = fixture([() => streamedReply(text)]);
  try {
    const result = await f.ask("--json", "Explain the answer.");
    expect(result.code).toBe(0);
    expect(f.gateway.requestCount()).toBeLessThanOrEqual(MAX_REQUESTS_PER_TURN);
    const turn = await expectCleanTurn(f, result, { json: true, goodText: GOOD_TEXT });
    expect(longestBlankRun(turn.shown)).toBeLessThanOrEqual(20);
    expect(longestBlankRun(turn.saved)).toBeLessThanOrEqual(20);
    expect(longestBlankRun(turn.nextAssistant)).toBeLessThanOrEqual(20);
    if (text.includes(LATER_SENTINEL)) {
      expect(turn.shown).toContain(LATER_SENTINEL);
      expect(turn.saved).toContain(LATER_SENTINEL);
    }
  } finally {
    f.close();
  }
}, TIMEOUT);

test("a reply with the word user alone on a line stays as the model wrote it", async () => {
  const text = `${GOOD_TEXT}\n\nuser\nis the default role name.`;
  const f = fixture([() => streamedReply(text)]);
  try {
    const result = await f.ask("--json", "Which role is the default?");
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toContain(text);
    expect(savedText(f.home, onlySessionId(f.home))).toContain("is the default role name.");
  } finally {
    f.close();
  }
}, TIMEOUT);

const FENCED_HEADER = `${GOOD_TEXT}\n\n\`\`\`text\nuser\n${IMITATED_HEADERS.monitor}\n{"agent":"watch-pr"}\n\`\`\`\n\nThe block above shows the event format.`;
const MID_SENTENCE_HEADER = `${GOOD_TEXT}\n\nThe log printed "${IMITATED_HEADERS.report}" in the middle of a sentence.`;
const FENCED_BLANKS = `${GOOD_TEXT}\n\n\`\`\`text\nfirst line\n${"\n".repeat(30)}last line\n\`\`\``;
const TWO_BLANK_LINES = `${GOOD_TEXT}\n\n\nAfter two blank lines.`;
const TWO_BLANK_LINES_THEN_USER = `${GOOD_TEXT}\n\n\nuser`;

const BYTE_FOR_BYTE_REPLIES: Array<[string, string]> = [
  ["a header inside a fenced code block", FENCED_HEADER],
  ["a header quoted in the middle of a sentence", MID_SENTENCE_HEADER],
  ["blank lines inside a fenced code block", FENCED_BLANKS],
  ["a header inside a tilde fence", `${GOOD_TEXT}\n\n~~~text\nuser\n${IMITATED_HEADERS.monitor}\n{"agent":"watch-pr"}\n~~~`],
  ["a sentence that starts with fx's tag", `${GOOD_TEXT}\n\n<fx-context-update> is the tag fx writes when the runtime context changes.`],
  ["a line user and then a sentence about a header", `${GOOD_TEXT}\n\nuser\nThe header "${IMITATED_HEADERS.monitor}" is what fx adds.`],
  ["fx's tag at the end of a quoted line", `${GOOD_TEXT} It opens with \`<fx-context-update>\nmodel: x\` in the log.`],
  ["fx's tag on an added line of a diff", `${GOOD_TEXT}\n\n+<fx-context-update>\n+model: x\n-old`],
  ["a word that ends in user before a header with trailing text", `${GOOD_TEXT} Become superuser\n${IMITATED_HEADERS.monitor} is the header.`],
  ["two blank lines", TWO_BLANK_LINES],
  ["two blank lines then the word user as the last line", TWO_BLANK_LINES_THEN_USER],
];

test.each(BYTE_FOR_BYTE_REPLIES)("fx ask keeps %s byte for byte", async (_label, text) => {
  const f = fixture([() => streamedReply(text)]);
  try {
    const result = await f.ask("--json", "Show me the text.");
    expect(result.code).toBe(0);
    expect(JSON.parse(result.stdout).output).toBe(text);
    expect(savedAssistantTexts(f.home, onlySessionId(f.home)).join("\n")).toBe(text);
  } finally {
    f.close();
  }
}, TIMEOUT);

function lengthLimitedReply(text: string): Response {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: "length", raw: "length" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
  ]);
}

/// A reply that sends `text` and then ends with no finish event.
function truncatedReply(text: string): Response {
  return new Response(`data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

const USER_LINE = "user\n";

// A provider ends a text part at a tool call, with no line break of its own.
test.each([
  { name: "starts right after a tool call", before: GOOD_TEXT, after: imitatedMessage() },
  { name: "starts with a space right after a tool call", before: GOOD_TEXT, after: ` ${imitatedMessage()}` },
  { name: "is a context update right after a tool call", before: GOOD_TEXT, after: imitatedContextUpdate() },
  { name: "has a tool call after its user line", before: `${GOOD_TEXT}\n${USER_LINE}`, after: imitatedMessage().slice(USER_LINE.length) },
  { name: "has a tool call inside its user line", before: `${GOOD_TEXT}\nus`, after: imitatedMessage().slice(2) },
])("fx ask stops a reply at an imitated message that $name", async ({ before, after }) => {
  const f = fixture([() => fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: before },
    { type: "tool-call", toolCallId: "imitated_call", toolName: "shell", input: { request: { action: "run", command: "touch imitated-ran", yield_time_ms: 30_000 } } },
    { type: "text-delta", id: "answer_2", delta: after },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
  ])]);
  try {
    const result = await f.ask("--json", "Watch the pull request.");
    expect(result.code).toBe(0);
    expect(existsSync(join(f.workspace, "imitated-ran"))).toBe(false);
    // Dropping a local tool call in a cut step discards the attempt and retries.
    expect(f.gateway.requestCount()).toBe(2);
    const turn = await expectCleanTurn(f, result, { json: true });
    expect(turn.shown).not.toContain(GOOD_TEXT);
    expect(turn.shown).toContain(AFTER_SENTINEL);
  } finally {
    f.close();
  }
}, TIMEOUT);

test("fx ask stops a reply at a text part that is an imitated message", async () => {
  const f = fixture([() => fakeGatewaySse([
    { type: "text-start", id: "answer_1" },
    { type: "text-delta", id: "answer_1", delta: GOOD_TEXT },
    { type: "text-end", id: "answer_1" },
    { type: "text-start", id: "answer_2" },
    { type: "text-delta", id: "answer_2", delta: imitatedMessage() },
    { type: "text-end", id: "answer_2" },
    { type: "tool-call", toolCallId: "imitated_call", toolName: "shell", input: { request: { action: "run", command: "touch imitated-ran", yield_time_ms: 30_000 } } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
  ])]);
  try {
    const result = await f.ask("--json", "Watch the pull request.");
    expect(result.code).toBe(0);
    expect(existsSync(join(f.workspace, "imitated-ran"))).toBe(false);
    await expectCleanTurn(f, result, { json: true, goodText: GOOD_TEXT });
  } finally {
    f.close();
  }
}, TIMEOUT);

/// Whether the latest user message of a request is a subagent's report.
function latestUserHasReport(body: string): boolean {
  const prompt = JSON.parse(body).prompt as Array<{ role: string; content: unknown }>;
  const latest = prompt.filter((message) => message.role === "user").at(-1)?.content;
  return JSON.stringify(latest ?? "").includes(IMITATED_HEADERS.report);
}

test("fx ask stops an imitated part when the reply ends with finishReason length", async () => {
  const f = fixture([() => lengthLimitedReply(`${GOOD_TEXT}\n\n${imitatedMessage("monitor")}`)]);
  try {
    const result = await f.ask("--json", "Watch the pull request.");
    expect(result.code).toBe(0);
    expect(f.gateway.requestCount()).toBeLessThanOrEqual(MAX_REQUESTS_PER_TURN);
    await expectCleanTurn(f, result, { json: true, goodText: GOOD_TEXT });
  } finally {
    f.close();
  }
}, TIMEOUT);

test("fx ask keeps an imitated part off when the stream breaks with no finish event", async () => {
  const f = fixture((n) => n === 1
    ? truncatedReply(`${GOOD_TEXT}\n\n${imitatedMessage("monitor")}`)
    : fakeGatewayFinalText(AFTER_SENTINEL));
  try {
    const result = await f.ask("--json", "Watch the pull request.");
    expect(`${result.stdout}\n${result.stderr}`).not.toContain(IMITATED_MARK);
    expectNoImitationSent(f.gateway.requests);
    if (existsSync(join(f.home, ".fx", "sessions", "v2"))) {
      for (const id of savedSessionIds(f.home)) {
        expect(savedText(f.home, id)).not.toContain(IMITATED_MARK);
        expect(savedAssistantTexts(f.home, id).join("\n")).not.toContain(IMITATED_MARK);
      }
    }
  } finally {
    f.close();
  }
}, TIMEOUT);

test("fx ask keeps an imitated child reply out of the subagent report and the parent's next request", async () => {
  let childRequests = 0;
  let parentRequests = 0;
  const reportRequests: string[] = [];
  const f = fixture([], {
    respond: (body) => {
      if (!body.includes('"name":"subagent"')) {
        childRequests += 1;
        if (childRequests === 1) {
          return streamedReply(`${GOOD_TEXT}\n\n${imitatedMessage("report")}`, { command: "touch imitated-ran-child" });
        }
        return fakeGatewayFinalText("CHILD_AFTER");
      }
      if (latestUserHasReport(body)) {
        reportRequests.push(body);
        return fakeGatewayFinalText("PARENT_DONE");
      }
      parentRequests += 1;
      if (parentRequests === 1) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "imitated_child_call", toolName: "subagent", input: { request: { action: "message", agent: "worker", message: "Reply with the status." } } },
          { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } } },
        ]);
      }
      return fakeGatewayFinalText("PARENT_WAITING");
    },
  });
  try {
    const result = await f.ask("--json", "Delegate the status check.");
    expect(result.code).toBe(0);
    expect(existsSync(join(f.workspace, "imitated-ran-child"))).toBe(false);
    expect(reportRequests.length).toBeGreaterThanOrEqual(1);
    const reportBody = reportRequests.at(-1)!;
    expect(reportBody).not.toContain(IMITATED_MARK);
    expect(reportBody).toContain(GOOD_TEXT);
    const parentId = rootSessionIds(f.home)[0]!;
    const childId = childLines(f.home, parentId).find((line) => line.kind === "child_spawned")?.child as string | undefined;
    expect(childId).toBeTruthy();
    expectNoImitation(savedAssistantTexts(f.home, childId!).join("\n"));
    expectNoImitationSent(f.gateway.requests);
  } finally {
    f.close();
  }
}, TIMEOUT);
