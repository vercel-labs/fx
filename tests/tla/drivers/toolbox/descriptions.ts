// Runs the built fx binary along the description rules of
// tests/tla/toolbox/Toolbox.tla and has TLC check every run it observes
// (ToolboxDescTrace.tla).
//
// Each run is one saved session in a fresh HOME with one skill, desc-skill,
// in ~/.fx/skills. A run is a list of turns, and each turn is its own
// `fx ask --json` process: the first starts the session and the rest resume
// it. Before each turn the driver writes the skill's description: the words
// the menu showed first (1) or other words (2). A long turn answers with
// about 238 KB, so the turn after it compacts before its request. For each
// turn the driver reads its request at a local fake gateway: which words the
// menu shows, which words the newest description note tells, and how many
// description notes the request added. TLC replays the runs through the
// model's own TurnStart, Resume, Compact, and Send actions, one run at a
// time. --self-check also replays them through each planted defect about
// descriptions, and each one must reject at least one run.
//
// Usage (from the repository root, after zig build):
//   bun tests/tla/drivers/toolbox/descriptions.ts
//   bun tests/tla/drivers/toolbox/descriptions.ts --self-check
//
// Exit codes: 0 every run accepted (and every defect rejected one), 1 a run
// the model cannot produce, 2 a toolchain, build, or harness failure.
import { existsSync, mkdirSync, mkdtempSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { binary, targetHelpers, testEnvironment } from "../lib/context";
import { TLA_ROOT, outDir, runTlc, writeJson } from "../lib/tlc";

type Words = 1 | 2;
type Turn = { d: Words; long?: boolean };
type Step =
  | { a: "turn"; d: Words }
  | { a: "resume" }
  | { a: "compact" }
  | { a: "send"; added: number; believed: Words; menu: Words };
type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";
type Message = { role?: string; content?: unknown };

const MODEL = "fixture/toolbox-descriptions";
const SKILL = "desc-skill";
const WORDS: Record<Words, string> = {
  1: "Write the notes for one release from the merged pull requests.",
  2: "Draft the notes for one version from its changelog.",
};
// How a description note opens, and the note for words that went back to the
// menu's (src/core/tooling/toolbox.zig).
const NOTE_HEADING = "These toolbox entries now say something other than the toolbox menu above:";
const NOTE_BACK = "Each toolbox entry now says what the toolbox menu above says about it.";
const SUMMARY = "<compacted_conversation>";
// About 238 KB of words, which fx estimates at about 66,000 tokens, sent
// without usage: past 25% of the window, so the next turn compacts.
const LONG_REPLY = "alpha beta gamma ".repeat(14_000);
const tlaDir = join(TLA_ROOT, "toolbox");

const RUNS: Turn[][] = [
  // An edit before a resume is noted once, and the next resume notes nothing.
  [{ d: 1 }, { d: 2 }, { d: 2 }],
  // Words that go back to the menu's are noted too, once.
  [{ d: 1 }, { d: 2 }, { d: 1 }, { d: 1 }],
  // A compaction that folds the turn with the note notes it again.
  [{ d: 1 }, { d: 2, long: true }, { d: 2 }, { d: 2 }],
  // A turn that notes and then compacts keeps its note, and the next turn
  // notes nothing.
  [{ d: 1, long: true }, { d: 2 }, { d: 2 }],
  // A turn that goes back to the menu's words, and compacts.
  [{ d: 1 }, { d: 2, long: true }, { d: 1 }, { d: 1 }],
  // Nothing changes: no note, a compaction included.
  [{ d: 1, long: true }, { d: 1 }, { d: 1 }],
];

// The planted defects a run of `fx ask` can show; compact_forgets_kept_note
// shows only in one process that runs two turns, as the terminal does.
const DEFECTS = ["names_only_hash", "compact_keeps_desc_note", "resume_forgets_desc_note", "desc_rewrites_menu", "resume_drops_kept_note"];

function text(content: unknown): string {
  if (typeof content === "string") return content;
  if (Array.isArray(content)) return content.map((part) => (part && typeof part === "object" && "text" in part ? String(part.text) : "")).join("");
  return "";
}

// The words a description note or the menu gives desc-skill in `value`, or null.
function wordsIn(value: string): Words | null {
  for (const words of [1, 2] as Words[]) if (value.includes(`- ${SKILL}: ${WORDS[words]}`)) return words;
  return null;
}

// The description notes in `messages`, oldest first, as the words each tells:
// the menu's words for the note that says every entry says what it says.
function notesIn(messages: Message[], menu: Words): Words[] {
  const notes: Words[] = [];
  for (const message of messages) {
    const value = text(message.content);
    if (value.includes(NOTE_BACK)) notes.push(menu);
    else if (value.includes(NOTE_HEADING)) notes.push(wordsIn(value.slice(value.indexOf(NOTE_HEADING))) ?? 0 as Words);
  }
  return notes;
}

function sameMessages(a: Message[], b: Message[]): boolean {
  const strip = (message: Message) => JSON.stringify(message, (key, value) => (key === "providerOptions" ? undefined : value));
  return a.length <= b.length && a.every((message, index) => strip(message) === strip(b[index]!));
}

// Each message of `prompt` as its role and the start of its text, so a
// rejected run shows where its notes sat.
function outline(prompt: Message[]): string[] {
  return prompt.map((message) => `${message.role}: ${text(message.content).replace(/\s+/g, " ").slice(0, 90)}`);
}

async function runTurns(helpers: any, id: string, turns: Turn[], scratch: string): Promise<{ steps: Step[]; prompts: string[][]; error: string | null }> {
  const root = mkdtempSync(join(scratch, `${id}-`));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  const skill = join(home, ".fx", "skills", SKILL);
  mkdirSync(skill, { recursive: true });
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(home, ".fx", "settings.json"), JSON.stringify({ session_titles: false }));
  let reply = "";
  const gateway = helpers.startDynamicFakeGateway(
    () =>
      helpers.fakeGatewaySse([
        { type: "text-delta", id: "answer_1", delta: reply },
        { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
      ]),
    { models: [{ id: MODEL, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_192 }] },
  );
  const steps: Step[] = [];
  const prompts: string[][] = [];
  let session = "";
  let previous: Message[] | null = null;
  try {
    for (const [index, turn] of turns.entries()) {
      writeFileSync(join(skill, "SKILL.md"), `---\nname: ${SKILL}\ndescription: ${WORDS[turn.d]}\n---\n\n# ${SKILL}\n\nBody.\n`);
      reply = turn.long ? LONG_REPLY : `TURN_${index}_DONE`;
      const before = gateway.requests.length;
      const args = ["ask", "--json", "--auto", ...(session ? ["--resume", session] : []), `Turn ${index}: say done.`];
      const child = Bun.spawn([binary, ...args], {
        cwd: workspace,
        env: testEnvironment({
          HOME: home,
          AI_GATEWAY_API_KEY: "fake-toolbox-descriptions-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_MODEL: MODEL,
          FX_AUTO_COMPACT_PERCENT: "25",
        }),
        stdin: "ignore",
        stdout: "pipe",
        stderr: "pipe",
        // A turn that hangs is killed, and its exit fails the run.
        timeout: 60_000,
        killSignal: "SIGKILL",
      });
      const [stdout, stderr, exit] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
      if (exit !== 0) return { steps, prompts, error: `turn ${index} exited ${exit}: ${stderr.trim().slice(-400)}` };
      session ||= JSON.parse(stdout).session_id;
      // Model requests carry tools; a summary request carries none.
      const requests = gateway.requests.slice(before).map((request: { body: string }) => JSON.parse(request.body)).filter((body: any) => (body.tools ?? []).length > 0);
      if (requests.length !== 1) return { steps, prompts, error: `turn ${index} sent ${requests.length} model requests, not 1` };
      const prompt: Message[] = requests[0].prompt;
      prompts.push(outline(prompt));
      const extends_ = previous !== null && sameMessages(previous, prompt);
      const compacted = previous !== null && !extends_ && prompt.some((message) => text(message.content).includes(SUMMARY));
      const expected = index > 0 && turns[index - 1]!.long === true;
      if (compacted !== expected) return { steps, prompts, error: `turn ${index} ${compacted ? "compacted" : "did not compact"}; the driver expected otherwise` };
      const menu = wordsIn(prompt.filter((message) => message.role === "system").map((message) => text(message.content)).join("\n"));
      if (menu === null) return { steps, prompts, error: `turn ${index}'s menu does not list ${SKILL} with either description` };
      // A turn's notes ride on its own message, the last user message. After
      // a compaction, the messages the turn added start there.
      const lastUser = prompt.findLastIndex((message) => message.role === "user");
      const fresh = extends_ ? prompt.slice(previous!.length) : prompt.slice(lastUser);
      const all = notesIn(prompt, menu);
      if (all.includes(0 as Words)) return { steps, prompts, error: `turn ${index} holds a description note without ${SKILL}'s words` };
      if (index > 0) steps.push({ a: "resume" });
      steps.push({ a: "turn", d: turn.d });
      if (compacted) steps.push({ a: "compact" });
      steps.push({ a: "send", added: notesIn(fresh, menu).length, believed: all.at(-1) ?? menu, menu });
      previous = prompt;
    }
    return { steps, prompts, error: null };
  } finally {
    gateway.stop();
    rmSync(root, { recursive: true, force: true });
  }
}

function tlaStep(step: Step): string {
  const fields = { a: `"${step.a}"`, d: "0", added: "0", believed: "0", menu: "0" };
  if (step.a === "turn") fields.d = String(step.d);
  if (step.a === "send") Object.assign(fields, { added: String(step.added), believed: String(step.believed), menu: String(step.menu) });
  return `[${Object.entries(fields).map(([key, value]) => `${key} |-> ${value}`).join(", ")}]`;
}

function observedModule(steps: Step[]): string {
  return [
    "--------------------------- MODULE ToolboxDescObserved ---------------------------",
    "(* Generated by tests/tla/drivers/toolbox/descriptions.ts. Do not edit. *)",
    `Observed == << ${steps.map(tlaStep).join(",\n  ")} >>`,
    "=============================================================================",
    "",
  ].join("\n");
}

async function runTrace(steps: Step[], bug: string, parent: string): Promise<{ verdict: Verdict; dir: string }> {
  const dir = mkdtempSync(join(parent, `trace-${bug}-`));
  writeFileSync(join(dir, "ToolboxDescObserved.tla"), observedModule(steps));
  writeFileSync(join(dir, "trace.cfg"), [
    "SPECIFICATION TraceSpec",
    "CONSTANTS",
    `  MaxActions = ${steps.length + 1}`,
    "  MaxIds = 1",
    `  Bug = "${bug}"`,
    "INVARIANT NotAllMatched",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n"));
  const run = await runTlc(dir, "ToolboxDescTrace.tla", "trace.cfg", ["Toolbox.tla", "ToolboxDescTrace.tla"], tlaDir);
  if (run.exitCode === 12 && run.violated === "NotAllMatched") return { verdict: "ACCEPTED", dir };
  if (run.exitCode === 0 && run.output.includes("No error has been found")) return { verdict: "REJECTED", dir };
  return { verdict: "TOOL_ERROR", dir };
}

async function main(): Promise<number> {
  if (!existsSync(binary)) {
    console.log(`TOOL_ERROR: missing ${binary}; run zig build first or set FX_TLA_BIN`);
    return 2;
  }
  const helpers = await targetHelpers();
  const out = outDir("toolbox-descriptions");
  const scratch = realpathSync(out);
  const started = performance.now();
  const runs = await Promise.all(RUNS.map((turns, index) => runTurns(helpers, `run${index}`, turns, scratch)));
  const seconds = ((performance.now() - started) / 1000).toFixed(1);
  writeJson(join(out, "observations.json"), runs.map((run, index) => ({ turns: RUNS[index], ...run })));
  console.log(`${RUNS.length} runs with ${binary} in ${seconds}s`);
  console.log(`observations: ${join(out, "observations.json")}`);
  const broken = runs.findIndex((run) => run.error !== null);
  if (broken >= 0) {
    console.log(`TOOL_ERROR: run ${broken}: ${runs[broken]!.error}`);
    return 2;
  }
  let failed = false;
  for (const [index, run] of runs.entries()) {
    const design = await runTrace(run.steps, "none", out);
    console.log(`run ${index} ${JSON.stringify(RUNS[index])}: ${design.verdict} (TLC work ${design.dir})`);
    if (design.verdict === "TOOL_ERROR") return 2;
    if (design.verdict === "REJECTED") {
      console.log(`  steps the model cannot produce: ${JSON.stringify(run.steps)}`);
      failed = true;
    }
  }
  if (failed) return 1;
  if (process.argv.includes("--self-check")) {
    for (const bug of DEFECTS) {
      const rejected: number[] = [];
      for (const [index, run] of runs.entries()) {
        const defect = await runTrace(run.steps, bug, out);
        if (defect.verdict === "TOOL_ERROR") {
          console.log(`TOOL_ERROR: self-check ${bug} on run ${index} (TLC work ${defect.dir})`);
          return 2;
        }
        if (defect.verdict === "REJECTED") rejected.push(index);
      }
      console.log(`self-check, planted defect ${bug}: rejects runs ${JSON.stringify(rejected)} (must reject one)`);
      if (rejected.length === 0) return 1;
    }
  }
  console.log("ACCEPTED");
  return 0;
}

try {
  process.exit(await main());
} catch (error) {
  console.error(error);
  process.exit(2);
}
