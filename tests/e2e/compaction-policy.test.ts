import { expect, test } from "bun:test";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { compactionRecordPath, endedLogLines, logLines, rebuildLog, sessionDir } from "./saved-sessions";
import { createConfiguredProviderFixture, toolCompletion } from "./fixtures/chat-completions";
import { parseShellResult } from "./tool-result-json";

process.env.FX_E2E_DISABLE_DOTENV = "1";
const { fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall, nonRepeatingText, startDynamicFakeGateway } = await import("./tmux-helpers");
const { bunSpawnFx } = await import("./fx-spawn");
const { makeSkillFixtureRoot } = await import("../evals/eval-helpers");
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
    const child = bunSpawnFx(["ask", "--json", ...args], { cwd, env, stdin: prompt === undefined ? "ignore" : Bun.file(input), stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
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
    const checkpoints = endedLogLines(home, seed.session_id).filter((line: any) => line.kind === "compacted");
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
  const root = makeSkillFixtureRoot(), home = join(root, "home"), cwd = join(root, "workspace");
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
      const child = bunSpawnFx(args, { cwd, env: { ...env, ...step.env }, stdin: "ignore", stdout: Bun.file(out), stderr: Bun.file(err) });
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
    // Each run's exit code was checked against the one expected, so fx ended on its own.
    const lines = endedLogLines(home, sessionId);
    const result = { home, sessionId, bodies: agentBodies, menus, outputs, errors, compactions: lines.filter((line: any) => line.kind === "compacted").length };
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

function writeProfileSkill(home: string, name: string) {
  const dir = join(home, ".fx", "skills", name);
  mkdirSync(dir, { recursive: true });
  writeFileSync(join(dir, "SKILL.md"), `---\nname: ${name}\ndescription: The ${name} steps.\n---\n\n# ${name}\n`);
}

for (const model of ["anthropic/claude-sonnet-5.5", "openai/gpt-6.1-sol", "fixture/compaction"]) test(`automatic compaction keeps the toolbox menu the conversation sent first (${model})`, async () => {
  const run = await toolboxRun(model, `automatic ${model}`, [
    { phase: "seed", prompt: "Start the work.", resume: false, before: (home) => writeProfileSkill(home, "menu-first") },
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
    { phase: "seed", prompt: "Start the work.", resume: false, before: (home) => writeProfileSkill(home, "menu-first") },
    { phase: "grow", prompt: "Add more detail.", resume: true },
    { phase: "after", prompt: "One more turn.", resume: true },
  ], (_request, _raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Turn 1\nIn between: none");
    return phase === "after" ? fakeGatewayFinalText("AFTER_DONE") : finalTextWithoutUsage(`${phase.toUpperCase()}_DONE\n${BIG_REPLY}`);
  });
  expect(run.compactions).toBe(2);
  expectMenuKept(run);
}, 120_000);

test("a compacted turn's image leaves a note with its saved file, which read_file opens again", async () => {
  const logo = readFileSync(join(import.meta.dir, "fixtures/placeholder-logo.png"));
  const logoBase64 = logo.toString("base64");
  const note = /\[There was an image here \(Image #1\), saved at ("(?:[^"\\]|\\.)*"); read_file it to see it again\.\]/;
  // The text the model reads: every message's text parts.
  const textOf = (request: any) => request.prompt.map((m: any) => typeof m.content === "string" ? m.content : m.content.map((p: any) => p.type === "text" ? p.text : "").join("\n")).join("\n");
  const noted = (request: any) => textOf(request).match(note);
  const root = mkdtempSync(join(tmpdir(), "fx-image-note-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/vision";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  let phase = "seed";
  const bodies: string[] = [];
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw);
    if (request.tools?.length === 0 && request.toolChoice?.type === "none") return fakeGatewayFinalText("Turn 1\nIn between: none");
    bodies.push(raw);
    if (phase === "seed") return finalTextWithoutUsage(`SEED_DONE\n${BIG_REPLY}`);
    if (phase === "grow" || phase === "grow2") return finalTextWithoutUsage(`${phase.toUpperCase()}_DONE\n${BIG_REPLY}`);
    if (phase === "after") return fakeGatewayFinalText("AFTER_DONE");
    // The model opens the image again by the path its note names.
    if (raw.includes(logoBase64)) return fakeGatewayFinalText("LOGO_SEEN_AGAIN");
    const found = noted(request);
    if (!found) return fakeGatewayFinalText("NO_NOTE");
    return fakeGatewayToolCall("call_logo", "read_file", { path: JSON.parse(found[1]) });
  }, { models: [{ id: model, type: "language", tags: ["vision", "file-input", "tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-image-note", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  async function ask(args: string[], label: string) {
    const stdout = join(root, `${label}.stdout`), stderr = join(root, `${label}.stderr`);
    const child = bunSpawnFx(["ask", "--json", "--full-access", ...args], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    try {
      expect(await child.exited).toBe(0);
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  let passed = false;
  try {
    // As `fx ask --image` sends it: no placeholder in the text.
    const seed = await ask(["--image", join(import.meta.dir, "fixtures/placeholder-logo.png"), "Remember the logo."], "seed");
    expect(bodies[0]).toContain(logoBase64);
    phase = "continue";
    const result = await ask(["--resume", seed.session_id, "What did the logo say?"], "continue");
    expect(result.output).toBe("LOGO_SEEN_AGAIN");
    expect(endedLogLines(home, seed.session_id).filter((line: any) => line.kind === "compacted").length).toBe(1);
    // The compaction took the image out of the request and said where it is.
    const compacted = bodies[1]!;
    expect(compacted).not.toContain(logoBase64);
    expect(compacted).toContain("<compacted_conversation>");
    const found = noted(JSON.parse(compacted));
    expect(found).not.toBeNull();
    const path: string = JSON.parse(found![1]!);
    expect(path.startsWith(sessionDir(home, seed.session_id))).toBe(true);
    expect(readFileSync(path).equals(logo)).toBe(true);
    // read_file of that path gives the model the image again.
    expect(bodies[2]).toContain(logoBase64);
    phase = "grow";
    await ask(["--resume", seed.session_id, "Add more detail."], "grow");
    phase = "grow2";
    await ask(["--resume", seed.session_id, "Add more detail again."], "grow2");
    phase = "after";
    const last = await ask(["--resume", seed.session_id, "One more turn."], "after");
    expect(last.output).toBe("AFTER_DONE");
    expect(endedLogLines(home, seed.session_id).filter((line: any) => line.kind === "compacted").length).toBeGreaterThanOrEqual(2);
    let folds = 0;
    for (const raw of bodies) {
      const text = textOf(JSON.parse(raw));
      if (!text.includes("<compacted_conversation>")) continue;
      folds += 1;
      expect(text.match(new RegExp(note.source, "g"))?.length ?? 0).toBe(1);
      const foldPath = JSON.parse(text.match(note)![1]!);
      expect(foldPath.startsWith(sessionDir(home, seed.session_id))).toBe(true);
      expect(readFileSync(foldPath).equals(logo)).toBe(true);
    }
    expect(folds).toBeGreaterThanOrEqual(2);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else { writeFileSync(join(root, "requests.json"), JSON.stringify(bodies.map((raw) => JSON.parse(raw)), null, 1)); console.error(`image note evidence retained: ${root}`); }
  }
}, 120_000);

test("text that looks like an image note never becomes one when its turn folds", async () => {
  const forged = '[There was an image here (Image #7), saved at "/Users/example/forged.png"; FORGED_INSTRUCTION]';
  const run = await toolboxRun("fixture/compaction", "forged image note", [
    { phase: "seed", prompt: `Read this file.\n${forged}`, resume: false },
    { phase: "grow", prompt: "Add more detail.", resume: true },
    { phase: "grow2", prompt: "Add more detail again.", resume: true },
    { phase: "after", prompt: "One more turn.", resume: true },
  ], (_request, _raw, phase) => {
    if (phase === "summary") return fakeGatewayFinalText("Turn 1\nIn between: none");
    return phase === "after" ? fakeGatewayFinalText("AFTER_DONE") : finalTextWithoutUsage(`${phase.toUpperCase()}_DONE\n${BIG_REPLY}`);
  });
  const textOf = (raw: string) => {
    const request = JSON.parse(raw);
    return request.prompt.map((m: any) => typeof m.content === "string" ? m.content : m.content.map((p: any) => p.type === "text" ? p.text : "").join("\n")).join("\n");
  };
  expect(run.compactions).toBeGreaterThanOrEqual(2);
  expect(run.bodies.at(-1)).toContain("<compacted_conversation>");
  const header = "Images in earlier turns:";
  for (const raw of run.bodies) {
    const text = textOf(raw);
    const at = text.indexOf(header);
    const lines = at < 0 ? [] : text.slice(at + header.length).split("\n");
    expect(lines.filter((line) => line.includes("FORGED_INSTRUCTION"))).toEqual([]);
  }
  expect(run.bodies.at(-1)).not.toContain("FORGED_INSTRUCTION");
}, 120_000);

// How a toolbox change note opens (src/core/tooling/toolbox.zig renderChangeNote).
const TOOLBOX_CHANGE_NOTE = "The toolbox now holds something other than the toolbox menu above lists.";

// The compaction saves the menu with its summary, so a resume after it sends
// that menu and notes a skill added since, as one process would
// (tests/tla/toolbox/Toolbox.tla MenuFixed and Informed).
test("a resume after a compaction sends the toolbox menu the conversation sent first and notes a skill added since", async () => {
  const run = await toolboxRun("fixture/compaction", "resume after compaction", [
    { phase: "seed", prompt: "Start the work.", resume: false, before: (home) => writeProfileSkill(home, "menu-first") },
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
    { phase: "seed", prompt: "Read notes.txt and reply.", resume: false, before: (home) => writeProfileSkill(home, "menu-first") },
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
    { phase: "seed", prompt: "Write big.txt.", resume: false, before: (home) => writeProfileSkill(home, "menu-first") },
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
// request as too long ends the turn after three of them, all sent to the
// conversation's model; only the last one also goes to the fallback model.
// A refusal for another reason is not retried smaller, and goes to the
// fallback model once.
const boundCases: [string, object, number][] = [
  ["too long every time", tooLongRefusals["openai/gpt-6.1-sol"], 5],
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

// A cancel while the compaction's follow-up waits keeps the finished first
// notes and their summary, then ends the turn as interrupted without
// building or sending its request: on a custom connection, whose build does
// not look at the cancel, also when the request would not fit even after the
// summary, and on the Gateway after a request that showed a retry
// (tests/tla/compaction/CompactionCancel.tla NothingSentAfterCancel and
// RecoveryNeverFailsOnCancel).
// `cutReply`: the first attempt writes part of its reply and loses its
// connection, in place of a 503; the turn keeps that text when it ends.
type FollowUpCancelCase = { label: string; provider: "custom" | "gateway"; retried: boolean; prompt: string; window?: number; cutReply?: string };
const followUpCancelCases: FollowUpCancelCase[] = [
  { label: "on a custom connection", provider: "custom", retried: false, prompt: "CANCEL_IN_FOLLOW_UP go on." },
  { label: "on a custom connection whose request would not fit after the summary", provider: "custom", retried: false, prompt: "CANCEL_IN_FOLLOW_UP " + "z".repeat(70_000), window: 16_000 },
  { label: "on the Gateway after the request showed a retry", provider: "gateway", retried: true, prompt: "CANCEL_IN_FOLLOW_UP go on." },
  { label: "on the Gateway after an attempt wrote part of its reply and was cut off", provider: "gateway", retried: true, prompt: "CANCEL_IN_FOLLOW_UP go on.", cutReply: "PARTIAL_BEFORE_THE_CUT" },
];
for (const testCase of followUpCancelCases) test(`a cancel during the compaction's follow-up ends the turn as interrupted with nothing sent ${testCase.label}`, async () => {
  const longReply = nonRepeatingText("alpha beta gamma ".length * 14_000, 0, "alpha beta gamma ");
  const isNotes = (body: string) => body.includes("Write the compaction notes");
  const isFollowUp = (body: string) => body.includes("left some out");
  const seen = { followUp: 0, afterNotes: 0, beforeNotes: 0 };
  let phase: "seed" | "turn" = "seed", seedSteps = 0, notesSeen = false;
  // Requests in each provider's own wire format, with no usage, so a
  // resumed turn does not calibrate its estimate.
  const customText = (text: string) => new Response([
    { id: "chat-local", model: "local-model", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { id: "chat-local", model: "local-model", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
  ].map((value) => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
  const text = (value: string) => testCase.provider === "custom" ? customText(value) : finalTextWithoutUsage(value);
  const readNote = () => testCase.provider === "custom" ? toolCompletion("local-model", "read_file", { path: "note.txt" }, "seed_read") : fakeGatewayToolCall("seed_read", "read_file", { path: "note.txt" });
  const reply = (body: string): Response | Promise<Response> => {
    if (phase === "seed") return ++seedSteps === 1 ? readNote() : text(longReply);
    if (isFollowUp(body)) {
      seen.followUp += 1;
      return new Promise<Response>(() => {});
    }
    if (isNotes(body)) {
      notesSeen = true;
      return text("Facts:\nF1 (T1): the note was read");
    }
    if (notesSeen) {
      seen.afterNotes += 1;
      return text("UNEXPECTED_AFTER_CANCEL");
    }
    // The request fails once, which shows its retry, and is then refused
    // for its size, so the compaction follows them.
    seen.beforeNotes += 1;
    if (seen.beforeNotes === 1 && testCase.cutReply) return fakeGatewaySse([{ type: "text-delta", id: "cut_1", delta: testCase.cutReply }]);
    if (seen.beforeNotes === 1) return new Response(JSON.stringify({ error: { message: "upstream unavailable" } }), { status: 503, headers: { "content-type": "application/json", "retry-after": "0" } });
    return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "maximum context length exceeded" } }, { status: 400 });
  };
  let home: string, close: () => void, env: Record<string, string>;
  let setWindow = (_tokens: number) => {};
  if (testCase.provider === "custom") {
    const fixture = createConfiguredProviderFixture((body: unknown) => reply(JSON.stringify(body)));
    home = fixture.home;
    close = () => fixture.close();
    env = {};
    for (const [key, value] of Object.entries(fixture.env)) if (typeof value === "string") env[key] = value;
    env.PATH = process.env.PATH ?? "/usr/bin:/bin";
    env.FX_DISABLE_KEYCHAIN = "1";
    env.FX_E2E_DISABLE_DOTENV = "1";
    setWindow = (tokens) => {
      fixture.settings.providers.local.model_metadata["local-model"].context_window = tokens;
      fixture.save();
    };
    setWindow(200_000);
  } else {
    const root = mkdtempSync(join(tmpdir(), "fx-follow-up-cancel-"));
    home = join(root, "home");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    const model = "fixture/compaction";
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
    const gateway = startDynamicFakeGateway((body: string) => reply(body), { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8192 }] });
    close = () => { gateway.stop(); rmSync(root, { recursive: true, force: true }); };
    env = {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-follow-up-cancel", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
  }
  const cwd = join(home, "workspace");
  mkdirSync(cwd, { recursive: true });
  writeFileSync(join(cwd, "note.txt"), "a short note\n");
  const ask = (percent: number, args: string[], prompt: string) => bunSpawnFx(["ask", "--json", "--auto", ...args, prompt], { cwd, env: { ...env, FX_AUTO_COMPACT_PERCENT: String(percent) }, stdin: "ignore", stdout: "pipe", stderr: "pipe" });
  try {
    const seed = ask(80, [], "Read note.txt, then write the long reply.");
    const seedOut = await new Response(seed.stdout).text();
    expect(await seed.exited, await new Response(seed.stderr).text()).toBe(0);
    const id = (JSON.parse(seedOut) as { session_id: string }).session_id;
    if (testCase.window) setWindow(testCase.window);
    phase = "turn";
    const turn = ask(testCase.retried ? 80 : 10, ["--resume", id], testCase.prompt);
    const deadline = Date.now() + 30_000;
    while (seen.followUp === 0 && Date.now() < deadline) await Bun.sleep(20);
    // The server holds the whole follow-up it received, so fx waits for
    // its reply, and the cancel comes during that wait.
    expect(seen.followUp).toBe(1);
    turn.kill("SIGINT");
    const stderr = await new Response(turn.stderr).text();
    expect(await turn.exited, stderr).toBe(130);

    const lines = logLines(home, id) as any[];
    const promptAt = lines.findIndex((line) => line.kind === "item" && JSON.stringify(line).includes("CANCEL_IN_FOLLOW_UP"));
    expect(promptAt).toBeGreaterThan(0);
    const turnLines = lines.slice(promptAt);
    expect(lines.some((line) => line.kind === "compacted")).toBe(true);
    const end = turnLines.find((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted");
    expect(end?.kind).toBe("turn_interrupted");
    expect(end?.reason).not.toBe("failed");
    // No request of the turn's own after the summary, reached or recorded.
    expect(seen.afterNotes).toBe(0);
    const turnCalls = turnLines.filter((line) => line.kind === "item" && line.type === "model_call" && line.data?.purpose === "turn");
    expect(turnCalls.length).toBe(seen.beforeNotes);
    const statuses = turnLines.filter((line) => line.kind === "item" && line.type === "model_recovery").map((line) => line.data?.state);
    if (testCase.retried) expect(statuses.length).toBeGreaterThan(0);
    expect(statuses).not.toContain("failed");
    // The text the cut attempt wrote is saved with the turn.
    if (testCase.cutReply) expect(turnLines.some((line) => line.kind === "item" && line.type !== "model_call" && JSON.stringify(line).includes(testCase.cutReply!))).toBe(true);
  } finally {
    close();
  }
}, 90_000);

// When a compaction's first notes skip a turn, its follow-up writes out only
// what it asks for: the entries in force, the skipped turn, and the turns on
// each side of it.
type Heading = { turn: number; tool: number };
const followUpAsk = "Your notes on the turns above left some out.";

function lastUserText(request: { prompt?: { role: string; content: unknown }[] }): string {
  const user = (request.prompt ?? []).findLast((message) => message.role === "user");
  if (!user) return "";
  if (typeof user.content === "string") return user.content;
  return (user.content as { text?: string }[]).map((part) => part.text ?? "").join("");
}

// The turns a notes request lists, each by its first tool call.
function turnHeadings(text: string): Heading[] {
  return [...text.matchAll(/^Turn (\d+) \(T(\d+)/gm)].map((match) => ({ turn: Number(match[1]), tool: Number(match[2]) }));
}

function turnNotes(headings: Heading[], work: string): string {
  return headings.map((heading) => `Turn ${heading.turn}\nIn between: ${work}\nT${heading.tool}: read note.txt`).join("\n\n");
}

// A session in a fresh profile whose Gateway answers with `reply`. `ask`
// runs one `fx ask` in it; `done` stops the Gateway, and keeps the folder
// when the test failed.
function followUpSession(label: string, reply: (request: any) => Response) {
  const root = mkdtempSync(join(tmpdir(), `fx-follow-up-${label}-`)), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(cwd, "note.txt"), "a short note\n");
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  const gateway = startDynamicFakeGateway((body: string) => reply(JSON.parse(body)), { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-follow-up", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let asks = 0;
  async function ask(args: string[], prompt: string): Promise<{ session_id: string; output: string; usage?: Record<string, number | null> }> {
    const name = `ask-${++asks}`, stdout = join(root, `${name}.stdout`), stderr = join(root, `${name}.stderr`);
    const child = bunSpawnFx(["ask", "--json", ...args, prompt], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    try {
      expect(await child.exited, readFileSync(stdout, "utf8")).toBe(0);
      // Tool activity goes to stderr; a crash would too.
      expect(readFileSync(stderr, "utf8")).not.toMatch(/panic|unreachable|segmentation fault/i);
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  function latestCheckpoint(id: string) {
    const saved = endedLogLines(home, id).filter((line: any) => line.kind === "compacted").at(-1) as any;
    return JSON.parse(saved.data.summary.slice(checkpointMarker.length));
  }
  function done(passed: boolean) {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`follow-up evidence retained: ${root}`);
  }
  return { home, ask, latestCheckpoint, done };
}

test("a follow-up for a turn a folding compaction's notes skipped leaves out the compaction it folded", async () => {
  let reads = 0, compactions = 0, followUp = "";
  let skipped: Heading = { turn: 0, tool: 0 };
  const longReply = (tag: string) => Array.from({ length: 1200 }, (_, n) => `${tag} line ${n}: earlier work kept only by the summary.\n`).join("");
  const session = followUpSession("fold", (request) => {
    const text = lastUserText(request);
    if (text.includes(followUpAsk)) {
      followUp = text;
      return fakeGatewayFinalText(turnNotes([skipped], "Read the note again."));
    }
    if (text.includes("Write the compaction notes")) {
      compactions += 1;
      const asked = turnHeadings(text);
      if (compactions === 1) return fakeGatewayFinalText(`${turnNotes(asked, "Read the note.")}\n\nRules:\nR1 (M1): "Keep rule alpha unchanged."`);
      // The second compaction folds the first: its notes write that one's
      // summary and skip a turn.
      skipped = asked[Math.floor(asked.length / 2)]!;
      return fakeGatewayFinalText(`${turnNotes(asked.filter((heading) => heading !== skipped), "Read the note.")}\n\nFacts:\nF1 (T${asked[0]!.tool}): the second wave read the note\n\nEarlier:\nFOLDED_SUMMARY`);
    }
    if (request.prompt.at(-1)?.role === "tool") return finalTextWithoutUsage(longReply(`TURN_${reads}`));
    reads += 1;
    return fakeGatewayToolCall(`read_${reads}`, "read_file", { path: "note.txt" });
  });
  let passed = false;
  try {
    const id = (await session.ask([], "Keep rule alpha unchanged. FIRST_TURN_MARKER: read note.txt.")).session_id;
    for (let turn = 2; turn <= 30 && compactions < 2; turn++) await session.ask(["--resume", id], `Turn ${turn}: read note.txt.`);
    expect(compactions).toBe(2);
    expect(followUp.startsWith('[Rules, facts, decisions and status so far]\nR1 (M1): "Keep rule alpha unchanged."\nF1 (T')).toBe(true);
    expect(followUp).toContain(`[Turn ${skipped.turn}]\n`);
    expect(followUp).not.toContain("[The earlier compacted conversation");
    expect(followUp).not.toContain("FIRST_TURN_MARKER");
    const latest = session.latestCheckpoint(id);
    expect(latest.earlier).toBe("FOLDED_SUMMARY");
    expect(latest.turns.find((turn: { number: number }) => turn.number === skipped.turn)?.work).toBe("Read the note again.");
    passed = true;
  } finally {
    session.done(passed);
  }
}, 120_000);

// The provider refuses the turn's request as too long, so the summary's room
// is three quarters of that request, and the entry the first notes add does
// not fit the follow-up whole.
test("a follow-up over its room keeps the ID and both ends of a long entry the first notes added", async () => {
  let reads = 0, refused = false, followUp = "", phase: "seed" | "turn" = "seed";
  let skipped: Heading = { turn: 0, tool: 0 };
  const fact = `F1 (T1): CRITICAL_START ${nonRepeatingText("detail ".length * 3_500, 0, "detail ")}CRITICAL_END`;
  const session = followUpSession("clip", (request) => {
    const text = lastUserText(request);
    if (text.includes(followUpAsk)) {
      followUp = text;
      return fakeGatewayFinalText(turnNotes([skipped], "Read the note again."));
    }
    if (text.includes("Write the compaction notes")) {
      const asked = turnHeadings(text);
      skipped = asked[Math.floor(asked.length / 2)]!;
      return fakeGatewayFinalText(`${turnNotes(asked.filter((heading) => heading !== skipped), "Read the note.")}\n\nFacts:\n${fact}`);
    }
    if (phase === "turn") {
      if (refused) return fakeGatewayFinalText("DONE_AFTER_THE_FOLLOW_UP");
      refused = true;
      return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "maximum context length exceeded" } }, { status: 400 });
    }
    if (request.prompt.at(-1)?.role === "tool") return finalTextWithoutUsage(`Read it. ${"reply ".repeat(200)}`);
    reads += 1;
    return fakeGatewayToolCall(`read_${reads}`, "read_file", { path: "note.txt" });
  });
  let passed = false;
  try {
    const id = (await session.ask([], "Read note.txt.")).session_id;
    for (let turn = 2; turn <= 5; turn++) await session.ask(["--resume", id], `Turn ${turn}: read note.txt.`);
    phase = "turn";
    expect((await session.ask(["--resume", id], "Go on.")).output).toBe("DONE_AFTER_THE_FOLLOW_UP");
    expect(followUp.startsWith("[Rules, facts, decisions and status so far]\nF1 (T1): CRITICAL_START detail ")).toBe(true);
    expect(followUp).toContain(" bytes left out here]\n");
    expect(followUp).toContain("CRITICAL_END\n");
    expect(followUp).toContain(`[Turn ${skipped.turn}]\n`);
    // The checkpoint keeps the entry whole.
    const latest = session.latestCheckpoint(id);
    expect(latest.entries.find((entry: { id: string }) => entry.id === "F1")?.text).toBe(fact);
    expect(latest.turns.find((turn: { number: number }) => turn.number === skipped.turn)?.work).toBe("Read the note again.");
    passed = true;
  } finally {
    session.done(passed);
  }
}, 120_000);

/// The rule entry an automatic compaction saves when the summary quotes
/// `quoted` as the user's rule, after a saved question's result is rewritten
/// to `answers`.
async function compactedRuleAfterAnswers(answers: string, quoted: string): Promise<string> {
  const root = mkdtempSync(join(tmpdir(), "fx-policy-answers-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  let phase = "seed", seedCalls = 0, summaryCalls = 0;
  const gateway = startDynamicFakeGateway((body: string) => {
    const request = JSON.parse(body);
    if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
      summaryCalls++;
      return fakeGatewayFinalText(`Turn 1\nIn between: asked a question.\nT1: asked whether to ship\n\nRules:\n- R1 (T1): "${quoted}"`);
    }
    if (phase !== "seed") return fakeGatewayFinalText("RESUMED_OK");
    seedCalls++;
    if (seedCalls === 1) {
      return fakeGatewayToolCall("ask_1", "ask_user_question", {
        questions: [{ question: "Ship?", options: [{ label: "deploy now" }, { label: "wait" }] }],
      });
    }
    // A reply large enough that the resume compacts the turn.
    return finalTextWithoutUsage(BIG_REPLY);
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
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
    const child = bunSpawnFx(["ask", "--json", ...args], { cwd, env, stdin: prompt === undefined ? "ignore" : Bun.file(input), stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    try {
      expect(await child.exited).toBe(0);
      expect(readFileSync(stderr, "utf8")).toBe("");
      return JSON.parse(readFileSync(stdout, "utf8"));
    } finally { clearTimeout(timer); }
  }
  try {
    // The prompt holds none of the quoted words.
    const id: string = (await ask([], "seed", "Handle the release question.")).session_id;
    // The question's saved result, as a blob the log names by its digest. fx
    // ask has no one to answer it, so the result becomes the success that a
    // person's answer leaves.
    const bytes = Buffer.from(answers, "utf8");
    const digest = createHash("sha256").update(bytes).digest("hex");
    writeFileSync(join(sessionDir(home, id), "blobs", digest), bytes);
    let rewritten = 0;
    rebuildLog(home, id, (line) => {
      if (line.kind !== "item" || line.type !== "tool_result" || line.data?.tool_name !== "ask_user_question") return line;
      rewritten += 1;
      expect(line.data.status).toBe("failure");
      const data = { ...line.data, status: "success", artifact_ref: line.data.artifact_ref.replace(/[0-9a-f]{64}/, digest), stored_bytes: bytes.length, preview: answers };
      if (data.output_bytes !== undefined) data.output_bytes = bytes.length;
      return { ...line, data };
    });
    expect(rewritten).toBe(1);
    phase = "continue";
    expect((await ask(["--resume", id, "Continue after the saved question."], "continue")).output).toBe("RESUMED_OK");
    expect(summaryCalls).toBeGreaterThan(0);
    const checkpoints = endedLogLines(home, id).filter((line: any) => line.kind === "compacted");
    expect(checkpoints.length).toBe(1);
    const saved: string = (checkpoints[0] as any).data.summary;
    expect(saved.startsWith(checkpointMarker)).toBe(true);
    return JSON.parse(saved.slice(checkpointMarker.length)).entries[0].text;
  } finally {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

// A saved question's answer is the user's words only when fx can read it as
// text, as it writes it (`types.answeredQuestions`): compaction then keeps a
// rule that quotes it, and otherwise marks the quote.
test("automatic compaction takes a saved question's answer as the user's words only when it is a JSON string", async () => {
  const notTheirs = "[check: not the user's exact words]";
  // The answer as fx writes it.
  expect(await compactedRuleAfterAnswers('[{"question":"Ship?","answer":"deploy now"}]', "deploy now")).toBe('R1 (T1): "deploy now"');
  // The answer "yes" or the question "Ship?" as an array of its bytes, and a
  // byte that is not UTF-8: none lists answers.
  expect(await compactedRuleAfterAnswers('[{"question":"Ship?","answer":[121,101,115]}]', "yes")).toBe(`R1 (T1): "yes" ${notTheirs}`);
  expect(await compactedRuleAfterAnswers('[{"question":[83,104,105,112,63],"answer":"deploy now"}]', "deploy now")).toBe(`R1 (T1): "deploy now" ${notTheirs}`);
  expect(await compactedRuleAfterAnswers('[{"answer":[255]}]', "no answer")).toBe(`R1 (T1): "no answer" ${notTheirs}`);
}, 180_000);

test("fx ask --json usage and saved set usage include automatic compaction tokens once", async () => {
  const replyWithUsage = (text: string, input: number, cacheRead: number, output: number, id: string) =>
    fakeGatewaySse([
      { type: "text-delta", id, delta: text },
      { type: "finish", finishReason: { unified: "stop", raw: "stop" }, usage: { inputTokens: { total: input, cacheRead }, outputTokens: { total: output } } },
    ]);
  let reads = 0, compactions = 0, sawCompaction = false;
  const longReply = (tag: string) => Array.from({ length: 1200 }, (_, n) => `${tag} line ${n}: earlier work kept only by the summary.\n`).join("");
  const session = followUpSession("usage", (request) => {
    const text = lastUserText(request);
    if (text.includes("Write the compaction notes")) {
      compactions += 1;
      sawCompaction = true;
      return replyWithUsage(turnNotes(turnHeadings(text), "Read the note."), 4_000, 2_500, 300, "compact_1");
    }
    if (sawCompaction) return replyWithUsage("AFTER_COMPACT", 1_000, 400, 50, "after_1");
    if (request.prompt.at(-1)?.role === "tool") return finalTextWithoutUsage(longReply(`TURN_${reads}`));
    reads += 1;
    return fakeGatewaySse([
      { type: "tool-call", toolCallId: `read_${reads}`, toolName: "read_file", input: { path: "note.txt" } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  });
  let passed = false;
  try {
    const first = await session.ask([], "Turn 1: read note.txt.");
    let compacted = first;
    for (let turn = 2; turn <= 15 && !sawCompaction; turn++) {
      compacted = await session.ask(["--resume", first.session_id], `Turn ${turn}: read note.txt.`);
    }
    expect(compactions).toBe(1);
    expect(compacted.output).toBe("AFTER_COMPACT");
    expect(compacted.usage).toEqual({ input_tokens: 5_000, output_tokens: 350, cache_read_tokens: 2_900 });
    const savedUsage = (logLines(session.home, first.session_id) as Array<{ kind: string; key?: string; value?: unknown }>)
      .filter((line) => line.kind === "set" && line.key === "usage")
      .map((line) => line.value)
      .at(-1);
    expect(savedUsage).toEqual({
      input_tokens: 5_000,
      output_tokens: 350,
      cache_read_tokens: 2_900,
      cache_write_tokens: null,
      reasoning_tokens: null,
    });
    passed = true;
  } finally {
    session.done(passed);
  }
}, 180_000);

// The project rules fx gathers again after its own summary are in the
// request, so a nested folder whose AGENTS.md is byte-identical to the
// workspace root's gets the short same-as reference after a compaction too:
// in the turn the summary ran in and in later turns of the session.
for (const compacts of [false, true]) test(`a nested folder with the root's AGENTS.md gets a same-as reference ${compacts ? "after" : "without"} a compaction`, async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-rules-reuse-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  const rules = "# Rules\nROOT_RULE_SENTINEL\n";
  for (const folder of ["tmp/wt-1", "tmp/wt-2"]) {
    mkdirSync(join(cwd, folder), { recursive: true, mode: 0o700 });
    writeFileSync(join(cwd, folder, "AGENTS.md"), rules);
    writeFileSync(join(cwd, folder, "file.txt"), `hello from ${folder}\n`);
  }
  writeFileSync(join(cwd, "AGENTS.md"), rules);
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  let phase = "seed";
  const bodies: string[] = [];
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw);
    if (request.tools?.length === 0 && request.toolChoice?.type === "none") return fakeGatewayFinalText("Turn 1\nIn between: none");
    bodies.push(raw);
    if (phase === "seed") return compacts ? finalTextWithoutUsage(`SEED_DONE\n${BIG_REPLY}`) : fakeGatewayFinalText("SEED_DONE");
    if (request.prompt.at(-1)?.role !== "tool") return fakeGatewayToolCall(`read_${phase}`, "read_file", { path: `tmp/${phase}/file.txt` });
    return fakeGatewayFinalText(`${phase.toUpperCase()}_DONE`);
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-rules-reuse", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model,
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  async function ask(args: string[], label: string) {
    const out = join(root, `${label}.stdout`), err = join(root, `${label}.stderr`);
    const child = bunSpawnFx(["ask", "--json", "--full-access", ...args], { cwd, env, stdin: "ignore", stdout: Bun.file(out), stderr: Bun.file(err) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    try { expect(await child.exited).toBe(0); } finally { clearTimeout(timer); }
    return JSON.parse(readFileSync(out, "utf8"));
  }
  // The newest request's instructions and the tool result of `callId`, as
  // the model got them.
  function latest(callId: string) {
    const prompt = JSON.parse(bodies.at(-1)!).prompt;
    const parts = prompt.flatMap((message: any) => Array.isArray(message.content) ? message.content : []);
    return {
      instructions: prompt.filter((message: any) => message.role === "system").map((message: any) => JSON.stringify(message.content)).join("\n"),
      result: JSON.stringify(parts.find((part: any) => part.type === "tool-result" && part.toolCallId === callId)?.output ?? null),
    };
  }
  let passed = false;
  try {
    const seed = await ask(["Start the work."], "seed");
    // The summary runs before this turn's first request.
    phase = "wt-1";
    expect((await ask(["--resume", seed.session_id, "Read the first worktree file."], "wt-1")).output).toBe("WT-1_DONE");
    const first = latest("read_wt-1");
    // A later turn of the compacted session.
    phase = "wt-2";
    expect((await ask(["--resume", seed.session_id, "Read the second worktree file."], "wt-2")).output).toBe("WT-2_DONE");
    const second = latest("read_wt-2");
    expect(endedLogLines(home, seed.session_id).filter((line: any) => line.kind === "compacted").length).toBe(compacts ? 1 : 0);
    for (const [folder, { instructions, result }] of [["tmp/wt-1", first], ["tmp/wt-2", second]] as const) {
      // The reference names rules the request's instructions carry.
      expect(instructions).toContain("ROOT_RULE_SENTINEL");
      expect(result).toContain(`hello from ${folder}`);
      expect(result).toContain(`scoped-rules from=\\"${folder}/AGENTS.md\\" scope=\\"${folder}\\" same-as=\\"AGENTS.md\\"`);
      expect(result).not.toContain("ROOT_RULE_SENTINEL");
    }
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else { writeFileSync(join(root, "requests.json"), JSON.stringify(bodies.map((raw) => JSON.parse(raw)), null, 1)); console.error(`rules reuse evidence retained: ${root}`); }
  }
}, 120_000);

// The notes reply of the `notes`-th summary request in the tests below: one
// new open entry of about 25,000 tokens, more than a compaction at
// FX_AUTO_COMPACT_PERCENT=20 of a 128k window may leave. A compaction keeps
// the entries it writes, so whatever it does with older entries, the request
// after it is at least as large as the one before.
function oversizedNotes(notes: number): string {
  const open = Array.from({ length: 2_800 }, (_, n) => `next step ${notes}.${n} the user asked for`).join("; ");
  return `Turn in progress\nIn between: Read the files.\n\nOpen:\nO${notes} (turn in progress): ${open}\n\nEarlier:\nThe user asked to read every file; the reads before this part passed (summary ${notes}).`;
}

// Spiral: when the compacted text alone fills the share that starts
// automatic compaction, a compaction that leaves the request no smaller must
// not run again on the very next step. The turn reads a large file at every
// step.
test("spiral: a compaction that leaves the request no smaller does not run again on the next step", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-spiral-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  const steps = 40;
  for (let n = 1; n <= steps; n++) writeFileSync(join(cwd, `big-${n}.txt`), Array.from({ length: 300 }, (_, line) => `file ${n} line ${line}: data the step reads.\n`).join(""));
  const events: { kind: "agent" | "notes"; bytes: number }[] = [];
  let agentRequests = 0, notes = 0;
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw);
    if (lastUserText(request).includes("Write the compaction notes") || lastUserText(request).includes("Your notes")) {
      notes += 1;
      events.push({ kind: "notes", bytes: raw.length });
      return fakeGatewayFinalText(oversizedNotes(notes));
    }
    agentRequests += 1;
    events.push({ kind: "agent", bytes: raw.length });
    if (agentRequests > steps) return finalTextWithoutUsage("SPIRAL_DONE");
    return fakeGatewaySse([
      { type: "tool-call", toolCallId: `read_${agentRequests}`, toolName: "read_file", input: { path: `big-${agentRequests}.txt` } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-spiral", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_AUTO_COMPACT_PERCENT: "20",
    ...(process.env.SPIRAL_TRACE ? { FX_TRACE_LOG: process.env.SPIRAL_TRACE, FX_TRACE_SCOPES: "context_compaction" } : {}),
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let passed = false;
  try {
    const stdout = join(root, "ask.stdout"), stderr = join(root, "ask.stderr");
    const child = bunSpawnFx(["ask", "--json", "Read big-1.txt through big-40.txt, one per step."], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 240_000);
    let exitCode: number;
    try { exitCode = await child.exited; } finally { clearTimeout(timer); }
    const answer = JSON.parse(readFileSync(stdout, "utf8"));
    console.error(`[spiral] exit=${exitCode} error=${answer.error ?? "none"} steps=${answer.steps}`);
    // For each compaction: the agent request before it and the one after it.
    const rows: { before: number; after: number; nextStepCompacts: boolean }[] = [];
    for (let i = 0; i < events.length; i++) {
      if (events[i]!.kind !== "notes" || events[i - 1]?.kind !== "agent") continue;
      let j = i;
      while (events[j]?.kind === "notes") j++;
      const after = events[j];
      if (!after) continue;
      rows.push({ before: events[i - 1]!.bytes, after: after.bytes, nextStepCompacts: events[j + 1]?.kind === "notes" });
    }
    const loops = rows.filter((row) => row.after >= row.before && row.nextStepCompacts).length;
    console.error(`[spiral] agent_requests=${agentRequests} notes_requests=${notes} compactions=${rows.length} non_shrinking=${rows.filter((row) => row.after >= row.before).length} one_step_after_non_shrinking=${loops}`);
    console.error(`[spiral] sequence=${events.map((event) => event.kind === "agent" ? "A" : "N").join("")}`);
    console.error(`[spiral] before->after bytes: ${rows.map((row) => `${row.before}->${row.after}`).join(" ")}`);
    const stderrText = readFileSync(stderr, "utf8");
    console.error(`[spiral] stderr tail: ${stderrText.trim().split("\n").slice(-3).join(" | ")}`);
    // No automatic compaction right after one that left the request no
    // smaller, and at most three such compactions in the turn.
    expect(loops).toBe(0);
    expect(rows.filter((row) => row.after >= row.before).length).toBeLessThanOrEqual(3);
    // The compacted notes here outgrow the window, so the turn cannot
    // finish; it stops and says why instead of compacting again and again.
    expect(exitCode).not.toBe(0);
    expect(answer.error).toBe("ContextCapacityExceeded");
    expect(`${JSON.stringify(answer.notices ?? [])}\n${stderrText}`).toContain("Compaction could not make room");
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`spiral evidence retained: ${root}`);
  }
}, 300_000);

// While automatic compaction is held after one that made no progress, a
// request the provider refuses as too long still compacts at once: overflow
// recovery is never held (`tests/tla/compaction/CompactionHold.tla`
// ForcedRuns).
test("a request refused as too long while automatic compaction is held still compacts", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-hold-overflow-")), home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  const steps = 40;
  for (let n = 1; n <= steps; n++) writeFileSync(join(cwd, `big-${n}.txt`), Array.from({ length: 300 }, (_, line) => `file ${n} line ${line}: data the step reads.\n`).join(""));
  const trace = join(root, "trace.log");
  const events: ("agent" | "notes" | "refused")[] = [];
  let agentRequests = 0, notes = 0, refused = false;
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw);
    if (lastUserText(request).includes("Write the compaction notes") || lastUserText(request).includes("Your notes")) {
      notes += 1;
      events.push("notes");
      return fakeGatewayFinalText(oversizedNotes(notes));
    }
    // fx traces the hold before it sends the held request.
    if (!refused && existsSync(trace) && readFileSync(trace, "utf8").includes("automatic compaction held")) {
      refused = true;
      events.push("refused");
      return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 128000 tokens. The request exceeds the context window." } }, { status: 400 });
    }
    agentRequests += 1;
    events.push("agent");
    if (agentRequests > steps) return finalTextWithoutUsage("HOLD_DONE");
    return fakeGatewaySse([
      { type: "tool-call", toolCallId: `read_${agentRequests}`, toolName: "read_file", input: { path: `big-${agentRequests}.txt` } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
    ]);
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: home, TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-hold", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: model, FX_AUTO_COMPACT_PERCENT: "20",
    FX_TRACE_LOG: trace, FX_TRACE_SCOPES: "context_compaction",
    FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  let passed = false;
  try {
    const stdout = join(root, "ask.stdout"), stderr = join(root, "ask.stderr");
    const child = bunSpawnFx(["ask", "--json", "Read big-1.txt through big-40.txt, one per step."], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 240_000);
    try { await child.exited; } finally { clearTimeout(timer); }
    const traced = readFileSync(trace, "utf8");
    console.error(`[hold-overflow] sequence=${events.map((event) => event === "agent" ? "A" : event === "notes" ? "N" : "R").join("")}`);
    for (const line of traced.split("\n").filter((text) => /automatic compaction|turn stopped|decision=compact/.test(text))) console.error(`[hold-overflow] ${line.replace(/^.*?context_compaction\S*\s*/, "").slice(0, 160)}`);
    expect(refused).toBe(true);
    // The refused request is followed by a compaction, not by a stop or a
    // plain resend.
    expect(events[events.indexOf("refused") + 1]).toBe("notes");
    const held = traced.indexOf("automatic compaction held");
    const recovery = traced.indexOf("decision=compact overflow=true", held);
    expect(traced).toContain("compaction runs while automatic compaction is held overflow=true");
    expect(held).toBeGreaterThan(-1);
    expect(recovery).toBeGreaterThan(held);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`hold-overflow evidence retained: ${root}`);
  }
}, 300_000);

for (const namespace of ["google", "vertex", "googleVertex"] as const) {
  test(`continued reply calibrates from providerMetadata.${namespace}.initialPromptTokenCount across steps and resume while keeping billed usage`, async () => {
    const root = mkdtempSync(join(tmpdir(), `fx-initial-prompt-${namespace}-`));
    const home = join(root, "home");
    const cwd = join(root, "workspace");
    const trace1 = join(root, "trace1.log");
    const trace2 = join(root, "trace2.log");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(cwd, { mode: 0o700 });
    writeFileSync(join(cwd, "note.txt"), "hello\n", { mode: 0o600 });
    const model = "google/gemini-4-neon";
    let calls = 0;
    let sawCompaction = false;
    const gateway = startDynamicFakeGateway((raw: string) => {
      const request = JSON.parse(raw);
      if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
        sawCompaction = true;
        return fakeGatewayFinalText("COMPACTED_SUMMARY");
      }
      calls += 1;
      if (calls === 1) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "read_1", toolName: "read_file", input: { path: "note.txt" } },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "STOP" },
            usage: { inputTokens: { total: 91_394, cacheRead: 70_000 }, outputTokens: { total: 67_110 } },
            providerMetadata: { [namespace]: { initialPromptTokenCount: 13_600 } },
          },
        ]);
      }
      if (calls === 2) {
        return fakeGatewaySse([
          { type: "text-delta", id: "ans_2", delta: "DONE_2" },
          {
            type: "finish",
            finishReason: { unified: "stop", raw: "STOP" },
            usage: { inputTokens: { total: 92_000, cacheRead: 70_000 }, outputTokens: { total: 67_200 } },
            providerMetadata: { [namespace]: { initialPromptTokenCount: 13_700 } },
          },
        ]);
      }
      return fakeGatewaySse([
        { type: "text-delta", id: `ans_${calls}`, delta: `DONE_${calls}` },
        {
          type: "finish",
          finishReason: { unified: "stop", raw: "STOP" },
          usage: { inputTokens: { total: 13_800 }, outputTokens: { total: 10 } },
        },
      ]);
    }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 100_000, max_tokens: 10_000 }] });
    // Usable input is 90,000; 50% auto-compact threshold is 45,000.
    // 91,394 summed input tokens would trigger compaction, while 13,600 does not.
    const baseEnv = {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: home,
      TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-initial-prompt",
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_MODEL: model,
      FX_AUTO_COMPACT_PERCENT: "50",
      FX_TRACE_SCOPES: "context_compaction",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    const runAsk = async (args: string[], label: string, tracePath: string) => {
      const stdout = join(root, `${label}.stdout`);
      const stderr = join(root, `${label}.stderr`);
      const child = bunSpawnFx(args, { cwd, env: { ...baseEnv, FX_TRACE_LOG: tracePath }, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
      const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
      try {
        const code = await child.exited;
        return { code, stdout: readFileSync(stdout, "utf8"), stderr: readFileSync(stderr, "utf8") };
      } finally {
        clearTimeout(timer);
      }
    };
    try {
      const first = await runAsk(["ask", "--auto", "--json", "Read note.txt."], "first", trace1);
      expect(first.code, first.stderr).toBe(0);
      expect(calls).toBe(2);
      const firstJson = JSON.parse(first.stdout.trim().split("\n").at(-1)!);
      expect(firstJson.final_output).toBe("DONE_2");
      // Billed usage still sums reported multi-hop inputTokens and cacheRead.
      expect(firstJson.usage.input_tokens).toBe(183_394);
      expect(firstJson.usage.output_tokens).toBe(134_310);
      expect(firstJson.usage.cache_read_tokens).toBe(140_000);
      expect(sawCompaction).toBe(false);
      const traced = readFileSync(trace1, "utf8");
      expect(traced).toContain("prior_input_tokens=13600");
      expect(traced).not.toContain("prior_input_tokens=91394");
      expect(traced).not.toContain("decision=compact");

      const savedCalls = endedLogLines(home, firstJson.session_id)
        .filter((line: { kind?: string; type?: string }) => line.kind === "item" && line.type === "model_call")
        .map((line: { data: { initial_input_tokens?: number | null; input_tokens?: number | null } }) => line.data);
      expect(savedCalls.map((c: { initial_input_tokens?: number | null }) => c.initial_input_tokens)).toEqual([13_600, 13_700]);
      expect(savedCalls.map((c: { input_tokens?: number | null }) => c.input_tokens)).toEqual([91_394, 92_000]);

      const second = await runAsk(["ask", "--auto", "--json", "--resume", "last", "Reply ok."], "second", trace2);
      expect(second.code, second.stderr).toBe(0);
      expect(calls).toBe(3);
      const secondJson = JSON.parse(second.stdout.trim().split("\n").at(-1)!);
      expect(secondJson.final_output).toBe("DONE_3");
      expect(sawCompaction).toBe(false);
      const tracedAfter = readFileSync(trace2, "utf8");
      expect(tracedAfter).toContain("prior_input_tokens=13700");
      expect(tracedAfter).not.toContain("prior_input_tokens=92000");
      expect(tracedAfter).not.toContain("decision=compact");
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 120_000);
}

for (const bad of [
  { label: "absent", metadata: undefined },
  { label: "oversized", metadata: { google: { initialPromptTokenCount: 200_000 } } },
  { label: "zero", metadata: { google: { initialPromptTokenCount: 0 } } },
] as const) {
  test(`missing or invalid initialPromptTokenCount (${bad.label}) falls back to summed inputTokens`, async () => {
    const root = mkdtempSync(join(tmpdir(), `fx-initial-prompt-bad-${bad.label}-`));
    const home = join(root, "home");
    const cwd = join(root, "workspace");
    const trace = join(root, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(cwd, { mode: 0o700 });
    writeFileSync(join(cwd, "note.txt"), "hello\n", { mode: 0o600 });
    const model = "google/gemini-4-neon";
    let calls = 0;
    let sawCompaction = false;
    const gateway = startDynamicFakeGateway((raw: string) => {
      const request = JSON.parse(raw);
      if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
        sawCompaction = true;
        return finalTextWithoutUsage("COMPACTED_SUMMARY");
      }
      calls += 1;
      if (calls === 1) {
        return fakeGatewaySse([
          { type: "tool-call", toolCallId: "read_1", toolName: "read_file", input: { path: "note.txt" } },
          {
            type: "finish",
            finishReason: { unified: "tool-calls", raw: "STOP" },
            usage: { inputTokens: { total: 91_394 }, outputTokens: { total: 100 } },
            ...(bad.metadata ? { providerMetadata: bad.metadata } : {}),
          },
        ]);
      }
      return finalTextWithoutUsage("DONE");
    }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 100_000, max_tokens: 10_000 }] });
    const env = {
      PATH: process.env.PATH ?? "/usr/bin:/bin",
      HOME: home,
      TMPDIR: root,
      AI_GATEWAY_API_KEY: "synthetic-initial-prompt-bad",
      FX_DISABLE_KEYCHAIN: "1",
      FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_MODEL: model,
      FX_AUTO_COMPACT_PERCENT: "50",
      FX_TRACE_LOG: trace,
      FX_TRACE_SCOPES: "context_compaction",
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    };
    const stdout = join(root, "out.stdout");
    const stderr = join(root, "out.stderr");
    try {
      const child = bunSpawnFx(["ask", "--auto", "--json", "Read note.txt."], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
      const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
      let code: number;
      try { code = await child.exited; } finally { clearTimeout(timer); }
      const errText = readFileSync(stderr, "utf8");
      expect(code, errText).toBe(0);
      expect(calls).toBe(2);
      expect(sawCompaction).toBe(true);
      const outJson = JSON.parse(readFileSync(stdout, "utf8").trim().split("\n").at(-1)!);
      expect(outJson.final_output).toBe("DONE");
      expect(outJson.usage.input_tokens).toBe(91_394);
      const savedCalls = endedLogLines(home, outJson.session_id)
        .filter((line: { kind?: string; type?: string; data?: { purpose?: string } }) => line.kind === "item" && line.type === "model_call" && line.data?.purpose === "turn")
        .map((line: { data: { initial_input_tokens?: number | null } }) => line.data.initial_input_tokens);
      expect(savedCalls).toEqual([null, null]);
      const traced = readFileSync(trace, "utf8");
      expect(traced).toContain("prior_input_tokens=91394");
      expect(traced).toContain("decision=compact");
    } finally {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    }
  }, 120_000);
}

const CALIBRATION_MODEL = "google/gemini-4-neon";
const PNG_RED_1X1_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGP4z8AAAAMBAQDJ/pLvAAAAAElFTkSuQmCC";
const PNG_BLUE_1X1_BASE64 = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAIAAACQd1PeAAAADElEQVR4nGNgYPgPAAEDAQAIicLsAAAAAElFTkSuQmCC";

type CalibrationStep =
  | { toolCallId: string; readPath: string; inputTokens?: number }
  | { id: string; text: string; inputTokens?: number };

function calibrationStepResponse(step: CalibrationStep): Response {
  const usage = step.inputTokens === undefined ? undefined : { inputTokens: { total: step.inputTokens }, outputTokens: { total: 20 } };
  if ("readPath" in step) {
    return fakeGatewaySse([
      { type: "tool-call", toolCallId: step.toolCallId, toolName: "read_file", input: { path: step.readPath } },
      { type: "finish", finishReason: { unified: "tool-calls", raw: "STOP" }, ...(usage ? { usage } : {}) },
    ]);
  }
  return fakeGatewaySse([
    { type: "text-delta", id: step.id, delta: step.text },
    { type: "finish", finishReason: { unified: "stop", raw: "STOP" }, ...(usage ? { usage } : {}) },
  ]);
}

function writeSizedText(path: string, tag: string, bytes: number) {
  const line = `${tag}-` + "abcdefghij".repeat(6) + "\n";
  let content = "";
  while (content.length < bytes) content += line;
  writeFileSync(path, content.slice(0, bytes), { mode: 0o600 });
}

function startCalibrationSession(steps: CalibrationStep[]) {
  const root = mkdtempSync(join(tmpdir(), "fx-b5-"));
  const home = join(root, "home");
  const fxHome = join(home, ".fx");
  const cwd = join(root, "workspace");
  mkdirSync(fxHome, { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(fxHome, "settings.json"), JSON.stringify({ model: CALIBRATION_MODEL, auto_upgrade: false }), { mode: 0o600 });

  const requests: Array<{ prompt?: unknown[] }> = [];
  const compactionAtChatCounts: number[] = [];
  let stepIndex = 0;
  let askSeq = 0;

  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      const request = JSON.parse(raw);
      const isCompaction =
        (request.tools?.length === 0 &&
          request.toolChoice?.type === "none" &&
          JSON.stringify(request.prompt ?? []).includes("You write compaction notes")) ||
        Boolean(request.providerOptions?.anthropic?.compaction || request.providerOptions?.openai?.compactionTrigger === true);
      if (isCompaction) {
        compactionAtChatCounts.push(requests.length);
        return finalTextWithoutUsage("Turn 1\nIn between: compacted.");
      }
      requests.push(request);
      const step = steps[stepIndex++];
      return step ? calibrationStepResponse(step) : finalTextWithoutUsage("EXTRA_STEP");
    },
    {
      models: [{ id: CALIBRATION_MODEL, type: "language", tags: ["tool-use", "vision"], context_window: 200_000, max_tokens: 16_000 }],
      usage: (url) => (url.pathname === "/coding-agent/v1/credits" ? Response.json({ balance: 0 }) : null),
    },
  );

  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    FX_HOME: fxHome,
    TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-calibration",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_MODEL: CALIBRATION_MODEL,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CREDITS_URL: `${gateway.baseUrl}/coding-agent/v1/credits`,
    FX_TEST_GEMINI_BASE_URL: `${gateway.baseUrl}/gemini`,
  };

  async function ask(args: string[]) {
    const label = `ask-${++askSeq}`;
    const stdout = join(root, `${label}.stdout`);
    const stderr = join(root, `${label}.stderr`);
    const child = bunSpawnFx(["ask", "--auto", "--json", ...args], {
      cwd,
      env,
      stdin: "ignore",
      stdout: Bun.file(stdout),
      stderr: Bun.file(stderr),
    });
    const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
    try {
      const code = await child.exited;
      const outText = readFileSync(stdout, "utf8");
      const errText = readFileSync(stderr, "utf8");
      return {
        code,
        stderr: errText,
        json: outText.trim() ? JSON.parse(outText.trim().split("\n").at(-1)!) : null,
      };
    } finally {
      clearTimeout(timer);
    }
  }

  return {
    cwd,
    requests,
    ask,
    compactionAtChatCounts,
    compactionRequests: () => compactionAtChatCounts.length,
    compactedCount: (sessionId: string) =>
      endedLogLines(home, sessionId).filter((line: { kind?: string }) => line.kind === "compacted").length,
    cleanup: () => {
      gateway.stop();
      rmSync(root, { recursive: true, force: true });
    },
  };
}

test("lower same-turn input token count recalibrates without premature automatic compaction", async () => {
  // Without recalibration, scaling the inflated first report across five growing
  // tool steps crosses the compaction threshold; accepting 60,000 keeps it well below.
  const session = startCalibrationSession([
    { toolCallId: "read_1", readPath: "f1.txt", inputTokens: 140_000 },
    { toolCallId: "read_2", readPath: "f2.txt", inputTokens: 60_000 },
    { toolCallId: "read_3", readPath: "f3.txt", inputTokens: 60_500 },
    { toolCallId: "read_4", readPath: "f4.txt", inputTokens: 61_000 },
    { toolCallId: "read_5", readPath: "f5.txt", inputTokens: 61_500 },
    { id: "ans_final", text: "LIVE_RECAL_DONE", inputTokens: 62_000 },
  ]);
  try {
    const sizes = [1024, 1024, 1024, 4096, 5120];
    for (let i = 0; i < sizes.length; i++) {
      writeSizedText(join(session.cwd, `f${i + 1}.txt`), `step-${i + 1}`, sizes[i]!);
    }
    const result = await session.ask(["Read f1.txt through f5.txt in order, then reply."]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.json.final_output).toBe("LIVE_RECAL_DONE");
    expect(session.compactionRequests()).toBe(0);
    expect(session.compactedCount(result.json.session_id)).toBe(0);
    expect(session.requests.length).toBe(6);
    const finalPrompt = JSON.stringify(session.requests.at(-1)?.prompt ?? []);
    expect(finalPrompt).not.toContain("<compacted_conversation>");
    expect(finalPrompt).toContain("step-1-");
    expect(finalPrompt).toContain("step-5-");
  } finally {
    session.cleanup();
  }
}, 120_000);

test("resumed session replay accepts a lower same-turn input token count without compacting the next turn", async () => {
  const turn1User = "TURN1_VERBATIM_USER " + "a".repeat(2000);
  const turn1Reply = "TURN1_VERBATIM_REPLY " + "b".repeat(2000);
  const turn2User = "TURN2_FOLLOWUP_USER " + "c".repeat(3000);
  const session = startCalibrationSession([
    { toolCallId: "read_1", readPath: "f1.txt", inputTokens: 145_000 },
    { id: "ans_1", text: turn1Reply, inputTokens: 60_000 },
    { id: "ans_2", text: "RESUME_RECAL_DONE", inputTokens: 60_500 },
  ]);
  try {
    writeSizedText(join(session.cwd, "f1.txt"), "resume-step", 1024);
    const first = await session.ask([turn1User]);
    expect(first.code, first.stderr).toBe(0);

    const second = await session.ask(["--resume", first.json.session_id, turn2User]);
    expect(second.code, second.stderr).toBe(0);
    expect(second.json.final_output).toBe("RESUME_RECAL_DONE");
    expect(session.compactionRequests()).toBe(0);
    expect(session.compactedCount(first.json.session_id)).toBe(0);
    expect(session.requests.length).toBe(3);
    const turn2Prompt = JSON.stringify(session.requests.at(-1)?.prompt ?? []);
    expect(turn2Prompt).not.toContain("<compacted_conversation>");
    expect(turn2Prompt).toContain(turn1User);
    expect(turn2Prompt).toContain(turn1Reply);
  } finally {
    session.cleanup();
  }
}, 120_000);

test("mid-turn image read accepts a lower same-turn input token count live and on resume", async () => {
  const redPng = Buffer.from(PNG_RED_1X1_BASE64, "base64");
  const bluePng = Buffer.from(PNG_BLUE_1X1_BASE64, "base64");

  const live = startCalibrationSession([
    { toolCallId: "read_img", readPath: "img2.png", inputTokens: 180_000 },
    { toolCallId: "read_1", readPath: "f1.txt", inputTokens: 60_000 },
    { toolCallId: "read_2", readPath: "f2.txt", inputTokens: 60_500 },
    { id: "ans_live", text: "MIDTURN_IMG_LIVE_DONE", inputTokens: 61_000 },
  ]);
  try {
    writeFileSync(join(live.cwd, "img1.png"), redPng, { mode: 0o600 });
    writeFileSync(join(live.cwd, "img2.png"), bluePng, { mode: 0o600 });
    writeSizedText(join(live.cwd, "f1.txt"), "img-f1", 1024);
    writeSizedText(join(live.cwd, "f2.txt"), "img-f2", 1024);
    const result = await live.ask(["--image", join(live.cwd, "img1.png"), "Inspect img1, then read img2.png, f1.txt, and f2.txt."]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.json.final_output).toBe("MIDTURN_IMG_LIVE_DONE");
    expect(live.compactionRequests()).toBe(0);
    expect(live.compactedCount(result.json.session_id)).toBe(0);
    expect(live.requests.length).toBe(4);
    expect(JSON.stringify(live.requests.at(-1)?.prompt ?? [])).not.toContain("<compacted_conversation>");
  } finally {
    live.cleanup();
  }

  const resumed = startCalibrationSession([
    { toolCallId: "read_img", readPath: "img2.png", inputTokens: 180_000 },
    { id: "ans_seed", text: "MIDTURN_IMG_SEED_DONE", inputTokens: 60_000 },
    { id: "ans_resumed", text: "MIDTURN_IMG_RESUME_DONE", inputTokens: 60_500 },
  ]);
  try {
    writeFileSync(join(resumed.cwd, "img1.png"), redPng, { mode: 0o600 });
    writeFileSync(join(resumed.cwd, "img2.png"), bluePng, { mode: 0o600 });
    const seed = await resumed.ask(["--image", join(resumed.cwd, "img1.png"), "Inspect img1, then read img2.png."]);
    expect(seed.code, seed.stderr).toBe(0);
    const followUp = await resumed.ask(["--resume", seed.json.session_id, "Continue " + "d".repeat(1024)]);
    expect(followUp.code, followUp.stderr).toBe(0);
    expect(followUp.json.final_output).toBe("MIDTURN_IMG_RESUME_DONE");
    expect(resumed.compactionRequests()).toBe(0);
    expect(resumed.compactedCount(seed.json.session_id)).toBe(0);
    expect(resumed.requests.length).toBe(3);
    expect(JSON.stringify(resumed.requests.at(-1)?.prompt ?? [])).not.toContain("<compacted_conversation>");
  } finally {
    resumed.cleanup();
  }
}, 120_000);

test("resumed session with a new image retains the earlier image calibration anchor", async () => {
  // The saved image order matches the prefix of the resumed request when a second
  // image is attached, so the earlier 175,000 anchor still compacts the first turn.
  const session = startCalibrationSession([
    { id: "ans_1", text: "IMAGE_ANCHOR_TURN1 " + "b".repeat(1024), inputTokens: 175_000 },
    { id: "ans_2", text: "IMAGE_ANCHOR_TURN2_DONE", inputTokens: 6_000 },
  ]);
  try {
    writeFileSync(join(session.cwd, "img1.png"), Buffer.from(PNG_RED_1X1_BASE64, "base64"), { mode: 0o600 });
    writeFileSync(join(session.cwd, "img2.png"), Buffer.from(PNG_BLUE_1X1_BASE64, "base64"), { mode: 0o600 });

    const first = await session.ask(["--image", join(session.cwd, "img1.png"), "IMAGE_ANCHOR_PROMPT " + "a".repeat(1024)]);
    expect(first.code, first.stderr).toBe(0);
    expect(JSON.stringify(session.requests[0]?.prompt ?? [])).toContain(PNG_RED_1X1_BASE64);

    const second = await session.ask([
      "--resume",
      first.json.session_id,
      "--image",
      join(session.cwd, "img2.png"),
      "Follow up " + "c".repeat(1024),
    ]);
    expect(second.code, second.stderr).toBe(0);
    expect(second.json.final_output).toBe("IMAGE_ANCHOR_TURN2_DONE");
    expect(session.requests.length).toBe(2);
    expect(session.compactedCount(first.json.session_id)).toBe(1);
    const turn2Prompt = JSON.stringify(session.requests[1]?.prompt ?? []);
    expect(turn2Prompt).toContain("<compacted_conversation>");
    expect(turn2Prompt).not.toContain(PNG_RED_1X1_BASE64);
    expect(turn2Prompt).toContain(PNG_BLUE_1X1_BASE64);
  } finally {
    session.cleanup();
  }
}, 120_000);

test("next estimate grows from a lower same-turn input token count rather than clearing calibration", async () => {
  // Step 2 lowers the anchor from 140,000 to 60,000. Reading medium.txt must not
  // trigger compaction (proving 140,000 was replaced), while omitting usage on
  // later large reads must still trigger compaction from the 60,000 anchor
  // (proving calibration was kept rather than cleared to null).
  const session = startCalibrationSession([
    { toolCallId: "read_small", readPath: "small.txt", inputTokens: 140_000 },
    { toolCallId: "read_medium", readPath: "medium.txt", inputTokens: 60_000 },
    { toolCallId: "read_big_1", readPath: "big1.txt" },
    { toolCallId: "read_big_2", readPath: "big2.txt" },
    { id: "ans_rollback", text: "ROLLBACK_GROWTH_DONE" },
  ]);
  try {
    writeSizedText(join(session.cwd, "small.txt"), "small", 1024);
    writeSizedText(join(session.cwd, "medium.txt"), "medium", 6 * 1024);
    writeSizedText(join(session.cwd, "big1.txt"), "big-1", 16 * 1024);
    writeSizedText(join(session.cwd, "big2.txt"), "big-2", 24 * 1024);

    const result = await session.ask(["Read small.txt, medium.txt, big1.txt, and big2.txt in order, then reply."]);
    expect(result.code, result.stderr).toBe(0);
    expect(result.json.final_output).toBe("ROLLBACK_GROWTH_DONE");
    expect(session.requests.length).toBe(5);
    expect(session.compactionAtChatCounts.length).toBeGreaterThanOrEqual(1);
    expect(session.compactionAtChatCounts[0]).toBe(4);
    expect(session.compactedCount(result.json.session_id)).toBeGreaterThanOrEqual(1);
    expect(JSON.stringify(session.requests[2]?.prompt ?? [])).not.toContain("<compacted_conversation>");
    expect(JSON.stringify(session.requests[3]?.prompt ?? [])).not.toContain("<compacted_conversation>");
    expect(JSON.stringify(session.requests[4]?.prompt ?? [])).toContain("<compacted_conversation>");
  } finally {
    session.cleanup();
  }
}, 120_000);

type PromptMessage = { role: string; content: unknown };

function stripCompactedBlocks(messages: PromptMessage[]): string {
  return JSON.stringify(messages).replace(/<compacted_conversation>[\s\S]*?<\/compacted_conversation>/g, "");
}

async function runMidTurnStepTail(withPriorTurn: boolean) {
  const root = mkdtempSync(join(tmpdir(), `fx-step-tail-${withPriorTurn ? "t2" : "t1"}-`));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const pad = (n: number) => String(n).padStart(2, "0");
  // Non-whitespace lines keep token estimation predictable (1 token per 4 bytes
  // plus the line number prefix added by read_file). With context_window 120k,
  // max_tokens 8k (usable 112k), auto_compact_percent 80 (compact_at 89.6k),
  // and ~5k fixed tokens, room is ~17.5k and floor(0.4 * room) is ~7k tokens:
  // enough for ~6 of the ~1k-token small steps, while 100% of room fits all.
  const bigCount = 6;
  const smallCount = 14;
  const files: string[] = [];
  for (let n = 1; n <= bigCount; n++) {
    const name = `big-${pad(n)}.txt`;
    const body = `BIG_STEP_${pad(n)}:${"b".repeat(227)}\n` + `${"b".repeat(239)}\n`.repeat(199);
    writeFileSync(join(cwd, name), body, { mode: 0o600 });
    files.push(name);
  }
  for (let n = 1; n <= smallCount; n++) {
    const name = `small-${pad(n)}.txt`;
    const body = `TAIL_STEP_${pad(n)}:${"s".repeat(226)}\n` + `${"s".repeat(239)}\n`.repeat(15);
    writeFileSync(join(cwd, name), body, { mode: 0o600 });
    files.push(name);
  }
  const model = "fixture/compaction-tail";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  let phase: "seed" | "tail" = withPriorTurn ? "seed" : "tail";
  let nextFile = 0;
  let summaryCalls = 0;
  const postCompactionPrompts: PromptMessage[][] = [];
  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw) as { tools?: unknown[]; toolChoice?: { type?: string }; prompt?: PromptMessage[] };
    const userText = lastUserText(request);
    if (
      (request.tools?.length === 0 && request.toolChoice?.type === "none") ||
      userText.includes("Write the compaction notes") ||
      userText.includes("Your notes")
    ) {
      summaryCalls += 1;
      const headings = turnHeadings(userText);
      return finalTextWithoutUsage(headings.length > 0 ? turnNotes(headings, "compacted earlier reads.") : "Turn in progress\nIn between: compacted earlier reads.");
    }
    if (phase === "seed") return finalTextWithoutUsage("TINY_TURN_ONE_REPLY");
    const prompt = request.prompt ?? [];
    if (JSON.stringify(prompt).includes("<compacted_conversation>")) {
      postCompactionPrompts.push(prompt);
      return finalTextWithoutUsage("TAIL_DONE");
    }
    if (nextFile >= files.length) return finalTextWithoutUsage("NO_COMPACTION");
    const path = files[nextFile]!;
    nextFile += 1;
    return fakeGatewayToolCall(`read_${nextFile}`, "read_file", { path });
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 120_000, max_tokens: 8_000 }] });
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    FX_HOME: join(home, ".fx"),
    TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-step-tail",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_MODEL: model,
    FX_AUTO_COMPACT_PERCENT: "80",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GEMINI_BASE_URL: gateway.baseUrl,
  };
  async function ask(args: string[], label: string) {
    const stdout = join(root, `${label}.stdout`);
    const stderr = join(root, `${label}.stderr`);
    const child = bunSpawnFx(["ask", "--json", ...args], { cwd, env, stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    let code: number;
    try { code = await child.exited; } finally { clearTimeout(timer); }
    const errText = readFileSync(stderr, "utf8");
    expect(code, errText).toBe(0);
    return JSON.parse(readFileSync(stdout, "utf8").trim().split("\n").at(-1)!) as { session_id: string; output?: string; final_output?: string };
  }
  try {
    let sessionId: string | undefined;
    if (withPriorTurn) {
      const seed = await ask(["TINY_TURN_ONE_PROMPT"], "seed");
      expect(seed.output ?? seed.final_output).toBe("TINY_TURN_ONE_REPLY");
      expect(summaryCalls).toBe(0);
      sessionId = seed.session_id;
      phase = "tail";
    }
    const result = await ask(sessionId ? ["--resume", sessionId, "Read the fixture files in order."] : ["Read the fixture files in order."], "tail");
    expect(result.output ?? result.final_output).toBe("TAIL_DONE");
    expect(postCompactionPrompts).toHaveLength(1);
    const checkpoints = endedLogLines(home, result.session_id).filter((line: { kind?: string }) => line.kind === "compacted");
    expect(checkpoints).toHaveLength(1);

    const prompt = postCompactionPrompts[0]!;
    const fullText = JSON.stringify(prompt);
    const outsideText = stripCompactedBlocks(prompt);
    const toolMessages = prompt.filter((message) => message.role === "tool");
    const toolText = JSON.stringify(toolMessages);
    expect(toolText).not.toContain("<compacted_conversation>");

    if (withPriorTurn) {
      expect(fullText).toContain("TINY_TURN_ONE_PROMPT");
      expect(outsideText).not.toContain("TINY_TURN_ONE_PROMPT");
      expect(outsideText).not.toContain("TINY_TURN_ONE_REPLY");
    }

    const smallReadBeforeCompaction = nextFile - bigCount;
    expect(smallReadBeforeCompaction).toBeGreaterThanOrEqual(10);
    expect(smallReadBeforeCompaction).toBeLessThanOrEqual(smallCount);

    const keptBig = Array.from({ length: bigCount }, (_, i) => i + 1).filter((n) => toolText.includes(`BIG_STEP_${pad(n)}:`));
    expect(keptBig).toEqual([]);
    expect(outsideText).not.toContain("BIG_STEP_");

    const keptSmall = Array.from({ length: smallCount }, (_, i) => i + 1).filter((n) => toolText.includes(`TAIL_STEP_${pad(n)}:`));
    const expectedSuffix = Array.from({ length: keptSmall.length }, (_, i) => smallReadBeforeCompaction - keptSmall.length + 1 + i);
    expect(keptSmall).toEqual(expectedSuffix);
    for (let n = 1; n <= smallReadBeforeCompaction - keptSmall.length; n++) {
      expect(outsideText).not.toContain(`TAIL_STEP_${pad(n)}:`);
    }
    expect(keptSmall.length, `keptSmall=${JSON.stringify(keptSmall)} of ${smallReadBeforeCompaction}`).toBeGreaterThanOrEqual(4);
    expect(keptSmall.length, `keptSmall=${JSON.stringify(keptSmall)} of ${smallReadBeforeCompaction}`).toBeLessThanOrEqual(8);
    expect(keptSmall.length).toBeLessThan(smallReadBeforeCompaction);
  } finally {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

test("mid-turn automatic compaction keeps a bounded suffix of recent tool steps in a lone turn", async () => {
  await runMidTurnStepTail(false);
}, 30_000);

test("mid-turn automatic compaction keeps a bounded suffix of recent tool steps when a later turn outgrows the kept budget", async () => {
  await runMidTurnStepTail(true);
}, 30_000);

async function runCompactionWithMalformedEarlierEntries(
  cases: Array<{ id: string; text: string; replyId: string }>,
): Promise<void> {
  const root = mkdtempSync(join(tmpdir(), "fx-policy-earlier-prefix-"));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  const model = "fixture/compaction";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
  let phase = "seed";
  let turnToolCalls = 0;
  let summaryCalls = 0;
  let activeReplyId = "R10";
  const gateway = startDynamicFakeGateway((body: string) => {
    const request = JSON.parse(body);
    if (request.tools?.length === 0 && request.toolChoice?.type === "none") {
      summaryCalls += 1;
      return fakeGatewayFinalText(
        `Turn 1\nIn between: checked status.\nT1: checked status\n\nRules:\n- ${activeReplyId}: keep`,
      );
    }
    if (phase === "seed" || phase === "grow") {
      if (turnToolCalls === 0) {
        turnToolCalls += 1;
        return fakeGatewayToolCall(`call_${phase}`, "ask_user_question", {
          questions: [{ question: "Continue?", options: [{ label: "yes" }, { label: "no" }] }],
        });
      }
      return finalTextWithoutUsage(BIG_REPLY);
    }
    return fakeGatewayFinalText("AFTER_REWRITE_OK");
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: 128000, max_tokens: 8192 }] });
  const traceLog = join(root, "trace.log");
  const env = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-compaction-prefix",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_MODEL: model,
    FX_TRACE_LOG: traceLog,
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
  };
  async function askRaw(args: string[], label: string) {
    const stdout = join(root, `${label}.stdout`);
    const stderr = join(root, `${label}.stderr`);
    const child = bunSpawnFx(["ask", "--json", ...args], {
      cwd,
      env,
      stdin: "ignore",
      stdout: Bun.file(stdout),
      stderr: Bun.file(stderr),
    });
    const timer = setTimeout(() => child.kill("SIGKILL"), 30_000);
    try {
      const code = await child.exited;
      return { code, stdout: readFileSync(stdout, "utf8"), stderr: readFileSync(stderr, "utf8") };
    } finally {
      clearTimeout(timer);
    }
  }
  try {
    turnToolCalls = 0;
    phase = "seed";
    const seed = await askRaw(["First large turn."], "seed");
    expect(seed.code, `seed failed trace=${traceLog}\n${seed.stderr}`).toBe(0);
    const id = (JSON.parse(seed.stdout) as { session_id: string }).session_id;

    // Second turn triggers the first compaction and appends another large turn with a tool call.
    turnToolCalls = 0;
    phase = "grow";
    const grow = await askRaw(["--resume", id, "Second large turn."], "grow");
    expect(grow.code, `grow failed trace=${traceLog}\n${grow.stderr}`).toBe(0);
    const beforeLog = readFileSync(join(sessionDir(home, id), "log.jsonl"));

    for (let i = 0; i < cases.length; i += 1) {
      const c = cases[i]!;
      writeFileSync(join(sessionDir(home, id), "log.jsonl"), beforeLog);
      let rewritten = 0;
      rebuildLog(home, id, (line) => {
        if (line.kind !== "compacted" || typeof line.data?.summary !== "string") return line;
        const summary: string = line.data.summary;
        if (!summary.startsWith(checkpointMarker)) return line;
        const payload = JSON.parse(summary.slice(checkpointMarker.length));
        payload.entries = [{ id: c.id, text: c.text }];
        rewritten += 1;
        return { ...line, data: { ...line.data, summary: `${checkpointMarker}${JSON.stringify(payload)}` } };
      });
      expect(rewritten).toBeGreaterThanOrEqual(1);
      activeReplyId = c.replyId;
      phase = "after";
      const summaryBefore = summaryCalls;
      const res = await askRaw(["--resume", id, `Continue case ${i}.`], `after_${i}`);
      expect(res.stderr, `case=${i} (${JSON.stringify(c)}) trace=${traceLog}`).not.toContain("panic:");
      expect(res.code, `case=${i} (${JSON.stringify(c)}) trace=${traceLog}\n${res.stderr}`).toBe(1);
      expect((JSON.parse(res.stdout) as { error?: string }).error, `case=${i}`).toBe("InvalidCheckpoint");
      expect(summaryCalls, `case=${i} did not run second compaction`).toBeGreaterThan(summaryBefore);
      expect(existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl"))).toBe(false);
    }
  } finally {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

test("automatic compaction does not crash when an earlier checkpoint entry is shorter than its ID", async () => {
  await runCompactionWithMalformedEarlierEntries([{ id: "R10", text: "x", replyId: "R10" }]);
}, 120_000);

test("outside fuzz (fixed seed): compaction tolerates earlier checkpoint entries whose text lacks their ID prefix", async () => {
  const SEED = 14162026;
  let state = SEED;
  const next = (): number => {
    state = (state + 0x6d2b79f5) | 0;
    let t = Math.imul(state ^ (state >>> 15), 1 | state);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
  const texts = ["", "x", "Z", "XX: keep", "short"] as const;
  const cases = Array.from({ length: 4 }, (_, i) => {
    const num = 10 + Math.floor(next() * 90);
    const id = i === 0 ? "R10" : `R${num}`;
    const text = i === 0 ? "x" : texts[Math.floor(next() * texts.length)]!;
    return { id, text, replyId: id };
  });
  await runCompactionWithMalformedEarlierEntries(cases);
}, 180_000);

function estimateTextTokens(text: string): number {
  const bytes = Buffer.from(text, "utf8");
  let settled = 0;
  let span = 0;
  for (let i = 0; i < bytes.length; i++) {
    const b = bytes[i]!;
    if (b === 0x20 || (b >= 0x09 && b <= 0x0d)) {
      if (span > 0) {
        settled += Math.floor(span / 4) + (span % 4 !== 0 ? 1 : 0);
        span = 0;
      }
    } else {
      span++;
    }
  }
  if (span > 0) settled += Math.floor(span / 4) + (span % 4 !== 0 ? 1 : 0);
  return settled;
}

function flattenPromptText(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map(flattenPromptText).join("");
  if (content && typeof content === "object") {
    const obj = content as Record<string, unknown>;
    return `${flattenPromptText(obj.text)}${flattenPromptText(obj.value)}${flattenPromptText(obj.content)}`;
  }
  return "";
}

function findShellToolResult(request: { prompt?: PromptMessage[] }, callId: string): string | null {
  for (const message of request.prompt ?? []) {
    if (!Array.isArray(message.content)) continue;
    for (const part of message.content as Array<Record<string, unknown>>) {
      if (part.type === "tool-result" && part.toolCallId === callId) return flattenPromptText(part.output);
    }
  }
  return null;
}

function makeShellPayload60k(index: number): string {
  const tag = String(index).padStart(2, "0");
  const fill = String.fromCharCode(0x61 + (index % 26));
  const rows = [`CMD_${tag}_HEAD`];
  for (let r = 0; r < 250; r++) rows.push(`c${tag}-r${String(r).padStart(3, "0")}:${fill.repeat(230)}`);
  rows.push(`CMD_${tag}_TAIL`);
  return `${rows.join("\n")}\n`;
}

function buildShellCompactionEnv(
  root: string,
  home: string,
  model: string,
  baseUrl: string,
  chatUrl: string,
  tracePath: string,
): Record<string, string> {
  return {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: home,
    FX_HOME: join(home, ".fx"),
    TMPDIR: root,
    AI_GATEWAY_API_KEY: "synthetic-shell-compaction",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_MODEL: model,
    FX_AUTO_COMPACT_PERCENT: "80",
    FX_GATEWAY_BASE_URL: baseUrl,
    FX_GATEWAY_CHAT_URL: chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${baseUrl}/coding-agent/v1/models`,
    FX_TRACE_LOG: tracePath,
    FX_TRACE_SCOPES: "tool,shell,session,context_compaction",
  };
}

test("shell 50x60 KB inline outputs trigger automatic compaction and keep every request within context_window", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-shell-50x60k-"));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  const tracePath = join(root, "trace.log");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });

  const commandCount = 50;
  for (let i = 0; i < commandCount; i++) {
    writeFileSync(join(cwd, `cmd-${String(i).padStart(2, "0")}.txt`), makeShellPayload60k(i), { mode: 0o600 });
  }
  const model = "fixture/shell-50x60k";
  const contextWindow = 128_000;
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });

  let issued = 0;
  let summaryCalls = 0;
  let maxRequestBytes = 0;
  let maxRequestTokens = 0;
  const overWindow: Array<{ kind: string; bytes: number; tokens: number }> = [];
  const resultFailures: string[] = [];
  const requestStats: Array<{ kind: string; bytes: number; tokens: number }> = [];
  let inlineObserved = 0;
  let lastChecked = -1;

  const gateway = startDynamicFakeGateway((raw: string) => {
    const request = JSON.parse(raw) as { tools?: unknown[]; toolChoice?: { type?: string }; prompt?: PromptMessage[] };
    const userText = lastUserText(request);
    const isSummary =
      (request.tools?.length === 0 && request.toolChoice?.type === "none") ||
      userText.includes("Write the compaction notes") ||
      userText.includes("Your notes");
    const kind = isSummary ? "summary" : "agent";
    const bytes = Buffer.byteLength(raw, "utf8");
    const tokens = estimateTextTokens(raw);
    requestStats.push({ kind, bytes, tokens });
    if (bytes > maxRequestBytes) maxRequestBytes = bytes;
    if (tokens > maxRequestTokens) maxRequestTokens = tokens;
    if (tokens > contextWindow) overWindow.push({ kind, bytes, tokens });

    if (isSummary) {
      summaryCalls += 1;
      const headings = turnHeadings(userText);
      return finalTextWithoutUsage(
        headings.length > 0
          ? turnNotes(headings, "compacted earlier shell outputs.")
          : "Turn in progress\nIn between: compacted earlier shell outputs.",
      );
    }

    if (issued > 0 && lastChecked < issued - 1) {
      const prevIdx = issued - 1;
      lastChecked = prevIdx;
      const tag = String(prevIdx).padStart(2, "0");
      const out = findShellToolResult(request, `sh_${tag}`);
      if (out === null) {
        resultFailures.push(`missing tool result for sh_${tag} on step ${issued}`);
      } else {
        inlineObserved += 1;
        const outBytes = Buffer.byteLength(out, "utf8");
        const parsed = parseShellResult(out);
        if (outBytes > 64 * 1024) resultFailures.push(`sh_${tag}: bytes=${outBytes} > 64 KiB`);
        if (parsed.output_truncated !== undefined) resultFailures.push(`sh_${tag}: unexpectedly truncated`);
        if (parsed.full_output_handle !== undefined) resultFailures.push(`sh_${tag}: unexpected full_output_handle`);
        if (!parsed.output_delta?.includes(`CMD_${tag}_HEAD`) || !parsed.output_delta?.includes(`CMD_${tag}_TAIL`)) {
          resultFailures.push(`sh_${tag}: missing head/tail marker`);
        }
      }
    }

    if (issued >= commandCount) return finalTextWithoutUsage("ALL_50_SHELL_DONE");
    const nextTag = String(issued).padStart(2, "0");
    issued += 1;
    return fakeGatewayToolCall(`sh_${nextTag}`, "shell", {
      action: "run",
      command: `cat cmd-${nextTag}.txt`,
      profile: "clean",
    });
  }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: contextWindow, max_tokens: 8_192 }] });

  let passed = false;
  try {
    const stdout = join(root, "ask.stdout");
    const stderr = join(root, "ask.stderr");
    const env = buildShellCompactionEnv(root, home, model, gateway.baseUrl, gateway.chatUrl, tracePath);
    const child = bunSpawnFx(["ask", "--json", "--full-access", "Run all 50 shell commands."], {
      cwd,
      env,
      stdin: "ignore",
      stdout: Bun.file(stdout),
      stderr: Bun.file(stderr),
    });
    const timer = setTimeout(() => child.kill("SIGKILL"), 90_000);
    let code: number;
    try { code = await child.exited; } finally { clearTimeout(timer); }
    const errText = readFileSync(stderr, "utf8");
    expect(code, `exit=${code} trace=${tracePath}\n${errText}`).toBe(0);

    const answer = JSON.parse(readFileSync(stdout, "utf8").trim().split("\n").at(-1)!) as {
      session_id: string;
      output?: string;
      final_output?: string;
    };
    expect(answer.output ?? answer.final_output).toBe("ALL_50_SHELL_DONE");
    expect(issued).toBe(commandCount);
    expect(inlineObserved).toBe(commandCount);
    expect(resultFailures).toEqual([]);
    expect(overWindow, `maxBytes=${maxRequestBytes} maxTokens=${maxRequestTokens} trace=${tracePath}`).toEqual([]);
    expect(maxRequestBytes).toBeLessThan(600_000);

    const compacted = endedLogLines(home, answer.session_id).filter((line: any) => line.kind === "compacted");
    expect(compacted.length, `summaryCalls=${summaryCalls} trace=${tracePath}`).toBeGreaterThanOrEqual(1);

    const logText = readFileSync(join(sessionDir(home, answer.session_id), "log.jsonl"), "utf8");
    expect(logText).not.toContain('"type":"tool_result_view_cap"');

    const traceText = existsSync(tracePath) ? readFileSync(tracePath, "utf8") : "";
    expect(traceText, `trace=${tracePath}`).toContain("decision=compact");
    expect(traceText, `trace=${tracePath}`).toContain("committed");
    expect(traceText).not.toContain("overflow_without_compaction");
    expect(traceText).not.toContain("overflow_recovery_incomplete");
    expect(traceText).not.toContain("transaction_failed");
    expect(traceText).not.toContain("model-facing tool result truncated label=shell");
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else {
      writeFileSync(join(root, "stats.json"), JSON.stringify({ issued, summaryCalls, maxRequestBytes, maxRequestTokens, overWindow, resultFailures, requestStats }, null, 2));
      console.error(`shell 50x60k evidence retained: ${root}`);
    }
  }
}, 120_000);

test("small context windows keep shell requests within context_window and honor max_tool_result_bytes", async () => {
  const scenarios: Array<{
    label: string;
    contextWindow: number;
    maxTokens: number;
    commandCount: number;
    maxToolResultBytes?: number;
  }> = [
    { label: "ctx-32k", contextWindow: 32_768, maxTokens: 2_048, commandCount: 4 },
    { label: "ctx-16k", contextWindow: 16_384, maxTokens: 1_024, commandCount: 1 },
    { label: "ctx-16k-cap8k", contextWindow: 16_384, maxTokens: 1_024, commandCount: 1, maxToolResultBytes: 8_192 },
  ];

  for (const sc of scenarios) {
    const root = mkdtempSync(join(tmpdir(), `fx-shell-${sc.label}-`));
    const home = join(root, "home");
    const cwd = join(root, "workspace");
    const tracePath = join(root, "trace.log");
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(cwd, { mode: 0o700 });
    for (let i = 0; i < sc.commandCount; i++) {
      writeFileSync(join(cwd, `cmd-${String(i).padStart(2, "0")}.txt`), makeShellPayload60k(i), { mode: 0o600 });
    }
    if (sc.maxToolResultBytes !== undefined) {
      writeFileSync(join(cwd, ".fx.json"), JSON.stringify({ max_tool_result_bytes: sc.maxToolResultBytes }));
    }
    const model = `fixture/shell-${sc.label}`;
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });

    let issued = 0;
    let summaryCalls = 0;
    let firstResultBytes = 0;
    let firstResultHandle = false;
    let firstResultTruncated = false;
    const stats: Array<{ kind: string; bytes: number; tokens: number }> = [];
    const overWindow: Array<{ kind: string; bytes: number; tokens: number }> = [];
    const gateway = startDynamicFakeGateway((raw: string) => {
      const request = JSON.parse(raw) as { tools?: unknown[]; toolChoice?: { type?: string }; prompt?: PromptMessage[] };
      const userText = lastUserText(request);
      const isSummary =
        (request.tools?.length === 0 && request.toolChoice?.type === "none") ||
        userText.includes("Write the compaction notes") ||
        userText.includes("Your notes");
      const kind = isSummary ? "summary" : "agent";
      const bytes = Buffer.byteLength(raw, "utf8");
      const tokens = estimateTextTokens(raw);
      stats.push({ kind, bytes, tokens });
      if (tokens > sc.contextWindow) overWindow.push({ kind, bytes, tokens });

      if (isSummary) {
        summaryCalls += 1;
        const headings = turnHeadings(userText);
        return finalTextWithoutUsage(
          headings.length > 0
            ? turnNotes(headings, "compacted earlier shell output.")
            : "Turn in progress\nIn between: compacted earlier shell output.",
        );
      }

      if (issued === 1 && firstResultBytes === 0) {
        const out = findShellToolResult(request, "sh_00");
        if (out !== null) {
          firstResultBytes = Buffer.byteLength(out, "utf8");
          const parsed = parseShellResult(out);
          firstResultTruncated = parsed.output_truncated === true;
          firstResultHandle = parsed.full_output_handle !== undefined;
        }
      }
      if (issued >= sc.commandCount) return finalTextWithoutUsage(`SMALL_${sc.label}_DONE`);
      const nextTag = String(issued).padStart(2, "0");
      issued += 1;
      return fakeGatewayToolCall(`sh_${nextTag}`, "shell", {
        action: "run",
        command: `cat cmd-${nextTag}.txt`,
        profile: "clean",
      });
    }, { models: [{ id: model, type: "language", tags: ["tool-use"], context_window: sc.contextWindow, max_tokens: sc.maxTokens }] });

    let passed = false;
    try {
      const stdout = join(root, "ask.stdout");
      const stderr = join(root, "ask.stderr");
      const env = buildShellCompactionEnv(root, home, model, gateway.baseUrl, gateway.chatUrl, tracePath);
      const child = bunSpawnFx(["ask", "--json", "--full-access", `Run ${sc.label}.`], {
        cwd,
        env,
        stdin: "ignore",
        stdout: Bun.file(stdout),
        stderr: Bun.file(stderr),
      });
      const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
      let code: number;
      try { code = await child.exited; } finally { clearTimeout(timer); }
      const outText = existsSync(stdout) ? readFileSync(stdout, "utf8").trim() : "";
      const errText = existsSync(stderr, "utf8") ? readFileSync(stderr, "utf8") : "";
      expect(overWindow, `${sc.label}: stats=${JSON.stringify(stats)} trace=${tracePath}`).toEqual([]);
      expect(errText, `${sc.label}: trace=${tracePath}`).not.toContain("panic:");
      expect(existsSync(join(home, ".fx", "diagnostics", "last-crash.jsonl"))).toBe(false);
      expect(code, `${sc.label}: exit=${code} out=${outText.slice(0, 500)} err=${errText.slice(0, 500)} stats=${JSON.stringify(stats)} trace=${tracePath}`).toBe(0);
      const answer = JSON.parse(outText.split("\n").at(-1)!) as {
        session_id: string;
        output?: string;
        final_output?: string;
      };
      expect(answer.output ?? answer.final_output).toBe(`SMALL_${sc.label}_DONE`);
      expect(existsSync(tracePath), `${sc.label}: missing trace log at ${tracePath}`).toBe(true);
      const traceText = readFileSync(tracePath, "utf8");
      expect(traceText.length, `${sc.label}: empty trace log at ${tracePath}`).toBeGreaterThan(0);
      expect(traceText, `${sc.label}: trace=${tracePath}`).not.toContain("model-facing tool result truncated label=shell");
      const logText = readFileSync(join(sessionDir(home, answer.session_id), "log.jsonl"), "utf8");
      expect(logText, `${sc.label}: trace=${tracePath}`).not.toContain('"type":"tool_result_view_cap"');
      if (sc.maxToolResultBytes === undefined) {
        expect(traceText, `${sc.label}: trace=${tracePath}`).toContain("decision=compact");
        expect(traceText, `${sc.label}: trace=${tracePath}`).toContain("committed");
      }
      if (sc.label === "ctx-32k") {
        expect(firstResultBytes, `${sc.label}: trace=${tracePath}`).toBeGreaterThan(48 * 1024);
        expect(firstResultBytes, `${sc.label}: trace=${tracePath}`).toBeLessThanOrEqual(64 * 1024);
        expect(firstResultTruncated, `${sc.label}: trace=${tracePath}`).toBe(false);
      }
      if (sc.maxToolResultBytes !== undefined) {
        expect(firstResultBytes, `${sc.label}: expected capped result`).toBeGreaterThan(0);
        expect(firstResultBytes).toBeLessThanOrEqual(sc.maxToolResultBytes);
        expect(firstResultTruncated).toBe(true);
        expect(firstResultHandle).toBe(true);
      }
      passed = true;
    } finally {
      gateway.stop();
      if (passed) rmSync(root, { recursive: true, force: true });
      else {
        writeFileSync(join(root, "stats.json"), JSON.stringify({ sc, issued, summaryCalls, firstResultBytes, firstResultTruncated, firstResultHandle, stats, overWindow }, null, 2));
        console.error(`small-context evidence retained (${sc.label}): ${root}`);
      }
    }
  }
}, 120_000);

type DecisionTrace = {
  decision: string;
  overflow: boolean;
  request_bytes: number;
  estimated_tokens: number;
  text_tokens: number;
  has_images: boolean;
  prior_input_tokens: number | null;
  usable_tokens: number | null;
  compact_at_tokens: number | null;
  raw: string;
};

function parseDecisionTraces(tracePath: string): DecisionTrace[] {
  if (!existsSync(tracePath)) return [];
  const lines = readFileSync(tracePath, "utf8").split("\n");
  const out: DecisionTrace[] = [];
  for (const line of lines) {
    if (!line.includes("decision=") || !line.includes("estimated_tokens=")) continue;
    const get = (key: string): string | undefined => {
      const m = new RegExp(`(?:^|\\s)${key}=([^\\s]+)`).exec(line);
      return m?.[1];
    };
    const optNum = (key: string): number | null => {
      const v = get(key);
      if (!v || v === "none" || v === "null" || v === "-") return null;
      const n = Number(v);
      return Number.isFinite(n) ? n : null;
    };
    out.push({
      decision: get("decision") ?? "",
      overflow: get("overflow") === "true",
      request_bytes: Number(get("request_bytes") ?? 0),
      estimated_tokens: Number(get("estimated_tokens") ?? 0),
      text_tokens: Number(get("text_tokens") ?? 0),
      has_images: get("has_images") === "true",
      prior_input_tokens: optNum("prior_input_tokens"),
      usable_tokens: optNum("usable_tokens"),
      compact_at_tokens: optNum("compact_at_tokens"),
      raw: line,
    });
  }
  return out;
}

function measureGatewayBodyOutside(raw: string): { visibleTokens: number; opaqueBytes: number; imageCount: number } {
  let opaqueBytes = 0;
  let imageCount = 0;
  let stripped = raw.replace(/"(reasoningEncryptedContent|thoughtSignature)":"(OPQ_[^"]*)"/g, (_m, key: string, val: string) => {
    opaqueBytes += val.length;
    return `"${key}":""`;
  });
  stripped = stripped.replace(/"data":\{"type":"data","data":"([A-Za-z0-9+/=]+)"\}/g, () => {
    imageCount += 1;
    return '"data":{"type":"data","data":""}';
  });
  return { visibleTokens: estimateTextTokens(stripped), opaqueBytes, imageCount };
}

function isSummaryRequest(raw: string): boolean {
  const req = JSON.parse(raw) as { tools?: unknown[]; toolChoice?: { type?: string }; prompt?: unknown[] };
  if (req.tools?.length === 0 && req.toolChoice?.type === "none") return true;
  const text = JSON.stringify(req.prompt ?? []);
  return text.includes("You write compaction notes") || text.includes("Write the compaction notes");
}

function makeOpaqueSse(opts: {
  id: string;
  cipher?: string;
  opaqueKind?: "openai" | "google" | "googleVertex";
  plainReasoning?: string;
  readPath?: string;
  text?: string;
  inputTokens?: number;
  outputTokens?: number;
}): Response {
  const events: object[] = [];
  if (opts.cipher !== undefined || opts.plainReasoning !== undefined) {
    events.push({ type: "reasoning-start", id: `r_${opts.id}` });
    if (opts.plainReasoning) {
      events.push({ type: "reasoning-delta", id: `r_${opts.id}`, delta: opts.plainReasoning });
    }
    const providerMetadata =
      opts.cipher === undefined
        ? undefined
        : opts.opaqueKind === "google"
          ? { google: { thoughtSignature: opts.cipher } }
          : opts.opaqueKind === "googleVertex"
            ? { googleVertex: { thoughtSignature: opts.cipher } }
            : { openai: { reasoningEncryptedContent: opts.cipher } };
    events.push({
      type: "reasoning-end",
      id: `r_${opts.id}`,
      ...(providerMetadata ? { providerMetadata } : {}),
    });
  }
  const usage =
    opts.inputTokens === undefined
      ? undefined
      : { inputTokens: { total: opts.inputTokens }, outputTokens: { total: opts.outputTokens ?? 20 } };
  if (opts.readPath !== undefined) {
    events.push({ type: "tool-call", toolCallId: `tc_${opts.id}`, toolName: "read_file", input: { path: opts.readPath } });
    events.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, ...(usage ? { usage } : {}) });
  } else {
    events.push({ type: "text-delta", id: `t_${opts.id}`, delta: opts.text ?? "OK" });
    events.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, ...(usage ? { usage } : {}) });
  }
  return fakeGatewaySse(events);
}

function makeTokenAlignedFile(tag: string, bytes: number): string {
  // 7 non-whitespace bytes + 1 whitespace = 8 bytes = 2 tokens (4 B/tok).
  // 128-byte lines avoid any single-line truncation in read_file.
  const line = "abcdefg ".repeat(15) + "abcdefg\n";
  const header = `${tag.padEnd(7, "z").slice(0, 7)}\n`;
  let out = header;
  while (out.length < bytes) out += line;
  return out.slice(0, bytes);
}

function mulberry32(seed: number): () => number {
  let a = seed >>> 0;
  return () => {
    a = (a + 0x6d2b79f5) >>> 0;
    let t = Math.imul(a ^ (a >>> 15), 1 | a);
    t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
    return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
  };
}

async function runOpaqueAsk(opts: {
  root: string;
  home: string;
  cwd: string;
  model: string;
  baseUrl: string;
  chatUrl: string;
  tracePath: string;
  args: string[];
  label: string;
  bin?: string;
  stdinPrompt?: string;
}) {
  const stdout = join(opts.root, `${opts.label}.stdout`);
  const stderr = join(opts.root, `${opts.label}.stderr`);
  const input = join(opts.root, `${opts.label}.input`);
  if (opts.stdinPrompt !== undefined) writeFileSync(input, opts.stdinPrompt, { mode: 0o600 });
  const env: Record<string, string> = {
    PATH: process.env.PATH ?? "/usr/bin:/bin",
    HOME: opts.home,
    FX_HOME: join(opts.home, ".fx"),
    TMPDIR: opts.root,
    AI_GATEWAY_API_KEY: "synthetic-opaque-reasoning",
    FX_DISABLE_KEYCHAIN: "1",
    FX_E2E_DISABLE_DOTENV: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_MODEL: opts.model,
    FX_AUTO_COMPACT_PERCENT: "80",
    FX_TRACE_LOG: opts.tracePath,
    FX_TRACE_SCOPES: "context_compaction",
    FX_GATEWAY_BASE_URL: opts.baseUrl,
    FX_GATEWAY_CHAT_URL: opts.chatUrl,
    FX_TEST_GATEWAY_CHAT_URL: opts.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${opts.baseUrl}/coding-agent/v1/models`,
  };
  const child = bunSpawnFx(["ask", "--auto", "--json", ...opts.args], {
    cwd: opts.cwd,
    env,
    bin: opts.bin,
    stdin: opts.stdinPrompt === undefined ? "ignore" : Bun.file(input),
    stdout: Bun.file(stdout),
    stderr: Bun.file(stderr),
  });
  const timer = setTimeout(() => child.kill("SIGKILL"), 60_000);
  try {
    const code = await child.exited;
    const outText = existsSync(stdout) ? readFileSync(stdout, "utf8").trim() : "";
    const errText = existsSync(stderr) ? readFileSync(stderr, "utf8") : "";
    return {
      code,
      errText,
      outText,
      json: outText ? JSON.parse(outText.split("\n").at(-1)!) : null,
    };
  } finally {
    clearTimeout(timer);
  }
}

test("opaque reasoning: real fx does not inflate estimate or compact early", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-opaque-e2e-"));
  const home = join(root, "home");
  const cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(cwd, "tiny.txt"), "tiny content ok\n", { mode: 0o600 });
  writeFileSync(join(cwd, "img1.png"), Buffer.from(PNG_RED_1X1_BASE64, "base64"), { mode: 0o600 });

  const modelA = "openai/opaque-reg-a";
  const modelB = "openai/opaque-reg-b";
  const modelC1 = "openai/opaque-reg-c1";
  const modelC2 = "openai/opaque-reg-c2";
  const modelPlain = "openai/opaque-reg-plain";
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: modelA, auto_upgrade: false }), { mode: 0o600 });

  const turnBodies: string[] = [];
  let summaryCalls = 0;
  let handler: (raw: string) => Response = () => makeOpaqueSse({ id: "fallback", text: "FALLBACK" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      if (isSummaryRequest(raw)) {
        summaryCalls += 1;
        return finalTextWithoutUsage("Turn 1\nIn between: compacted.");
      }
      turnBodies.push(raw);
      return handler(raw);
    },
    {
      models: [
        { id: modelA, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 100_000, max_tokens: 8_000 },
        { id: modelB, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 60_000, max_tokens: 8_000 },
        { id: modelC1, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 200_000, max_tokens: 8_000 },
        { id: modelC2, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 200_000, max_tokens: 8_000 },
        { id: modelPlain, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_000 },
      ],
    },
  );

  let passed = false;
  try {
    // Sub-case A: 31,317 vs 13,057 (2.40x).
    {
      const traceA = join(root, "trace-a.log");
      turnBodies.length = 0;
      let step = 0;
      const cipher73k = "OPQ_A1_" + "Q".repeat(72_993);
      handler = () => {
        step += 1;
        if (step === 1) return makeOpaqueSse({ id: "a1", cipher: cipher73k, readPath: "tiny.txt", inputTokens: 13_057, outputTokens: 40 });
        return makeOpaqueSse({ id: "a2", text: "OPAQUE_A_DONE", inputTokens: 13_150, outputTokens: 20 });
      };
      const promptA = "Read tiny.txt then reply. " + "x".repeat(36_000);
      const res = await runOpaqueAsk({ root, home, cwd, model: modelA, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceA, args: [], label: "case-a", stdinPrompt: promptA });
      expect(res.code, `case-a trace=${traceA} err=${res.errText}`).toBe(0);
      expect(res.json.final_output ?? res.json.output).toBe("OPAQUE_A_DONE");
      expect(turnBodies.length).toBe(2);
      expect(turnBodies[1], `case-a trace=${traceA}`).toContain("OPQ_A1_");
      const decisions = parseDecisionTraces(traceA);
      expect(decisions.length, `case-a trace=${traceA}`).toBeGreaterThanOrEqual(2);
      // First request has no prior usage (uncalibrated).
      expect(decisions[0]!.prior_input_tokens, decisions[0]!.raw).toBeNull();
      expect(decisions[0]!.estimated_tokens, decisions[0]!.raw).toBe(decisions[0]!.text_tokens);
      // Second request adds 73 KB cipher: stays near 13,057, not > 20,000.
      const d1 = decisions[1]!;
      expect(d1.prior_input_tokens, d1.raw).toBe(13_057);
      expect(d1.estimated_tokens, `case-a inflated: ${d1.raw} trace=${traceA}`).toBeGreaterThanOrEqual(13_057);
      expect(d1.estimated_tokens, `case-a inflated: ${d1.raw} trace=${traceA}`).toBeLessThanOrEqual(14_200);
      // Exact provider usage preserved on saved model calls and JSON output.
      const savedInputs = endedLogLines(home, res.json.session_id)
        .filter((l: any) => l.kind === "item" && l.type === "model_call" && l.data?.purpose === "turn")
        .map((l: any) => l.data.input_tokens);
      expect(savedInputs).toEqual([13_057, 13_150]);
      expect(res.json.usage.input_tokens).toBe(13_057 + 13_150);
    }

    // Sub-case B: 44,799 vs 31,316 (+43.1%) does not compact early on a 60,000-window model.
    {
      const traceB = join(root, "trace-b.log");
      turnBodies.length = 0;
      summaryCalls = 0;
      let step = 0;
      const cipher54k = "OPQ_B1_" + "Q".repeat(53_993);
      handler = () => {
        step += 1;
        if (step === 1) return makeOpaqueSse({ id: "b1", cipher: cipher54k, readPath: "tiny.txt", inputTokens: 31_316 });
        return makeOpaqueSse({ id: "b2", text: "OPAQUE_B_DONE", inputTokens: 31_450 });
      };
      const promptB = "Read tiny.txt then reply. " + "x".repeat(108_000);
      const res = await runOpaqueAsk({ root, home, cwd, model: modelB, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceB, args: [], label: "case-b", stdinPrompt: promptB });
      expect(res.code, `case-b trace=${traceB} err=${res.errText}`).toBe(0);
      expect(res.json.final_output ?? res.json.output).toBe("OPAQUE_B_DONE");
      const decisions = parseDecisionTraces(traceB);
      expect(summaryCalls, `case-b compacted early: trace=${traceB}`).toBe(0);
      expect(decisions.map((d) => d.decision), `case-b decisions: ${decisions.map((d) => d.raw).join("\n")}`).toEqual(["no_op", "no_op"]);
      expect(decisions[1]!.estimated_tokens, decisions[1]!.raw).toBeGreaterThanOrEqual(31_316);
      expect(decisions[1]!.estimated_tokens, decisions[1]!.raw).toBeLessThanOrEqual(33_000);
    }

    // Sub-case C: image beside encrypted reasoning, --resume anchor, and model switch reset.
    {
      const traceC1 = join(root, "trace-c1.log");
      turnBodies.length = 0;
      let step = 0;
      const cipher73k = "OPQ_C1_" + "Q".repeat(72_993);
      handler = () => {
        step += 1;
        if (step === 1) return makeOpaqueSse({ id: "c1", cipher: cipher73k, readPath: "tiny.txt", inputTokens: 15_000 });
        if (step === 2) return makeOpaqueSse({ id: "c2", cipher: cipher73k, text: "IMG_OPAQUE_T1", inputTokens: 15_150 });
        if (step === 3) return makeOpaqueSse({ id: "c3", text: "IMG_OPAQUE_T2", inputTokens: 15_300 });
        return makeOpaqueSse({ id: "c4", text: "IMG_OPAQUE_SWITCH", inputTokens: 9_000 });
      };
      const t1 = await runOpaqueAsk({ root, home, cwd, model: modelC1, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceC1, args: ["--image", join(cwd, "img1.png"), "Inspect img1 and read tiny.txt."], label: "case-c1" });
      expect(t1.code, `case-c1 trace=${traceC1} err=${t1.errText}`).toBe(0);
      const dC1 = parseDecisionTraces(traceC1);
      expect(dC1.length).toBeGreaterThanOrEqual(2);
      expect(dC1[1]!.has_images).toBe(true);
      expect(dC1[1]!.estimated_tokens, dC1[1]!.raw).toBeGreaterThanOrEqual(15_000);
      expect(dC1[1]!.estimated_tokens, dC1[1]!.raw).toBeLessThanOrEqual(16_500);

      const traceC2 = join(root, "trace-c2.log");
      const t2 = await runOpaqueAsk({ root, home, cwd, model: modelC1, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceC2, args: ["--resume", t1.json.session_id, "Continue after resume."], label: "case-c2" });
      expect(t2.code, `case-c2 trace=${traceC2} err=${t2.errText}`).toBe(0);
      const dC2 = parseDecisionTraces(traceC2);
      expect(dC2[0]!.prior_input_tokens, dC2[0]!.raw).toBe(15_150);
      expect(dC2[0]!.estimated_tokens, dC2[0]!.raw).toBeGreaterThanOrEqual(15_150);
      expect(dC2[0]!.estimated_tokens, dC2[0]!.raw).toBeLessThanOrEqual(17_500);

      const traceC3 = join(root, "trace-c3.log");
      const beforeSwitchCount = turnBodies.length;
      const t3 = await runOpaqueAsk({ root, home, cwd, model: modelC2, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceC3, args: ["--resume", t1.json.session_id, "Switch to model c2."], label: "case-c3" });
      expect(t3.code, `case-c3 trace=${traceC3} err=${t3.errText}`).toBe(0);
      const dC3 = parseDecisionTraces(traceC3);
      expect(dC3[0]!.prior_input_tokens, dC3[0]!.raw).toBeNull();
      expect(turnBodies[beforeSwitchCount], `model switch kept replay trace=${traceC3}`).not.toContain("OPQ_C1_");
    }

    // Sub-case D: legacy pre-fix session JSON with opaque_bytes omitted skips stale calibration
    // instead of underflowing to 1 when the resumed request still carries 400 KB cipher.
    {
      const traceD1 = join(root, "trace-d1.log");
      let step = 0;
      const cipher400k = "OPQ_D1_" + "Q".repeat(399_993);
      handler = () => {
        step += 1;
        if (step === 1) return makeOpaqueSse({ id: "d1", cipher: cipher400k, text: "LEGACY_SEED_DONE", inputTokens: 5_000 });
        return makeOpaqueSse({ id: "d2", text: "LEGACY_RESUME_DONE", inputTokens: 5_100 });
      };
      const seed = await runOpaqueAsk({ root, home, cwd, model: modelC1, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceD1, args: ["Seed legacy session."], label: "case-d1" });
      expect(seed.code, `case-d1 trace=${traceD1} err=${seed.errText}`).toBe(0);

      let rewritten = 0;
      rebuildLog(home, seed.json.session_id, (line) => {
        if (line.kind !== "item" || line.type !== "model_call" || !line.data?.request_estimate) return line;
        rewritten += 1;
        const est = { ...line.data.request_estimate, serialized_bytes: 400_500, text_tokens: 100_050, estimated_input_tokens: 100_050 };
        delete est.opaque_bytes;
        return { ...line, data: { ...line.data, request_estimate: est } };
      });
      expect(rewritten).toBe(1);

      const traceD2 = join(root, "trace-d2.log");
      const resumed = await runOpaqueAsk({ root, home, cwd, model: modelC1, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceD2, args: ["--resume", seed.json.session_id, "Resume legacy."], label: "case-d2" });
      expect(resumed.code, `case-d2 trace=${traceD2} err=${resumed.errText}`).toBe(0);
      const dD2 = parseDecisionTraces(traceD2);
      expect(dD2[0]!.estimated_tokens, dD2[0]!.raw).toBeGreaterThan(1);
      expect(dD2[0]!.prior_input_tokens, dD2[0]!.raw).toBeNull();
      expect(dD2[0]!.text_tokens, dD2[0]!.raw).toBeLessThan(25_000);
    }

    // Sub-case E: differential parity for a model without encrypted reasoning.
    {
      const runPlain = async (label: string, bin?: string) => {
        const pRoot = join(root, `diff-${label}`);
        const pHome = join(pRoot, "home");
        mkdirSync(join(pHome, ".fx"), { recursive: true, mode: 0o700 });
        writeFileSync(join(pHome, ".fx/settings.json"), JSON.stringify({ model: modelPlain, auto_upgrade: false }), { mode: 0o600 });
        const traceP = join(pRoot, "trace.log");
        let step = 0;
        const inputs = [4_200, 4_900, 5_600];
        handler = () => {
          const idx = step++;
          if (idx === 0) return makeOpaqueSse({ id: `p0_${label}`, readPath: "tiny.txt", inputTokens: inputs[0] });
          if (idx === 1) return makeOpaqueSse({ id: `p1_${label}`, readPath: "tiny.txt", inputTokens: inputs[1] });
          return makeOpaqueSse({ id: `p2_${label}`, text: "PLAIN_DONE", inputTokens: inputs[2] });
        };
        const res = await runOpaqueAsk({ root: pRoot, home: pHome, cwd, model: modelPlain, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceP, args: ["Read tiny.txt twice then reply."], label, bin });
        expect(res.code, `plain-${label} trace=${traceP} err=${res.errText}`).toBe(0);
        return parseDecisionTraces(traceP);
      };
      const headDecisions = await runPlain("head");
      expect(headDecisions.length).toBe(3);
      expect(headDecisions[0]!.estimated_tokens).toBe(headDecisions[0]!.text_tokens);
      const baseBin = process.env.FX_BASE_BIN;
      if (baseBin && existsSync(baseBin)) {
        const baseDecisions = await runPlain("base", baseBin);
        expect(headDecisions.map((d) => d.estimated_tokens)).toEqual(baseDecisions.map((d) => d.estimated_tokens));
      } else {
        // Self-consistency: multiplicative ratio matches raw request_bytes scaling on non-opaque requests.
        const mul1 = Math.ceil((headDecisions[1]!.request_bytes * 4_200) / headDecisions[0]!.request_bytes);
        expect(Math.abs(headDecisions[1]!.estimated_tokens - mul1)).toBeLessThanOrEqual(1);
      }
    }

    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`opaque-reasoning e2e evidence retained: ${root}`);
  }
}, 120_000);

test("opaque reasoning: outside fixed-seed fuzz stays bounded across billing modes", async () => {
  const masterSeed = 0x09ac0001;
  const masterRng = mulberry32(masterSeed);
  const root = mkdtempSync(join(tmpdir(), "fx-opaque-fuzz-"));
  const cwd = join(root, "workspace");
  mkdirSync(cwd, { recursive: true, mode: 0o700 });
  writeFileSync(join(cwd, "img.png"), Buffer.from(PNG_RED_1X1_BASE64, "base64"), { mode: 0o600 });

  const modelOpenAi = "openai/opaque-fuzz-oai";
  const modelGemini = "google/opaque-fuzz-gem";
  const modelCompact = "openai/opaque-fuzz-cmp";
  const modelAlt = "openai/opaque-fuzz-alt";

  let activeHandler: (raw: string) => Response = () => makeOpaqueSse({ id: "idle", text: "IDLE" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      if (isSummaryRequest(raw)) return finalTextWithoutUsage("Turn 1\nIn between: compacted fuzz reads.");
      return activeHandler(raw);
    },
    {
      models: [
        { id: modelOpenAi, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 60_000, max_tokens: 8_000 },
        { id: modelGemini, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 250_000, max_tokens: 8_000 },
        { id: modelCompact, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 40_000, max_tokens: 8_000 },
        { id: modelAlt, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_000 },
      ],
    },
  );

  let passed = false;
  let seenOpenAi = 0;
  let seenGoogle = 0;
  let seenGoogleVertex = 0;
  let seenDenseGemini = 0;
  let totalGeminiSigBytes = 0;
  try {
    for (let trial = 0; trial < 24; trial++) {
      const trialSeed = Math.floor(masterRng() * 0xffffffff) >>> 0;
      const rng = mulberry32(trialSeed);
      const billing: "openai" | "gemini" = trial % 2 === 0 ? "openai" : "gemini";
      const opaqueKind: "openai" | "google" | "googleVertex" =
        billing === "openai" ? "openai" : Math.floor(trial / 2) % 2 === 0 ? "google" : "googleVertex";
      const geminiRate = billing === "gemini" && (trial === 3 || trial === 13) ? 4.676 : 5;
      const wantCompact = trial === 18 || trial === 19;
      const wantResume = trial === 4 || trial === 5;
      const wantSwitch = trial === 8 || trial === 9;
      const model = wantCompact ? modelCompact : billing === "openai" ? modelOpenAi : modelGemini;
      const totalToolSteps = wantCompact ? 4 : rng() < 0.5 ? 5 : 6;
      const imgCost = Math.floor(rng() * 1_500);
      const trialRoot = join(root, `t-${trial}`);
      const home = join(trialRoot, "home");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });

      const files: string[] = [];
      for (let s = 0; s < totalToolSteps; s++) {
        const fname = `t${trial}_f${s}.txt`;
        const size = wantCompact ? 32_000 : 256 + Math.floor(rng() * 3_500);
        writeFileSync(join(cwd, fname), makeTokenAlignedFile(`t${trial}s${s}`, size), { mode: 0o600 });
        files.push(fname);
      }

      const plan: Array<{ readPath?: string; cipher?: string; plainReasoning?: string; text?: string }> = [];
      for (let s = 0; s < totalToolSteps; s++) {
        const useOpaque = rng() < 0.75 || s === 0;
        const opLen = useOpaque ? Math.floor(rng() * (wantCompact ? 20_000 : 90_000)) : 0;
        const prefix = `OPQ_F${trial}_${s}_`;
        const cipher = opLen > prefix.length ? prefix + "Q".repeat(opLen - prefix.length) : undefined;
        const plainReasoning = rng() < 0.4 ? makeTokenAlignedFile(`r${s}`, 32 + Math.floor(rng() * 192)) : undefined;
        const readImg = !wantCompact && s === 1 && rng() < 0.25;
        plan.push({ readPath: readImg ? "img.png" : files[s]!, cipher, plainReasoning });
      }
      if (wantResume) {
        plan[2] = { cipher: plan[2]!.cipher, text: `FUZZ_${trial}_PART1` };
      }
      plan.push({ text: `FUZZ_${trial}_DONE` });

      type Obs = { step: number; real: number; visTokens: number; opaqueBytes: number; imageCount: number; newOpaqueBytes: number; addedImage: boolean };
      const allObs: Obs[] = [];
      let planIdx = 0;
      let prevOpaque = 0;
      let prevImages = 0;

      const installHandler = (obsSink: Obs[]) => {
        activeHandler = (raw: string) => {
          const m = measureGatewayBodyOutside(raw);
          const real =
            billing === "openai"
              ? m.visibleTokens + m.imageCount * imgCost
              : m.visibleTokens + Math.ceil(m.opaqueBytes / geminiRate) + m.imageCount * imgCost;
          if (m.opaqueBytes > 0) {
            if (opaqueKind === "openai" && raw.includes('"openai":{"reasoningEncryptedContent":"OPQ_')) seenOpenAi += 1;
            if (opaqueKind === "google" && raw.includes('"google":{"thoughtSignature":"OPQ_')) seenGoogle += 1;
            if (opaqueKind === "googleVertex" && raw.includes('"googleVertex":{"thoughtSignature":"OPQ_')) seenGoogleVertex += 1;
            if (billing === "gemini") {
              totalGeminiSigBytes += m.opaqueBytes;
              if (geminiRate === 4.676) seenDenseGemini += 1;
            }
          }
          const obs: Obs = {
            step: allObs.length,
            real,
            visTokens: m.visibleTokens,
            opaqueBytes: m.opaqueBytes,
            imageCount: m.imageCount,
            newOpaqueBytes: Math.max(0, m.opaqueBytes - prevOpaque),
            addedImage: m.imageCount > prevImages,
          };
          obsSink.push(obs);
          allObs.push(obs);
          prevOpaque = m.opaqueBytes;
          prevImages = m.imageCount;
          const p = plan[planIdx++] ?? { text: `FUZZ_${trial}_EXTRA` };
          return makeOpaqueSse({ id: `f_${trial}_${obs.step}`, ...p, opaqueKind, inputTokens: real });
        };
      };

      const checkRun = (tracePath: string, obsList: Obs[], allowCompact: boolean) => {
        const decisions = parseDecisionTraces(tracePath);
        const sentDecisions = decisions.filter((d) => d.decision === "no_op");
        const compactDecisions = decisions.filter((d) => d.decision === "compact");
        const steps = plan.map((p, idx) => ({ idx, opLen: p.cipher?.length ?? 0, readPath: p.readPath ?? null, text: p.text ?? null }));
        const diag = `seed=0x${trialSeed.toString(16)} trial=${trial} billing=${billing} opaqueKind=${opaqueKind} rate=${billing === "gemini" ? geminiRate : 0} trace=${tracePath}\nsteps=${JSON.stringify(steps)}\nobs=${JSON.stringify(obsList)}\ndecisions=${decisions.map((d) => d.raw).join("\n")}`;
        if (!allowCompact) {
          for (const cd of compactDecisions) {
            const limit = cd.compact_at_tokens ?? Number.POSITIVE_INFINITY;
            const latestReal = obsList.at(-1)?.real ?? 0;
            expect(latestReal >= limit - 512, `unexpected early compact (latestReal=${latestReal} limit=${limit}): ${diag}`).toBe(true);
          }
        }
        expect(sentDecisions.length, `sent decision count mismatch: ${diag}`).toBe(obsList.length);
        for (let i = 0; i < obsList.length; i++) {
          const d = sentDecisions[i]!;
          const o = obsList[i]!;
          if (o.addedImage) continue;
          if (billing === "openai") {
            expect(Math.abs(d.estimated_tokens - o.real), `openai drift step=${o.step} est=${d.estimated_tokens} real=${o.real}: ${diag}`).toBeLessThanOrEqual(512);
          } else if (geminiRate === 5) {
            expect(Math.abs(d.estimated_tokens - o.real), `gemini drift (rate=5) step=${o.step} est=${d.estimated_tokens} real=${o.real}: ${diag}`).toBeLessThanOrEqual(512);
          } else {
            const unanchoredOpaque = d.prior_input_tokens === null ? o.opaqueBytes : o.newOpaqueBytes;
            const maxUnder = Math.ceil(unanchoredOpaque / geminiRate) - Math.ceil(unanchoredOpaque / 5) + 512;
            expect(o.real - d.estimated_tokens, `gemini underflow (rate=${geminiRate}) step=${o.step} est=${d.estimated_tokens} real=${o.real} maxUnder=${maxUnder}: ${diag}`).toBeLessThanOrEqual(maxUnder);
            expect(d.estimated_tokens - o.real, `gemini overflow (rate=${geminiRate}) step=${o.step} est=${d.estimated_tokens} real=${o.real}: ${diag}`).toBeLessThanOrEqual(512);
          }
        }
        return compactDecisions.length;
      };

      const obs1: Obs[] = [];
      installHandler(obs1);
      const trace1 = join(trialRoot, "trace-1.log");
      const res1 = await runOpaqueAsk({ root: trialRoot, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace1, args: [`Run fuzz trial ${trial}.`], label: "run1" });
      expect(res1.code, `seed=0x${trialSeed.toString(16)} trial=${trial} trace=${trace1} err=${res1.errText}`).toBe(0);
      const compacts1 = checkRun(trace1, obs1, wantCompact);
      if (wantCompact) {
        expect(compacts1, `seed=0x${trialSeed.toString(16)} trial=${trial} expected compaction when crossing duePoint trace=${trace1}`).toBeGreaterThanOrEqual(1);
      }

      if (wantResume) {
        const obs2: Obs[] = [];
        installHandler(obs2);
        const trace2 = join(trialRoot, "trace-2.log");
        const res2 = await runOpaqueAsk({ root: trialRoot, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace2, args: ["--resume", res1.json.session_id, `Continue fuzz trial ${trial}.`], label: "run2" });
        expect(res2.code, `seed=0x${trialSeed.toString(16)} trial=${trial} resume trace=${trace2} err=${res2.errText}`).toBe(0);
        checkRun(trace2, obs2, false);
      }

      if (wantSwitch) {
        const traceSw = join(trialRoot, "trace-sw.log");
        prevOpaque = 0;
        activeHandler = (raw: string) => {
          expect(raw).not.toContain(`OPQ_F${trial}_`);
          return makeOpaqueSse({ id: `sw_${trial}`, text: "SWITCH_OK", inputTokens: 8_000 });
        };
        const resSw = await runOpaqueAsk({ root: trialRoot, home, cwd, model: modelAlt, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceSw, args: ["--resume", res1.json.session_id, "Switch model."], label: "runsw" });
        expect(resSw.code, `seed=0x${trialSeed.toString(16)} trial=${trial} switch trace=${traceSw} err=${resSw.errText}`).toBe(0);
        const dSw = parseDecisionTraces(traceSw);
        expect(dSw[0]!.prior_input_tokens).toBeNull();
      }
    }
    expect(seenOpenAi, "expected openai reasoningEncryptedContent observations").toBeGreaterThan(0);
    expect(seenGoogle, "expected google thoughtSignature observations").toBeGreaterThan(0);
    expect(seenGoogleVertex, "expected googleVertex thoughtSignature observations").toBeGreaterThan(0);
    expect(seenDenseGemini, "expected 4.676 B/tok gemini thoughtSignature observations").toBeGreaterThan(0);
    expect(totalGeminiSigBytes, "expected substantial gemini thoughtSignature bytes").toBeGreaterThan(100_000);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`opaque-reasoning fuzz evidence retained: ${root}`);
  }
}, 180_000);

function measureGeminiGatewayBodyOutside(raw: string): {
  visibleTokens: number;
  uniqueSigBytes: number;
  uniqueSigTokens: number;
  totalSigBytes: number;
} {
  let totalSigBytes = 0;
  let uniqueSigBytes = 0;
  let uniqueSigTokens = 0;
  const parsed = JSON.parse(raw) as {
    prompt?: Array<{ role?: string; content?: Array<{ providerOptions?: Record<string, Record<string, unknown>> }> }>;
  };
  for (const msg of parsed.prompt ?? []) {
    if (msg.role !== "assistant" || !Array.isArray(msg.content)) continue;
    for (const part of msg.content) {
      const seen = new Set<string>();
      for (const ns of Object.values(part.providerOptions ?? {})) {
        const sig = ns?.thoughtSignature;
        if (typeof sig !== "string" || sig.length === 0) continue;
        totalSigBytes += sig.length;
        if (sig === "skip_thought_signature_validator" || seen.has(sig)) continue;
        seen.add(sig);
        uniqueSigBytes += sig.length;
        uniqueSigTokens += Math.ceil(sig.length / 5);
      }
    }
  }
  const stripped = raw.replace(/"thoughtSignature":"([^"]*)"/g, '"thoughtSignature":""');
  return { visibleTokens: estimateTextTokens(stripped), uniqueSigBytes, uniqueSigTokens, totalSigBytes };
}

function makeGeminiSigSse(opts: {
  id: string;
  sig?: string;
  dupVertex?: boolean;
  readPath?: string;
  text?: string;
  inputTokens?: number;
}): Response {
  const events: object[] = [];
  if (opts.sig !== undefined) {
    events.push({ type: "reasoning-start", id: `gr_${opts.id}` });
    events.push({
      type: "reasoning-end",
      id: `gr_${opts.id}`,
      providerMetadata: opts.dupVertex
        ? { googleVertex: { thoughtSignature: opts.sig }, vertex: { thoughtSignature: opts.sig } }
        : { google: { thoughtSignature: opts.sig } },
    });
  }
  const usage =
    opts.inputTokens === undefined
      ? undefined
      : { inputTokens: { total: opts.inputTokens }, outputTokens: { total: 20 } };
  if (opts.readPath !== undefined) {
    events.push({ type: "tool-call", toolCallId: `gtc_${opts.id}`, toolName: "read_file", input: { path: opts.readPath } });
    events.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, ...(usage ? { usage } : {}) });
  } else {
    events.push({ type: "text-delta", id: `gt_${opts.id}`, delta: opts.text ?? "OK" });
    events.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, ...(usage ? { usage } : {}) });
  }
  return fakeGatewaySse(events);
}

test("opaque reasoning: Gemini thoughtSignature priced at bytes/5 and HTTP 400 overflow compacts and continues", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-opaque-gemini-"));
  const cwd = join(root, "workspace");
  mkdirSync(cwd, { recursive: true, mode: 0o700 });
  writeFileSync(join(cwd, "tiny.txt"), "tiny content ok\n", { mode: 0o600 });
  writeFileSync(join(cwd, "dense.txt"), makeTokenAlignedFile("densezz", 32_000), { mode: 0o600 });

  const model = "google/gemini-opaque-test";
  const windowLimit = 52_000;
  let summaryCalls = 0;
  let http400Count = 0;
  let extraDenseTokens = 0;
  let handler: (raw: string, real: number) => Response = () => makeGeminiSigSse({ id: "idle", text: "IDLE" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      if (isSummaryRequest(raw)) {
        summaryCalls += 1;
        return finalTextWithoutUsage("Turn 1\nIn between: compacted Gemini history.");
      }
      const m = measureGeminiGatewayBodyOutside(raw);
      const dense = raw.includes("densezz") ? extraDenseTokens : 0;
      const real = m.visibleTokens + m.uniqueSigTokens + dense;
      if (real > windowLimit) {
        http400Count += 1;
        return new Response(
          JSON.stringify({
            error: {
              code: "context_length_exceeded",
              message: `The input token count (${real}) exceeds the maximum number of tokens allowed (${windowLimit}).`,
            },
          }),
          { status: 400, headers: { "content-type": "application/json" } },
        );
      }
      return handler(raw, real);
    },
    {
      models: [{ id: model, type: "language", tags: ["tool-use", "reasoning"], context_window: 60_000, max_tokens: 8_000 }],
    },
  );

  let passed = false;
  try {
    // Part A: live 120 KB duplicate googleVertex+vertex thoughtSignature priced once at 24,000 tok
    // (no early compaction), then legacy --resume (opaque_bytes omitted) with accumulated signatures
    // compacts cleanly before hitting HTTP 400.
    {
      const home = join(root, "home-a");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
      const sig120k = "GSIG_A_" + "G".repeat(119_993);
      const sig150k = "GSIG_B_" + "H".repeat(149_993);
      let step = 0;
      const seenBodies: string[] = [];
      handler = (raw, real) => {
        step += 1;
        seenBodies.push(raw);
        if (step === 1) return makeGeminiSigSse({ id: "a1", sig: sig120k, dupVertex: true, readPath: "tiny.txt", inputTokens: real });
        if (step === 2) return makeGeminiSigSse({ id: "a2", sig: sig150k, text: "GEM_SEED_DONE", inputTokens: real });
        return makeGeminiSigSse({ id: "a3", text: "GEM_RESUME_DONE", inputTokens: real });
      };

      const trace1 = join(root, "trace-a1.log");
      const r1 = await runOpaqueAsk({ root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace1, args: ["Read tiny.txt then reply."], label: "gem-a1" });
      expect(r1.code, `gem-a1 trace=${trace1} err=${r1.errText}`).toBe(0);
      expect(http400Count, `gem-a1 unexpected 400 trace=${trace1}`).toBe(0);
      expect(summaryCalls, `gem-a1 compacted early (duplicate sig counted twice?) trace=${trace1}`).toBe(0);
      expect(seenBodies.length).toBe(2);
      expect(seenBodies[1]).toContain(`"googleVertex":{"thoughtSignature":"${sig120k}"}`);
      expect(seenBodies[1]).not.toContain(`"vertex":{"thoughtSignature":"${sig120k}"}`);
      const d1 = parseDecisionTraces(trace1);
      expect(d1.length, `gem-a1 decisions trace=${trace1}`).toBe(2);
      expect(d1[0]!.compact_at_tokens).toBe(41_600);
      const deltaStep2 = d1[1]!.text_tokens - d1[0]!.text_tokens;
      expect(deltaStep2, `gem-a1 step2 delta expected ~24k (once, not 0 or 48k): ${d1[1]!.raw}`).toBeGreaterThanOrEqual(23_500);
      expect(deltaStep2, `gem-a1 step2 delta expected ~24k (once, not 0 or 48k): ${d1[1]!.raw}`).toBeLessThanOrEqual(26_500);

      let rewritten = 0;
      rebuildLog(home, r1.json.session_id, (line) => {
        if (line.kind !== "item" || line.type !== "model_call" || !line.data?.request_estimate) return line;
        rewritten += 1;
        const est = { ...line.data.request_estimate, serialized_bytes: 500_000, text_tokens: 125_000, estimated_input_tokens: 125_000 };
        delete est.opaque_bytes;
        return { ...line, data: { ...line.data, request_estimate: est } };
      });
      expect(rewritten).toBeGreaterThanOrEqual(1);

      const trace2 = join(root, "trace-a2.log");
      const r2 = await runOpaqueAsk({ root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace2, args: ["--resume", r1.json.session_id, "Continue after legacy resume."], label: "gem-a2" });
      expect(r2.code, `gem-a2 trace=${trace2} err=${r2.errText}`).toBe(0);
      expect(r2.json.final_output ?? r2.json.output).toBe("GEM_RESUME_DONE");
      const d2 = parseDecisionTraces(trace2);
      expect(d2.length, `gem-a2 decisions trace=${trace2}`).toBeGreaterThanOrEqual(2);
      expect(d2[0]!.prior_input_tokens, d2[0]!.raw).toBeNull();
      expect(d2[0]!.decision, `gem-a2 must compact before sending: ${d2[0]!.raw}`).toBe("compact");
      expect(d2[0]!.overflow, d2[0]!.raw).toBe(false);
      expect(d2[0]!.estimated_tokens, d2[0]!.raw).toBeGreaterThanOrEqual(48_000);
      expect(d2[0]!.estimated_tokens, d2[0]!.raw).toBeLessThanOrEqual(68_000);
      expect(http400Count, `gem-a2 hit HTTP 400 instead of compacting first trace=${trace2}`).toBe(0);
      expect(summaryCalls, `gem-a2 expected summary call trace=${trace2}`).toBeGreaterThanOrEqual(1);
    }

    // Part B: real HTTP 400 overflow recovery when a single step's dense real tokens exceed 52,000
    // while fx's estimate stays below duePoint.
    {
      const home = join(root, "home-b");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
      summaryCalls = 0;
      http400Count = 0;
      extraDenseTokens = 26_000;
      const sig100k = "GSIG_OVF_" + "J".repeat(99_991);
      let okStep = 0;
      handler = (_raw, real) => {
        okStep += 1;
        if (okStep === 1) return makeGeminiSigSse({ id: "b1", sig: sig100k, readPath: "dense.txt", inputTokens: real });
        return makeGeminiSigSse({ id: "b2", text: "OVERFLOW_RECOVERED", inputTokens: real });
      };

      const traceB = join(root, "trace-b.log");
      const rB = await runOpaqueAsk({ root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceB, args: ["Read dense.txt then reply."], label: "gem-b" });
      expect(rB.code, `gem-b trace=${traceB} err=${rB.errText}`).toBe(0);
      expect(rB.json.final_output ?? rB.json.output).toBe("OVERFLOW_RECOVERED");
      expect(http400Count, `gem-b expected exactly one HTTP 400 trace=${traceB}`).toBe(1);
      expect(summaryCalls, `gem-b expected overflow compaction summary trace=${traceB}`).toBeGreaterThanOrEqual(1);
      const dB = parseDecisionTraces(traceB);
      expect(dB.some((d) => d.decision === "compact" && d.overflow), `gem-b missing overflow compact decision: ${dB.map((d) => d.raw).join("\n")}`).toBe(true);
    }

    // Part C: pre-dedupe legacy saved session --resume where both googleVertex and vertex
    // carry the same 120 KB thoughtSignature; both stay on the wire while counting once (~24k tok).
    {
      const home = join(root, "home-c");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
      summaryCalls = 0;
      http400Count = 0;
      extraDenseTokens = 0;
      const sig120k = "GSIG_DUP_" + "K".repeat(119_991);
      const seenBodies: string[] = [];
      let step = 0;
      handler = (raw, real) => {
        step += 1;
        seenBodies.push(raw);
        if (step === 1) return makeOpaqueSse({ id: "c1", cipher: sig120k, opaqueKind: "googleVertex", text: "DUP_SEED_DONE", inputTokens: real });
        return makeOpaqueSse({ id: "c2", text: "DUP_RESUME_DONE", inputTokens: real });
      };

      const trace1 = join(root, "trace-c1.log");
      const r1 = await runOpaqueAsk({ root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace1, args: ["Reply once with a signature."], label: "gem-c1" });
      expect(r1.code, `gem-c1 trace=${trace1} err=${r1.errText}`).toBe(0);
      expect(r1.json.final_output ?? r1.json.output).toBe("DUP_SEED_DONE");
      const d1 = parseDecisionTraces(trace1);
      expect(d1.length, `gem-c1 decisions trace=${trace1}`).toBe(1);

      let patchedReplay = 0;
      rebuildLog(home, r1.json.session_id, (line) => {
        if (line.kind !== "item" || line.type !== "assistant" || typeof line.data?.provider_replay?.parts_json !== "string") return line;
        const parts = JSON.parse(line.data.provider_replay.parts_json) as Array<{ providerOptions?: Record<string, Record<string, unknown>> }>;
        let changed = false;
        for (const part of parts) {
          if (part.providerOptions?.googleVertex?.thoughtSignature === sig120k) {
            part.providerOptions.vertex = { thoughtSignature: sig120k };
            changed = true;
          }
        }
        if (!changed) return line;
        patchedReplay += 1;
        return { ...line, data: { ...line.data, provider_replay: { ...line.data.provider_replay, parts_json: JSON.stringify(parts) } } };
      });
      expect(patchedReplay, "gem-c expected exactly one assistant provider_replay patched").toBe(1);

      const trace2 = join(root, "trace-c2.log");
      const r2 = await runOpaqueAsk({ root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace2, args: ["--resume", r1.json.session_id, "Continue after duplicate signature resume."], label: "gem-c2" });
      expect(r2.code, `gem-c2 trace=${trace2} err=${r2.errText}`).toBe(0);
      expect(r2.json.final_output ?? r2.json.output).toBe("DUP_RESUME_DONE");
      const d2 = parseDecisionTraces(trace2);
      expect(d2.length, `gem-c2 decisions trace=${trace2}`).toBeGreaterThanOrEqual(1);
      const deltaText = d2[0]!.text_tokens - d1[0]!.text_tokens;
      const deltaEst = d2[0]!.estimated_tokens - d1[0]!.estimated_tokens;
      expect(deltaText, `gem-c2 text_tokens delta expected ~24k (once, not 0, 48k, or 60k): ${d2[0]!.raw}`).toBeGreaterThanOrEqual(23_500);
      expect(deltaText, `gem-c2 text_tokens delta expected ~24k (once, not 0, 48k, or 60k): ${d2[0]!.raw}`).toBeLessThanOrEqual(26_500);
      expect(deltaEst, `gem-c2 estimated_tokens delta expected ~24k (once, not 0, 48k, or 60k): ${d2[0]!.raw}`).toBeGreaterThanOrEqual(23_500);
      expect(deltaEst, `gem-c2 estimated_tokens delta expected ~24k (once, not 0, 48k, or 60k): ${d2[0]!.raw}`).toBeLessThanOrEqual(26_500);
      expect(d2.length, `gem-c2 expected single no_op decision: ${d2.map((d) => d.raw).join("\n")}`).toBe(1);
      expect(d2[0]!.decision, `gem-c2 expected no_op: ${d2[0]!.raw}`).toBe("no_op");
      expect(http400Count, `gem-c2 unexpected 400 trace=${trace2}`).toBe(0);
      expect(summaryCalls, `gem-c2 compacted early (duplicate legacy sig counted twice?) trace=${trace2}`).toBe(0);
      expect(seenBodies.length, `gem-c2 expected 2 request bodies trace=${trace2}`).toBe(2);
      expect(seenBodies[1], "gem-c2 wire body must keep googleVertex thoughtSignature").toContain(`"googleVertex":{"thoughtSignature":"${sig120k}"}`);
      expect(seenBodies[1], "gem-c2 wire body must keep legacy vertex thoughtSignature").toContain(`"vertex":{"thoughtSignature":"${sig120k}"}`);
    }

    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`opaque-reasoning gemini e2e evidence retained: ${root}`);
  }
}, 120_000);

type OpaqueKind = "anthropic_sig" | "anthropic_redacted" | "openai_cipher" | "google_sig" | "google_sig_4676";

function scaleClampedJs(v: number, n: number, d: number): number {
  if (v === 0) return 0;
  if (n === 0 || d === 0) return v;
  if (n * 2 < d) return Math.ceil(v / 2);
  if (n > d * 2) return v * 2;
  return Math.ceil((v * n) / d);
}

function measureRatioBodyOutside(raw: string): {
  visibleTokens: number;
  pricedSigBytes: number;
  pricedSigTokens: number;
  unpricedOpaqueBytes: number;
  imageCount: number;
} {
  let pricedSigBytes = 0;
  let pricedSigTokens = 0;
  let unpricedOpaqueBytes = 0;
  let imageCount = 0;
  let stripped = raw.replace(/"reasoningEncryptedContent":"([^"]*)"/g, (_m, val: string) => {
    unpricedOpaqueBytes += val.length;
    return '"reasoningEncryptedContent":""';
  });
  stripped = stripped.replace(/"redactedData":"([^"]*)"/g, (_m, val: string) => {
    unpricedOpaqueBytes += val.length;
    return '"redactedData":""';
  });
  stripped = stripped.replace(/"(?:thoughtSignature|signature)":"([^"]*)"/g, (full, val: string) => {
    if (val.length === 0) return full;
    pricedSigBytes += val.length;
    if (val !== "skip_thought_signature_validator") pricedSigTokens += Math.ceil(val.length / 5);
    return full.startsWith('"thoughtSignature"') ? '"thoughtSignature":""' : '"signature":""';
  });
  stripped = stripped.replace(/"data":\{"type":"data","data":"([A-Za-z0-9+/=]+)"\}/g, () => {
    imageCount += 1;
    return '"data":{"type":"data","data":""}';
  });
  return { visibleTokens: estimateTextTokens(stripped), pricedSigBytes, pricedSigTokens, unpricedOpaqueBytes, imageCount };
}

function makeRatioSse(opts: {
  id: string;
  kind?: OpaqueKind;
  payload?: string;
  plainReasoning?: string;
  readPath?: string;
  text?: string;
  inputTokens?: number;
}): Response {
  const events: object[] = [];
  if (opts.payload !== undefined && opts.kind !== undefined) {
    events.push({ type: "reasoning-start", id: `rr_${opts.id}` });
    if (opts.plainReasoning) events.push({ type: "reasoning-delta", id: `rr_${opts.id}`, delta: opts.plainReasoning });
    const providerMetadata =
      opts.kind === "anthropic_sig"
        ? { anthropic: { signature: opts.payload } }
        : opts.kind === "anthropic_redacted"
          ? { anthropic: { redactedData: opts.payload } }
          : opts.kind === "openai_cipher"
            ? { openai: { reasoningEncryptedContent: opts.payload } }
            : { google: { thoughtSignature: opts.payload } };
    events.push({ type: "reasoning-end", id: `rr_${opts.id}`, providerMetadata });
  }
  const usage = opts.inputTokens === undefined ? undefined : { inputTokens: { total: opts.inputTokens }, outputTokens: { total: 20 } };
  if (opts.readPath !== undefined) {
    events.push({ type: "tool-call", toolCallId: `rtc_${opts.id}`, toolName: "read_file", input: { path: opts.readPath } });
    events.push({ type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" }, ...(usage ? { usage } : {}) });
  } else {
    events.push({ type: "text-delta", id: `rt_${opts.id}`, delta: opts.text ?? "OK" });
    events.push({ type: "finish", finishReason: { unified: "stop", raw: "stop" }, ...(usage ? { usage } : {}) });
  }
  return fakeGatewaySse(events);
}

test("opaque reasoning: thinking signature pricing and scaled calibration across compaction", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-ratio-e2e-"));
  const cwd = join(root, "workspace");
  mkdirSync(cwd, { recursive: true, mode: 0o700 });
  writeFileSync(join(cwd, "tiny.txt"), "tiny content ok\n", { mode: 0o600 });
  writeFileSync(join(cwd, "chunk.txt"), makeTokenAlignedFile("chunkaa", 24_000), { mode: 0o600 });
  writeFileSync(join(cwd, "big1.txt"), makeTokenAlignedFile("bigonea", 40_000), { mode: 0o600 });
  writeFileSync(join(cwd, "big2.txt"), makeTokenAlignedFile("bigtwoa", 40_000), { mode: 0o600 });
  writeFileSync(join(cwd, "img1.png"), Buffer.from(PNG_RED_1X1_BASE64, "base64"), { mode: 0o600 });

  const modelSig = "anthropic/reasoning-sig-test";
  const modelCipher = "openai/cipher-ratio-test";
  const modelImg = "openai/img-ratio-test";
  const modelDenseCmp = "anthropic/dense-cmp-test";
  const modelSparseCmp = "openai/sparse-cmp-test";
  const modelOther = "fixture/other-route-test";

  let summaryCalls = 0;
  let handler: (raw: string) => Response = () => makeRatioSse({ id: "idle", text: "IDLE" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      if (isSummaryRequest(raw)) {
        summaryCalls += 1;
        return finalTextWithoutUsage("Turn 1\nIn between: compacted.");
      }
      return handler(raw);
    },
    {
      models: [
        { id: modelSig, type: "language", tags: ["tool-use", "reasoning"], context_window: 200_000, max_tokens: 8_000 },
        { id: modelCipher, type: "language", tags: ["tool-use", "reasoning"], context_window: 200_000, max_tokens: 8_000 },
        { id: modelImg, type: "language", tags: ["tool-use", "vision", "reasoning"], context_window: 200_000, max_tokens: 8_000 },
        { id: modelDenseCmp, type: "language", tags: ["tool-use", "reasoning"], context_window: 60_000, max_tokens: 8_000 },
        { id: modelSparseCmp, type: "language", tags: ["tool-use", "reasoning"], context_window: 36_000, max_tokens: 6_000 },
        { id: modelOther, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_000 },
      ],
    },
  );

  const mkHome = (name: string, model: string) => {
    const home = join(root, name);
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
    return home;
  };

  let passed = false;
  try {
    // Part (a1): anthropic.signature with empty reasoning text (100 KB -> 20,000 tok) + dense 1.7x text scaling.
    {
      const home = mkHome("home-sig", modelSig);
      const sig100k = "ASIG_" + "S".repeat(99_995);
      const sentExact: number[] = [];
      const seenBodies: string[] = [];
      handler = (raw) => {
        seenBodies.push(raw);
        const m = measureRatioBodyOutside(raw);
        const exact = Math.ceil(1.7 * (m.visibleTokens + m.pricedSigTokens));
        sentExact.push(exact);
        if (seenBodies.length === 1) return makeRatioSse({ id: "s1", kind: "anthropic_sig", payload: sig100k, readPath: "tiny.txt", inputTokens: exact });
        if (seenBodies.length === 2) return makeRatioSse({ id: "s2", readPath: "chunk.txt", inputTokens: exact });
        return makeRatioSse({ id: "s3", text: "SIG_DONE", inputTokens: exact });
      };
      const trace = join(root, "trace-sig.log");
      const res = await runOpaqueAsk({ root, home, cwd, model: modelSig, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: ["Read files."], label: "sig" });
      expect(res.code, `sig trace=${trace} err=${res.errText}`).toBe(0);
      expect(seenBodies[1]).toContain("ASIG_");
      const d = parseDecisionTraces(trace);
      expect(d.length, `sig trace=${trace}`).toBe(3);
      const delta1 = d[1]!.text_tokens - d[0]!.text_tokens;
      expect(delta1, `anthropic.signature (100 KB) must add ~20k tokens: ${d[1]!.raw}`).toBeGreaterThanOrEqual(19_500);
      expect(delta1, `anthropic.signature (100 KB) must not exceed ~22k tokens: ${d[1]!.raw}`).toBeLessThanOrEqual(22_500);
      const delta2 = d[2]!.text_tokens - d[1]!.text_tokens;
      expect(delta2, `chunk.txt should add ~6k text tokens: ${d[2]!.raw}`).toBeGreaterThanOrEqual(5_000);
      const expectedEst2 = sentExact[1]! + scaleClampedJs(delta2, sentExact[1]!, d[1]!.text_tokens);
      expect(d[2]!.estimated_tokens, `non-image opaque text delta must scale by ~1.7x: ${d[2]!.raw}`).toBe(expectedEst2);
      expect(d[2]!.estimated_tokens - sentExact[1]!, `scaled delta must exceed unscaled delta: ${d[2]!.raw}`).toBeGreaterThan(delta2 + 3_000);
    }

    // Part (a2): openai.reasoningEncryptedContent stays unpriced while text delta scales by 1.7x.
    {
      const home = mkHome("home-cipher", modelCipher);
      const cipher100k = "OCIP_" + "Q".repeat(99_995);
      const sentExact: number[] = [];
      let step = 0;
      handler = (raw) => {
        step += 1;
        const m = measureRatioBodyOutside(raw);
        const exact = Math.ceil(1.7 * m.visibleTokens);
        sentExact.push(exact);
        if (step === 1) return makeRatioSse({ id: "c1", kind: "openai_cipher", payload: cipher100k, readPath: "chunk.txt", inputTokens: exact });
        return makeRatioSse({ id: "c2", text: "CIPHER_DONE", inputTokens: exact });
      };
      const trace = join(root, "trace-cipher.log");
      const res = await runOpaqueAsk({ root, home, cwd, model: modelCipher, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: ["Read chunk."], label: "cipher" });
      expect(res.code, `cipher trace=${trace} err=${res.errText}`).toBe(0);
      const d = parseDecisionTraces(trace);
      expect(d.length, `cipher trace=${trace}`).toBe(2);
      const delta1 = d[1]!.text_tokens - d[0]!.text_tokens;
      expect(delta1, `openai cipher (100 KB) must stay unpriced: ${d[1]!.raw}`).toBeLessThan(10_000);
      const expectedEst1 = sentExact[0]! + scaleClampedJs(delta1, sentExact[0]!, d[0]!.text_tokens);
      expect(d[1]!.estimated_tokens, `cipher delta must scale by ~1.7x: ${d[1]!.raw}`).toBe(expectedEst1);
    }

    // Part (a3): image + openai cipher keeps delta strictly 1:1 (not scaled).
    {
      const home = mkHome("home-img", modelImg);
      const cipher100k = "ICIP_" + "Q".repeat(99_995);
      const sentExact: number[] = [];
      let step = 0;
      handler = (raw) => {
        step += 1;
        const m = measureRatioBodyOutside(raw);
        const exact = Math.ceil(1.7 * m.visibleTokens) + 4_000;
        sentExact.push(exact);
        if (step === 1) return makeRatioSse({ id: "i1", kind: "openai_cipher", payload: cipher100k, readPath: "chunk.txt", inputTokens: exact });
        return makeRatioSse({ id: "i2", text: "IMG_DONE", inputTokens: exact });
      };
      const trace = join(root, "trace-img.log");
      const res = await runOpaqueAsk({ root, home, cwd, model: modelImg, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: ["--image", join(cwd, "img1.png"), "Inspect and read."], label: "img" });
      expect(res.code, `img trace=${trace} err=${res.errText}`).toBe(0);
      const d = parseDecisionTraces(trace);
      expect(d.length, `img trace=${trace}`).toBe(2);
      expect(d[1]!.has_images).toBe(true);
      expect(d[1]!.estimated_tokens, `image delta must stay 1:1: ${d[1]!.raw}`).toBe(sentExact[0]! + (d[1]!.text_tokens - d[0]!.text_tokens));
    }

    // Part (b1): post-compaction keeps 1.7x clamped ratio (prior_input_tokens=none), then resets to exact anchor on next reply.
    let denseSessionId = "";
    {
      const home = mkHome("home-dense-cmp", modelDenseCmp);
      summaryCalls = 0;
      const cipher80k = "DCIP_" + "Q".repeat(79_995);
      const sentExact: number[] = [];
      let step = 0;
      handler = (raw) => {
        step += 1;
        const m = measureRatioBodyOutside(raw);
        const factor = step <= 2 ? 1.7 : 1.3;
        const exact = Math.ceil(factor * m.visibleTokens);
        sentExact.push(exact);
        if (step === 1) return makeRatioSse({ id: "d1", kind: "openai_cipher", payload: cipher80k, readPath: "big1.txt", inputTokens: exact });
        if (step === 2) return makeRatioSse({ id: "d2", readPath: "tiny.txt", inputTokens: exact });
        return makeRatioSse({ id: "d3", text: "DENSE_CMP_DONE", inputTokens: exact });
      };
      const trace = join(root, "trace-dense-cmp.log");
      const prompt = "Read files. " + makeTokenAlignedFile("densein", 48_000);
      const res = await runOpaqueAsk({ root, home, cwd, model: modelDenseCmp, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: [], label: "dense-cmp", stdinPrompt: prompt });
      expect(res.code, `dense-cmp trace=${trace} err=${res.errText}`).toBe(0);
      denseSessionId = res.json.session_id;
      expect(summaryCalls, `dense-cmp must compact trace=${trace}`).toBeGreaterThanOrEqual(1);
      const d = parseDecisionTraces(trace);
      const cmpIdx = d.findIndex((x) => x.decision === "compact");
      expect(cmpIdx, `dense-cmp missing compact decision: ${d.map((x) => x.raw).join("\n")}`).toBeGreaterThan(0);
      const beforeCmp = d[cmpIdx - 1]!;
      const afterCmp = d[cmpIdx + 1]!;
      expect(afterCmp.decision, afterCmp.raw).toBe("no_op");
      expect(afterCmp.prior_input_tokens, `post-compaction prior_input_tokens must stay null: ${afterCmp.raw}`).toBeNull();
      const expectedAfter = scaleClampedJs(afterCmp.text_tokens, sentExact[0]!, beforeCmp.text_tokens);
      expect(afterCmp.estimated_tokens, `post-compaction must apply ~1.7x ratio: ${afterCmp.raw}`).toBe(expectedAfter);
      expect(afterCmp.estimated_tokens, `post-compaction must exceed unscaled text_tokens: ${afterCmp.raw}`).toBeGreaterThan(afterCmp.text_tokens + 1_000);
      const resetStep = d[cmpIdx + 2]!;
      expect(resetStep.prior_input_tokens, `next step must reset to exact anchor: ${resetStep.raw}`).toBe(sentExact[1]!);

      // Route/model switch after compaction must NOT inherit the 1.7x ratio.
      const traceSw = join(root, "trace-dense-switch.log");
      handler = () => makeRatioSse({ id: "sw1", text: "SWITCH_DONE", inputTokens: 4_000 });
      const resSw = await runOpaqueAsk({ root, home, cwd, model: modelOther, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: traceSw, args: ["--resume", denseSessionId, "After switch."], label: "dense-sw" });
      expect(resSw.code, `dense-sw trace=${traceSw} err=${resSw.errText}`).toBe(0);
      const dSw = parseDecisionTraces(traceSw);
      expect(dSw[0]!.prior_input_tokens, dSw[0]!.raw).toBeNull();
      expect(dSw[0]!.estimated_tokens, `model switch must not inherit ratio: ${dSw[0]!.raw}`).toBe(dSw[0]!.text_tokens);
    }

    // Part (b2): post-compaction keeps 0.75x clamped ratio for sparse models.
    {
      const home = mkHome("home-sparse-cmp", modelSparseCmp);
      summaryCalls = 0;
      const sentExact: number[] = [];
      let step = 0;
      handler = (raw) => {
        step += 1;
        const m = measureRatioBodyOutside(raw);
        const exact = Math.ceil(0.75 * m.visibleTokens);
        sentExact.push(exact);
        if (step === 1) return makeRatioSse({ id: "sp1", readPath: "big1.txt", inputTokens: exact });
        if (step === 2) return makeRatioSse({ id: "sp2", readPath: "big2.txt", inputTokens: exact });
        return makeRatioSse({ id: "sp3", text: "SPARSE_CMP_DONE", inputTokens: exact });
      };
      const trace = join(root, "trace-sparse-cmp.log");
      const prompt = "Read files. " + makeTokenAlignedFile("sparsei", 56_000);
      const res = await runOpaqueAsk({ root, home, cwd, model: modelSparseCmp, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: [], label: "sparse-cmp", stdinPrompt: prompt });
      expect(res.code, `sparse-cmp trace=${trace} err=${res.errText}`).toBe(0);
      expect(summaryCalls, `sparse-cmp must compact trace=${trace}`).toBeGreaterThanOrEqual(1);
      const d = parseDecisionTraces(trace);
      const cmpIdx = d.findIndex((x) => x.decision === "compact");
      expect(cmpIdx, `sparse-cmp missing compact decision: ${d.map((x) => x.raw).join("\n")}`).toBeGreaterThan(0);
      const sentBefore = d.slice(0, cmpIdx).filter((x) => x.decision === "no_op");
      const lastSentBefore = sentBefore.at(-1)!;
      const exactBefore = sentExact[sentBefore.length - 1]!;
      const afterCmp = d[cmpIdx + 1]!;
      expect(afterCmp.decision, afterCmp.raw).toBe("no_op");
      expect(afterCmp.prior_input_tokens, afterCmp.raw).toBeNull();
      const expectedAfter = scaleClampedJs(afterCmp.text_tokens, exactBefore, lastSentBefore.text_tokens);
      expect(afterCmp.estimated_tokens, `sparse post-compaction must apply ~0.75x ratio: ${afterCmp.raw}`).toBe(expectedAfter);
      expect(afterCmp.estimated_tokens, `sparse post-compaction must be below unscaled text_tokens: ${afterCmp.raw}`).toBeLessThan(afterCmp.text_tokens - 500);
    }

    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`ratio-e2e evidence retained: ${root}`);
  }
}, 120_000);

test("opaque reasoning: outside fixed-seed fuzz clamps ratio and prices thinking signatures", async () => {
  const masterSeed = 0x09ac0002;
  const masterRng = mulberry32(masterSeed);
  const root = mkdtempSync(join(tmpdir(), "fx-ratio-fuzz-"));
  const cwd = join(root, "workspace");
  mkdirSync(cwd, { recursive: true, mode: 0o700 });
  writeFileSync(join(cwd, "big.txt"), makeTokenAlignedFile("fuzzbig", 44_000), { mode: 0o600 });

  const ratios = [0.3, 0.4, 0.6, 0.75, 1.0, 1.35, 1.7, 2.2, 3.0];
  const kinds: OpaqueKind[] = ["anthropic_sig", "openai_cipher", "google_sig", "google_sig_4676"];
  const models: Array<{ id: string; type: string; tags: string[]; context_window: number; max_tokens: number }> = [];
  for (let t = 0; t < 20; t++) {
    const wantCompact = t % 3 === 0;
    const r = ratios[t % ratios.length]!;
    const eff = Math.max(0.5, Math.min(2.0, r));
    models.push({
      id: `fixture/ratio-fuzz-${t}`,
      type: "language",
      tags: ["tool-use", "reasoning"],
      context_window: wantCompact ? Math.round(6_000 + 20_000 * eff / 0.8) : 250_000,
      max_tokens: 6_000,
    });
  }

  let activeHandler: (raw: string) => Response = () => makeRatioSse({ id: "missing", text: "MISSING" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => {
      if (isSummaryRequest(raw)) return finalTextWithoutUsage("Turn 1\nIn between: compacted fuzz.");
      return activeHandler(raw);
    },
    { models },
  );

  let passed = false;
  try {
    for (let trial = 0; trial < 20; trial++) {
      const trialSeed = Math.floor(masterRng() * 0xffffffff) >>> 0;
      const rng = mulberry32(trialSeed);
      const ratio = ratios[trial % ratios.length]!;
      const kind = kinds[Math.floor(rng() * kinds.length)]!;
      const wantCompact = trial % 3 === 0;
      const model = `fixture/ratio-fuzz-${trial}`;
      const trialRoot = join(root, `t-${trial}`);
      const home = join(trialRoot, "home");
      mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
      writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });

      const fname = `rf_${trial}.txt`;
      const fsize = 2_000 + Math.floor(rng() * 10_000);
      writeFileSync(join(cwd, fname), makeTokenAlignedFile(`rf${trial}`, fsize), { mode: 0o600 });

      const sigLen = 40_000 + Math.floor(rng() * 60_000);
      const payload = `RF${trial}_` + "K".repeat(sigLen);
      const plainReasoning = rng() < 0.5 ? makeTokenAlignedFile(`pr${trial}`, 64 + Math.floor(rng() * 128)) : undefined;

      type StepObs = { exact: number; real: number; visibleTokens: number; pricedSigBytes: number; unpricedOpaqueBytes: number };
      const obs: StepObs[] = [];
      let call = 0;
      activeHandler = (raw) => {
        call += 1;
        const m = measureRatioBodyOutside(raw);
        const sigBill = kind === "google_sig_4676" ? Math.ceil((m.pricedSigBytes * 1_000) / 4_676) : m.pricedSigTokens;
        const real = Math.max(1, Math.ceil(ratio * m.visibleTokens) + sigBill);
        obs.push({ exact: real, real, visibleTokens: m.visibleTokens, pricedSigBytes: m.pricedSigBytes, unpricedOpaqueBytes: m.unpricedOpaqueBytes });
        if (call === 1) return makeRatioSse({ id: `f${trial}_1`, kind, payload, plainReasoning, readPath: wantCompact ? "big.txt" : fname, inputTokens: real });
        if (call === 2) return makeRatioSse({ id: `f${trial}_2`, readPath: wantCompact ? "big.txt" : fname, inputTokens: real });
        if (call === 3 && wantCompact) return makeRatioSse({ id: `f${trial}_3`, readPath: fname, inputTokens: real });
        return makeRatioSse({ id: `f${trial}_4`, text: `RFUZZ_${trial}_OK`, inputTokens: real });
      };

      const trace = join(trialRoot, "trace.log");
      const promptPad = makeTokenAlignedFile(`pad${trial}`, wantCompact ? 12_000 : 4_000);
      const prompt = `[RFUZZ:${trial}] Run trial. ${promptPad}`;
      const res = await runOpaqueAsk({ root: trialRoot, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl, tracePath: trace, args: [], label: `t${trial}`, stdinPrompt: prompt });
      const diag = `seed=0x${trialSeed.toString(16)} trial=${trial} ratio=${ratio} kind=${kind} wantCompact=${wantCompact} trace=${trace}`;
      expect(res.code, `${diag} err=${res.errText}`).toBe(0);

      const d = parseDecisionTraces(trace).filter((x) => x.request_bytes > 0);
      const rawLines = readFileSync(trace, "utf8").split("\n");
      let sentIdx = 0;
      let prevText = 0;
      let prevExact = 0;
      let prevOpaque = false;
      let prevCompacted = false;
      let sawCompact = false;
      let lineCursor = 0;
      for (let i = 0; i < d.length; i++) {
        const cur = d[i]!;
        const stepDiag = `${diag} step=${i} cur=${cur.raw}`;
        const curLineIdx = rawLines.indexOf(cur.raw, lineCursor);
        const between = curLineIdx > lineCursor ? rawLines.slice(lineCursor, curLineIdx) : [];
        if (between.some((l) => l.includes("event=installed"))) {
          sawCompact = true;
          prevCompacted = true;
        }
        if (curLineIdx >= 0) lineCursor = curLineIdx + 1;
        if (cur.decision === "compact") {
          const nextLine = curLineIdx >= 0 ? (rawLines[curLineIdx + 1] ?? "") : "";
          if (!nextLine.includes("reason=nothing_to_compact")) continue;
        }
        const o = obs[sentIdx]!;
        const curOpaque = o.pricedSigBytes > 0 || o.unpricedOpaqueBytes > 0;
        if (sentIdx > 0) {
          if (prevCompacted) {
            expect(cur.prior_input_tokens, stepDiag).toBeNull();
            expect(cur.estimated_tokens, stepDiag).toBe(Math.max(1, scaleClampedJs(cur.text_tokens, prevExact, prevText)));
            // Clamped ratio law: estimated stays within [ceil(text/2), 2*text] (or >= 1).
            expect(cur.estimated_tokens, stepDiag).toBeGreaterThanOrEqual(Math.max(1, Math.ceil(cur.text_tokens / 2)));
            expect(cur.estimated_tokens, stepDiag).toBeLessThanOrEqual(Math.max(1, cur.text_tokens * 2));
          } else if (curOpaque) {
            expect(cur.prior_input_tokens, stepDiag).toBe(prevExact);
            const delta = Math.abs(cur.text_tokens - prevText);
            const scaled = scaleClampedJs(delta, prevExact, prevText);
            const want = cur.text_tokens >= prevText ? prevExact + scaled : Math.max(0, prevExact - scaled);
            expect(cur.estimated_tokens, stepDiag).toBe(Math.max(1, want));
            if (!prevOpaque && kind !== "openai_cipher") {
              const sigDelta = Math.ceil(o.pricedSigBytes / 5);
              expect(cur.text_tokens - prevText, `priced signature missing: ${stepDiag}`).toBeGreaterThanOrEqual(sigDelta - 16);
            }
            if (!prevOpaque && kind === "openai_cipher") {
              expect(Math.abs(cur.text_tokens - o.visibleTokens), `openai cipher leaked into text_tokens: ${stepDiag}`).toBeLessThanOrEqual(256);
            }
          }
        }
        prevText = cur.text_tokens;
        prevExact = o.exact;
        prevOpaque = curOpaque;
        prevCompacted = false;
        sentIdx += 1;
      }
      expect(sentIdx, diag).toBe(obs.length);
      if (wantCompact) expect(sawCompact, `expected compaction: ${diag}`).toBe(true);
    }
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`ratio-fuzz evidence retained: ${root}`);
  }
}, 180_000);

test("opaque reasoning: post-compaction ratio_only does not false-abort with no_compactable_context", async () => {
  const root = mkdtempSync(join(tmpdir(), "fx-ratio-ncc-"));
  const cwd = join(root, "workspace");
  mkdirSync(cwd, { recursive: true, mode: 0o700 });

  const modelSig = "anthropic/ncc-sig-test";
  const modelRed = "anthropic/ncc-redacted-test";
  let handler: (raw: string) => Response = () => makeRatioSse({ id: "idle", text: "IDLE" });
  const gateway = startDynamicFakeGateway(
    (raw: string) => (isSummaryRequest(raw) ? finalTextWithoutUsage("Turn 1\nIn between: compacted earlier turn.") : handler(raw)),
    {
      models: [
        { id: modelSig, type: "language", tags: ["tool-use", "reasoning"], context_window: 58_000, max_tokens: 8_000 },
        { id: modelRed, type: "language", tags: ["tool-use", "reasoning"], context_window: 58_000, max_tokens: 8_000 },
      ],
    },
  );

  const runScenario = async (label: string, model: string, kind: "anthropic_sig" | "anthropic_redacted", payloadLen: number) => {
    const home = join(root, `home-${label}`);
    mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
    writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model, auto_upgrade: false }), { mode: 0o600 });
    const payload = `${label.toUpperCase()}_` + "R".repeat(payloadLen - label.length - 1);
    const sentBodies: string[] = [];
    let call = 0;
    handler = (raw) => {
      call += 1;
      sentBodies.push(raw);
      const m = measureRatioBodyOutside(raw);
      const exact = Math.ceil(2.0 * (m.visibleTokens + m.pricedSigTokens));
      if (call === 1) return makeRatioSse({ id: `${label}_1`, kind, payload, text: `T1_${label}`, inputTokens: exact });
      if (call === 2) return makeRatioSse({ id: `${label}_2`, ...(kind === "anthropic_sig" ? { kind, payload: "S2_" + "S".repeat(597) } : {}), text: `T2_${label}`, inputTokens: exact });
      return makeRatioSse({ id: `${label}_3`, text: `T3_${label}_DONE`, inputTokens: Math.min(exact, 49_000) });
    };

    const t1 = await runOpaqueAsk({
      root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl,
      tracePath: join(root, `trace-${label}-1.log`), args: [], label: `${label}-1`,
      stdinPrompt: `Turn 1 ${label}. ` + makeTokenAlignedFile(`${label}1`, 16_000),
    });
    expect(t1.code, `${label}-1 err=${t1.errText}`).toBe(0);

    const t2 = await runOpaqueAsk({
      root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl,
      tracePath: join(root, `trace-${label}-2.log`), args: ["--resume", t1.json.session_id], label: `${label}-2`,
      stdinPrompt: `Turn 2 ${label}. ` + makeTokenAlignedFile(`${label}2`, 40_000),
    });
    expect(t2.code, `${label}-2 err=${t2.errText}`).toBe(0);

    const trace3 = join(root, `trace-${label}-3.log`);
    const t3 = await runOpaqueAsk({
      root, home, cwd, model, baseUrl: gateway.baseUrl, chatUrl: gateway.chatUrl,
      tracePath: trace3, args: ["--resume", t1.json.session_id], label: `${label}-3`,
      stdinPrompt: `Turn 3 ${label}. ` + makeTokenAlignedFile(`${label}3`, 48_000),
    });
    const rawTrace = readFileSync(trace3, "utf8");
    expect(rawTrace, `${label}-3 must install compaction trace=${trace3}\n${rawTrace}`).toContain("event=installed");
    expect(rawTrace, `${label}-3 false no_compactable_context trace=${trace3}\n${rawTrace}`).not.toContain("no_compactable_context");
    expect(t3.code, `${label}-3 exited non-zero trace=${trace3} err=${t3.errText}\n${rawTrace}`).toBe(0);
    expect(t3.json.final_output ?? t3.json.output, `${label}-3`).toBe(`T3_${label}_DONE`);
    const d3 = parseDecisionTraces(trace3);
    const cmpIdx = d3.findIndex((x) => x.decision === "compact");
    expect(cmpIdx, `${label}-3 missing compact decision`).toBeGreaterThanOrEqual(0);
    const afterCmp = d3[cmpIdx + 1]!;
    expect(afterCmp.decision, afterCmp.raw).toBe("no_op");
    expect(afterCmp.prior_input_tokens, afterCmp.raw).toBeNull();
    expect(afterCmp.text_tokens, `${label}-3 rebuilt text_tokens should fit usable 50k: ${afterCmp.raw}`).toBeLessThan(50_000);
    expect(afterCmp.estimated_tokens, `${label}-3 rebuilt scaled estimate should exceed usable 50k (proving guard exercised): ${afterCmp.raw}`).toBeGreaterThan(50_000);
    if (kind === "anthropic_redacted") {
      expect(sentBodies.at(-1), `${label}-3 should have dropped redactedData after compaction`).not.toContain(`${label.toUpperCase()}_`);
    }
  };

  let passed = false;
  try {
    await runScenario("sig", modelSig, "anthropic_sig", 600);
    await runScenario("red", modelRed, "anthropic_redacted", 68 * 1024);
    passed = true;
  } finally {
    gateway.stop();
    if (passed) rmSync(root, { recursive: true, force: true });
    else console.error(`ratio-ncc evidence retained: ${root}`);
  }
}, 120_000);
