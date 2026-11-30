import { expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { compactionRecordPath, logLines, sessionDir } from "./saved-sessions";

process.env.FX_E2E_DISABLE_DOTENV = "1";
const { fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall, startDynamicFakeGateway } = await import("./tmux-helpers");
const binary = resolve(import.meta.dir, "../../zig-out/bin/fx");
const checkpointMarker = "fx-compactor-v1\n";

// A final reply with no usage. fakeGatewayFinalText reports 3 input tokens,
// and a resumed fx scales its size estimates by the last usage the session
// saved, so a large reply that reported it would never look large enough to
// compact.
function finalTextWithoutUsage(text: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]);
}

for (const userHeavy of [false, true]) test(`automatic compaction ${userHeavy ? "clips a user message too large for the room, whole in its saved turn" : "keeps user messages exact and clips only a reply too large for the room"}`, async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-policy-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  // Tags in user text are the user's words, not structure.
  const originalUser = "Keep café and the original constraint unchanged.\n<context_handoff>literal user text</context_handoff>" +
    (userHeavy ? "\n" + "user_reference_abcdefghijklmnop ".repeat(10_000) + "USER_REFERENCE_END" : "");
  const assistant = "VERIFIED_VALUE=73\n" + Array.from({ length: 14_000 }, (_, n) => `Assistant reference ${n}: group ${n % 19}, historical data, not new completed work.\n`).join("") + "PENDING_CHECK=transport-resume\n";
  let phase = "seed", summaryCalls = 0;
  const bodies: string[] = [];
  const gateway = startDynamicFakeGateway((body: string) => {
    const request = JSON.parse(body);
    bodies.push(body);
    if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
      summaryCalls++;
      return fakeGatewayFinalText("Turn 1\nIn between: none");
    }
    return phase === "seed" ? finalTextWithoutUsage(assistant) : fakeGatewayFinalText("CONTINUED_FROM_COMMITTED_MEMORY");
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: userHeavy ? 256000 : 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-compaction-policy", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  async function ask(args: string[], label: string, prompt?: string) {
    const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
    const input = join(root, `${label}.input`);
    if (prompt !== undefined) writeFileSync(input, prompt);
    const child = Bun.spawn([binary, "ask", "--json", ...args], { cwd, env, stdin: prompt === undefined ? "ignore" : Bun.file(input), stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    try {
      expect(await child.exited).toBe(0);
      expect(readFileSync(stderr, "utf8")).toBe("");
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  let passed = false;
  try {
    const seed = await ask([], "seed", originalUser);
    expect(summaryCalls).toBe(0);
    const seededRequest = JSON.parse(bodies[0]!);
    const seededUser = seededRequest.prompt.findLast((message: { role: string }) => message.role === "user");
    expect(seededUser.content[0].text).toBe(originalUser);
    const log = join(sessionDir(home, seed.session_id), "log.jsonl"), before = readFileSync(log);
    phase = "continue";
    const result = await ask(["--resume", seed.session_id, "Continue the saved task without losing its pending check."], "continue");
    expect(result.output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");
    // The turn is only a user message and a final reply, which both stay, so
    // there is nothing for the model to summarize.
    expect(summaryCalls).toBe(0);
    const checkpoints = logLines(home, seed.session_id).filter((line: any) => line.kind === "compacted");
    expect(checkpoints.length).toBe(1);
    const saved: string = (checkpoints[0] as any).data.summary;
    expect(saved.startsWith(checkpointMarker)).toBe(true);
    const payload = JSON.parse(saved.slice(checkpointMarker.length));
    expect(payload.turn_count).toBe(1);
    expect(payload.tool_count).toBe(0);
    expect(payload.entries).toEqual([]);
    expect(payload.turns).toHaveLength(1);
    expect(payload.turns[0].work).toBe("");
    const continued = JSON.parse(bodies.at(-1)!);
    const continuedText = JSON.stringify(continued.prompt);
    const shown = (text: string) => JSON.stringify(text).slice(1, -1);
    expect(continuedText).toContain("<compacted_conversation>");
    // The reply alone outgrows the room, so only it keeps its start and end,
    // where its results are.
    const final: string = payload.turns[0].final;
    expect(final.length).toBeLessThan(assistant.length);
    expect(final.startsWith("VERIFIED_VALUE=73\n")).toBe(true);
    expect(final.trimEnd().endsWith("PENDING_CHECK=transport-resume")).toBe(true);
    expect(final).toContain(" bytes left out here; the whole text is saved in M1]");
    expect(continuedText).toContain(shown(`Assistant 1, final reply:\n${final}\n`));
    expect(continuedText.length).toBeLessThan(assistant.length / 2);
    if (userHeavy) {
      // Too large for the room as well: the user message keeps its start and end.
      const kept: string = payload.turns[0].users[0];
      expect(kept.length).toBeLessThan(originalUser.length);
      expect(kept.startsWith("Keep café and the original constraint unchanged.\n<context_handoff>literal user text</context_handoff>")).toBe(true);
      expect(kept.endsWith("USER_REFERENCE_END")).toBe(true);
      expect(kept).toContain(" bytes left out here; the whole text is saved in M1]");
      expect(continuedText).toContain(shown(`User 1:\n${kept}\n`));
    } else {
      expect(payload.turns[0].users).toEqual([originalUser]);
      expect(continuedText).toContain(shown(`User 1:\n${originalUser}\n`));
    }
    expect(continuedText).toContain("Saved word for word: turn M1.");
    expect(continuedText).not.toContain("Assistant reference 7000:");
    // Either way the whole turn is saved word for word as M1.
    const record = readFileSync(compactionRecordPath(home, seed.session_id, "compacted-M1.txt")!, "utf8");
    expect(record).toContain(`User 1:\n${originalUser}\n`);
    expect(record).toContain("Assistant reference 7000:");
    expect(record).toContain("PENDING_CHECK=transport-resume");
    expect(continuedText.split("Continue the saved task without losing its pending check.").length - 1).toBe(1);
    const reopened = await ask(["--resume", seed.session_id, "Continue after this fresh process restart."], "reopen");
    expect(reopened.output).toBe("CONTINUED_FROM_COMMITTED_MEMORY");
    expect(summaryCalls).toBe(0);
    expect(bodies.at(-1)).toContain("VERIFIED_VALUE=73");
    expect(bodies.at(-1)).toContain("<compacted_conversation>");
    expect(bodies.at(-1)).not.toContain(checkpointMarker.trim());
    expect(readFileSync(log).subarray(0, before.length).equals(before)).toBe(true);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else { writeFileSync(join(root, "requests.json"), JSON.stringify(bodies, null, 2)); console.error(`compaction evidence retained: ${root}`); }
  }
}, 90_000);

// The toolbox menu a conversation sent first stays its menu, byte for byte,
// across every compaction: providers that bind reasoning to the instructions
// drop the kept turns' reasoning when it changes, and the request a turn built
// before the compaction holds it (tests/tla/toolbox/Toolbox.tla MenuFixed).
const TOOLBOX_MENU = "Skills, MCP servers, and tools you can use through the toolbox tool";
const BIG_REPLY = Array.from({ length: 14_000 }, (_, n) => `Reference line ${n}: earlier detail kept only by the summary.\n`).join("");

type Script = (request: any, raw: string, phase: string) => Response;

async function toolboxRun(model: string, label: string, phases: { phase: string; prompt: string; resume: boolean; env?: Record<string, string>; before?: (home: string) => void }[], script: Script, exitCode = 0) {
  const root = mkdtempSync(join(tmpdir(), "fx-toolbox-menu-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(cwd, "notes.txt"), "TOOLBOX_MENU_NOTES\n");
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  const agentBodies: string[] = [];
  let phase = "";
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw);
    const summary = request.tools?.length === 0 && request.toolChoice?.type === "none";
    if (!summary) agentBodies.push(raw);
    return script(request, raw, summary ? "summary" : phase);
  }, { models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 128000, max_tokens: 8192 }] });
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-toolbox-menu", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let sessionId = "";
  const outputs: string[] = [];
  const errors: (string | undefined)[] = [];
  let passed = false;
  try {
    for (const step of phases) {
      step.before?.(home);
      phase = step.phase;
      const out = join(root, `${step.phase}.stdout`), err = join(root, `${step.phase}.stderr`);
      const args = ["ask", "--json", "--full-access", ...(step.resume ? ["--resume", sessionId] : []), step.prompt];
      const child = Bun.spawn([binary, ...args], { cwd, env: { ...env, ...step.env }, stdin: "ignore", stdout: Bun.file(out), stderr: Bun.file(err) });
      const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
      try { expect(await child.exited).toBe(exitCode); } finally { clearTimeout(timer); }
      const answer = JSON.parse(readFileSync(out, "utf8"));
      outputs.push(answer.output);
      errors.push(answer.error);
      if (!step.resume) sessionId = answer.session_id;
    }
    const menus = agentBodies.map((raw) => {
      const request = JSON.parse(raw);
      const found = request.prompt.find((message: any) => message.role === "system" && typeof message.content === "string" && message.content.startsWith(TOOLBOX_MENU));
      return found?.content ?? null;
    });
    const result = { home, sessionId, bodies: agentBodies, menus, outputs, errors, compactions: logLines(home, sessionId).filter((line: any) => line.kind === "compacted").length };
    passed = true;
    return result;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else { writeFileSync(join(root, "requests.json"), JSON.stringify(agentBodies.map((raw) => JSON.parse(raw)), null, 1)); console.error(`toolbox menu evidence retained (${label}): ${root}`); }
  }
}

function expectMenuKept(run: { bodies: string[]; menus: (string | null)[] }) {
  // A NUL in a request is fx sending memory it no longer holds.
  for (const [index, raw] of run.bodies.entries()) expect({ index, nul: raw.includes("\\u0000") }).toEqual({ index, nul: false });
  expect(run.menus[0]).toBeString();
  for (const [index, menu] of run.menus.entries()) expect({ index, same: menu === run.menus[0] }).toEqual({ index, same: true });
}

for (const model of ["anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "fixture/compaction"]) test(`automatic compaction keeps the toolbox menu the conversation sent first (${model})`, async () => {
  const run = await toolboxRun(model, `automatic ${model}`, [
    { phase: "seed", prompt: "Start the work.", resume: false },
    { phase: "continue", prompt: "Continue the work.", resume: true },
    { phase: "after", prompt: "One more turn.", resume: true },
  ], (_request, _raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Turn 1\nIn between: none");
    return phase === "seed" ? finalTextWithoutUsage(`SEED_DONE\n${BIG_REPLY}`) : fakeGatewayFinalText(`${phase.toUpperCase()}_DONE`);
  });
  expect(run.compactions).toBe(1);
  // Claude 4.6 and later and GPT-6 and later first ask the provider for its
  // compaction block with the request the turn was about to send, so with its
  // menu too. This fake answers with text, and fx's own summary follows.
  const providerRequests = run.bodies.filter((raw) => {
    const body = JSON.parse(raw);
    return body.providerOptions?.anthropic?.compaction !== undefined || body.providerOptions?.openai?.compactionTrigger === true;
  }).length;
  expect(providerRequests).toBe(model.startsWith("fixture/") ? 0 : 1);
  expect(run.bodies.length).toBe(3 + providerRequests);
  expectMenuKept(run);
}, 120_000);

test("two automatic compactions in one session keep the toolbox menu the conversation sent first", async () => {
  const run = await toolboxRun("fixture/compaction", "two compactions", [
    { phase: "seed", prompt: "Start the work.", resume: false },
    { phase: "grow", prompt: "Add more detail.", resume: true },
    { phase: "after", prompt: "One more turn.", resume: true },
  ], (_request, _raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Turn 1\nIn between: none");
    return phase === "after" ? fakeGatewayFinalText("AFTER_DONE") : finalTextWithoutUsage(`${phase.toUpperCase()}_DONE\n${BIG_REPLY}`);
  });
  expect(run.compactions).toBe(2);
  expectMenuKept(run);
}, 120_000);

// How a toolbox change note opens (src/core/tooling/toolbox.zig renderChangeNote).
const TOOLBOX_CHANGE_NOTE = "The toolbox now holds something other than the toolbox menu above lists.";

function writeProfileSkill(home: string, name: string) {
  const dir = join(home, ".fx", "skills", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: The ${name} steps.\n---\n\n# ${name}\n`);
}

// The compaction saves the menu with its summary, so a resume after it sends
// that menu and notes a skill added since, as one process would
// (tests/tla/toolbox/Toolbox.tla MenuFixed and Informed).
test("a resume after a compaction sends the toolbox menu the conversation sent first and notes a skill added since", async () => {
  const run = await toolboxRun("fixture/compaction", "resume after compaction", [
    { phase: "seed", prompt: "Start the work.", resume: false },
    { phase: "continue", prompt: "Continue the work.", resume: true },
    { phase: "after", prompt: "One more turn.", resume: true, before: (home) => writeProfileSkill(home, "menu-added") },
    { phase: "last", prompt: "Last turn.", resume: true },
  ], (_request, _raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Turn 1\nIn between: none");
    return phase === "seed" ? finalTextWithoutUsage(`SEED_DONE\n${BIG_REPLY}`) : fakeGatewayFinalText(`${phase.toUpperCase()}_DONE`);
  });
  expect(run.compactions).toBe(1);
  expect(run.bodies.length).toBe(4);
  expectMenuKept(run);
  expect(run.bodies[0]).not.toContain("menu-added");
  const noted = JSON.stringify(JSON.parse(run.bodies[2]!).prompt.at(-1));
  expect(noted).toContain(TOOLBOX_CHANGE_NOTE);
  expect(noted).toContain("menu-added");
  expect(run.bodies[3]!.split(TOOLBOX_CHANGE_NOTE).length - 1).toBe(1);
}, 120_000);

test("overflow recovery in the middle of a turn keeps the toolbox menu the conversation sent first", async () => {
  let attempt = 0;
  const run = await toolboxRun("fixture/compaction", "overflow", [
    { phase: "seed", prompt: "Read notes.txt and reply.", resume: false },
    { phase: "overflow", prompt: "Continue.", resume: true },
  ], (_request, raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Facts:\nF1: the earlier turn read notes.txt.");
    if (phase === "seed") return raw.includes('"seed-read"') ? fakeGatewayFinalText("SEED_DONE") : fakeGatewayToolCall("seed-read", "read_file", { path: "notes.txt" });
    attempt += 1;
    // The provider refuses the turn's first request for its size, so fx
    // compacts in the middle of the turn and sends it again.
    if (attempt === 1) return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 128000 tokens. The request exceeds the context window." } }, { status: 400 });
    return fakeGatewayFinalText("OVERFLOW_RECOVERED");
  });
  expect(run.compactions).toBe(1);
  expect(attempt).toBe(2);
  expectMenuKept(run);
}, 120_000);

// A tool call's arguments stay in the conversation, so one larger than the
// model's whole window leaves only compaction, whose request clips them to
// fit. That compaction folds the turn's own call, which the session log
// keeps (tests/tla/session/TurnStream.tla LogKeepsCutResults), and the turn
// ends either way.
for (const refuseFirst of [false, true]) test(`automatic compaction clips a tool call argument larger than the context window${refuseFirst ? " after the provider refuses the first compaction request" : ""}`, async () => {
  const content = "BIG_ARGUMENT_START\n" + "x".repeat(1_000_000) + "\nBIG_ARGUMENT_END";
  const summaries: string[] = [];
  let agentRequests = 0;
  const run = await toolboxRun("fixture/compaction", `big argument${refuseFirst ? " refused" : ""}`, [
    { phase: "seed", prompt: "Write big.txt.", resume: false },
  ], (_request, raw, phase) => {
    if (phase === "summary") {
      summaries.push(raw);
      if (refuseFirst && summaries.length === 1) return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 128000 tokens. The request exceeds the context window." } }, { status: 400 });
      return fakeGatewayFinalText("Turn 1\nIn between: none");
    }
    agentRequests += 1;
    return agentRequests === 1 ? fakeGatewayToolCall("big-write", "write_file", { path: "big.txt", content }) : fakeGatewayFinalText("BIG_ARGUMENT_DONE");
  });
  expect(run.outputs).toEqual(["BIG_ARGUMENT_DONE"]);
  expect(run.compactions).toBe(1);
  // A refused compaction request is sent again; the one accepted keeps the
  // argument's start and end around a note saying what it left out.
  expect(summaries.length).toBe(refuseFirst ? 2 : 1);
  const accepted = summaries.at(-1)!;
  expect(accepted.length).toBeLessThan(content.length / 2);
  expect(accepted).toContain("bytes left out here");
  expect(accepted).toContain("BIG_ARGUMENT_START");
  expect(accepted).toContain("BIG_ARGUMENT_END");
  // The request after the compaction no longer carries the argument.
  expect(run.bodies.length).toBe(2);
  expect(run.bodies.at(-1)!.length).toBeLessThan(100_000);
  expect(run.bodies.at(-1)!).not.toContain("x".repeat(10_000));
  expectMenuKept(run);
}, 120_000);

// A provider can count more tokens than fx's estimate, and then refuses a
// compaction request fx thought would fit. fx writes the turns out again,
// smaller, and the turn goes on. Each family words the refusal its own way.
const tooLongRefusals: Record<string, object> = {
  "openai/gpt-6.1-sol": { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 128000 tokens. The request exceeds the context window." },
  "anthropic/claude-sonnet-5.5": { type: "invalid_request_error", message: "prompt is too long: 140000 tokens > 128000 maximum" },
};
for (const [model, refusal] of Object.entries(tooLongRefusals)) test(`a compaction request the provider refuses as too long is sent again smaller (${model})`, async () => {
  const content = "x".repeat(1_000_000);
  const summaries: number[] = [];
  let agentRequests = 0;
  const run = await toolboxRun(model, `too long ${model}`, [
    { phase: "seed", prompt: "Write big.txt.", resume: false },
  ], (_request, raw, phase) => {
    if (phase === "summary") {
      summaries.push(raw.length);
      if (raw.length > 200_000) return Response.json({ error: refusal }, { status: 400 });
      return fakeGatewayFinalText("Turn 1\nIn between: none");
    }
    agentRequests += 1;
    return agentRequests === 1 ? fakeGatewayToolCall("big-write", "write_file", { path: "big.txt", content }) : fakeGatewayFinalText("TOO_LONG_RECOVERED");
  });
  expect(run.outputs).toEqual(["TOO_LONG_RECOVERED"]);
  expect(run.compactions).toBe(1);
  // The refused request is followed by a smaller one that fits.
  expect(summaries.filter((bytes) => bytes > 200_000).length).toBeGreaterThan(0);
  expect(summaries.at(-1)!).toBeLessThanOrEqual(200_000);
  expect(run.bodies.at(-1)!).not.toContain("x".repeat(10_000));
}, 120_000);

// The smaller requests are bounded: a provider that refuses every compaction
// request as too long ends the turn after three of them, each sent to the
// conversation's model and then the fallback. A refusal for another reason
// is not retried smaller.
const boundCases: [string, object, number][] = [
  ["too long every time", tooLongRefusals["openai/gpt-6.1-sol"], 8],
  ["refused for another reason", { type: "invalid_request_error", message: "invalid tool schema" }, 2],
];
for (const [label, refusal, requests] of boundCases) test(`a compaction request ${label} ends the turn after ${requests} requests`, async () => {
  const content = "x".repeat(1_000_000);
  const summaries: number[] = [];
  let agentRequests = 0;
  const run = await toolboxRun("openai/gpt-6.1-sol", label, [
    { phase: "seed", prompt: "Write big.txt.", resume: false },
  ], (_request, raw, phase) => {
    if (phase === "summary") {
      summaries.push(raw.length);
      return Response.json({ error: refusal }, { status: 400 });
    }
    agentRequests += 1;
    return agentRequests === 1 ? fakeGatewayToolCall("big-write", "write_file", { path: "big.txt", content }) : fakeGatewayFinalText("NOT_REACHED");
  }, 1);
  expect(run.errors).toEqual(["ModelFailed"]);
  expect(summaries.length).toBe(requests);
  expect(run.compactions).toBe(0);
}, 120_000);
