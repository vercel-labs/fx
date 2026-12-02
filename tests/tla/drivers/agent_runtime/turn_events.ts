// Runs one turn of the built fx along tests/tla/agent_runtime/TurnEvents.tla on
// each of its five surfaces, and has TLC check what each surface's client got
// of the turn.
//
// The turn is one prompt against a local fake model server: text and a read
// call, text and an edit call, then a final answer. Each surface records the
// events its client got, in order, as { k, c } records (TurnRules.tla): the
// client's own prompt as the start, each text (c is its number), each tool
// call (c is its number), and the surface's end of the turn.
//
//   acp    fx acp, through a plain ACP client: message chunks, each tool
//          call's tool_call and its completed update, and the prompt's answer
//   ask    fx ask: its text and its tool lines, in the order fx wrote them,
//          then the process's exit; a tool call is one line ("tool")
//   tui    the TUI in tmux (tests/e2e/tmux-helpers.ts), with its fake
//          Gateway: the text and the tool lines in the order the screen
//          shows them, then the composer coming back; anything the screen
//          shows later comes after the end
//   napi   the Node addon (zig-out/lib/libfx.node), through the SDK
//   wasm   fx-core.wasm (zig-out/bin/fx-core.wasm), through the SDK under
//          node --experimental-wasm-jspi
//
// napi and wasm run in turn_events_sdk.mjs, with host tools and a fake model
// server like the SDK's tests. Each run is checked twice: TurnEventsRules.tla
// checks it against the rules, and a run that breaks one is REJECTED by that
// rule's name; then TurnEventsTrace.tla checks it is a behavior of the model.
//
// --self-check also checks runs the model must reject: on acp, one with two
// events swapped and one with the end missing; on napi and wasm, the SDK's
// mutants (turn_events_sdk.mjs --mutant): drop-tool-end (ResultAfterCall),
// late-text (NothingAfterEnd), and double-final-text (TurnEvents: no rule
// forbids a repeated text, but the loop emits each text once); on ask, the
// real output with its final answer printed twice (TurnEvents) and with a
// tool line printed again (ResultAfterCall: a second result for one call); on
// tui, the real run with its last text moved after the end (NothingAfterEnd)
// and with a second end (EndsOnce).
//
// The three short sleeps after an end (acp, tui, and turn_events_sdk.mjs) are
// not waits for state: each is a window that catches an event a surface sends
// after its end, which the rules must then reject.
//
// Usage (from the repository root, after zig build; napi needs
// zig build libfx-napi -Dnapi-surface=core, and wasm needs
// zig build fx-core-wasm -Dwasm-surface=core):
//   bun tests/tla/drivers/agent_runtime/turn_events.ts
//   bun tests/tla/drivers/agent_runtime/turn_events.ts --surface acp,ask,tui
//   bun tests/tla/drivers/agent_runtime/turn_events.ts --self-check
//
// Exit codes: 0 every run accepted (and the self-check rejected), 1 a run the
// model cannot produce, 2 a toolchain, build, or harness failure.
import { existsSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { realpathSync } from "node:fs";
import { binary, targetHelpers, testEnvironment, worktree } from "../lib/context";
import { TLA_ROOT, outDir, runTlc, writeJson } from "../lib/tlc";
import { Client } from "../acp/turn_events/harness";

type Event = { k: string; c: number };
type Surface = "acp" | "ask" | "tui" | "napi" | "wasm";
type Verdict = "ACCEPTED" | "REJECTED" | "TOOL_ERROR";
type Run = { events: Event[]; error: string | null; output?: string };
type Checked = { verdict: Verdict; rule: string | null };

const SURFACES: Surface[] = ["acp", "ask", "tui", "napi", "wasm"];
const SPEC_DIR = join(TLA_ROOT, "agent_runtime");
const READ_ID = "te_read_1";
const EDIT_ID = "te_edit_1";
const CALLS: Record<string, number> = { [READ_ID]: 1, [EDIT_ID]: 2 };
const PROMPT = "Read the note, then edit it.";
const RULES = ["OneTurnAtATime", "EndsOnce", "ResultAfterCall", "NothingAfterEnd"];
const START: Event = { k: "start", c: 0 };
const END: Event = { k: "end", c: 0 };
const text = (c: number): Event => ({ k: "text", c });
// What the loop emits, in order, as each kind of surface shows it.
const STREAM_SCRIPT: Event[] = [
  START, text(1), { k: "tool_start", c: 1 }, { k: "tool_end", c: 1 },
  text(2), { k: "tool_start", c: 2 }, { k: "tool_end", c: 2 }, text(3), END,
];
const LINE_SCRIPT: Event[] = [START, text(1), { k: "tool", c: 1 }, text(2), { k: "tool", c: 2 }, text(3), END];
const SCRIPTS: Record<Surface, Event[]> = { acp: STREAM_SCRIPT, ask: LINE_SCRIPT, tui: LINE_SCRIPT, napi: STREAM_SCRIPT, wasm: STREAM_SCRIPT };

class Fixture {
  readonly root = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-turn-events-")));
  readonly home = join(this.root, "home");
  readonly workspace = join(this.root, "workspace");
  gateway: any = null;

  constructor() {
    mkdirSync(join(this.home, ".fx"), { recursive: true });
    mkdirSync(this.workspace, { recursive: true });
    writeFileSync(join(this.home, ".fx", "settings.json"), `${JSON.stringify({ session_titles: false, permission_mode: "full-access" })}\n`, { mode: 0o600 });
    writeFileSync(join(this.workspace, "read-me.txt"), "TURN_EVENTS_READ\n");
    writeFileSync(join(this.workspace, "edit-me.txt"), "before\n");
  }

  async env(): Promise<Record<string, string>> {
    const helpers = await targetHelpers();
    const finish = (unified: string) => ({ type: "finish", finishReason: { unified, raw: unified } });
    this.gateway = helpers.startFakeGateway([
      helpers.fakeGatewaySse([
        { type: "text-delta", id: "t1", delta: "TE_TEXT_1" },
        { type: "tool-call", toolCallId: READ_ID, toolName: "read_file", input: { path: "read-me.txt" } },
        finish("tool-calls"),
      ]),
      helpers.fakeGatewaySse([
        { type: "text-delta", id: "t2", delta: "TE_TEXT_2" },
        { type: "tool-call", toolCallId: EDIT_ID, toolName: "edit_file", input: { path: "edit-me.txt", old_string: "before", new_string: "after" } },
        finish("tool-calls"),
      ]),
      helpers.fakeGatewaySse([{ type: "text-delta", id: "t3", delta: "TE_TEXT_3" }, finish("stop")]),
    ], { models: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] }] });
    return testEnvironment({
      NO_COLOR: "1",
      HOME: this.home,
      AI_GATEWAY_API_KEY: "turn-events-fake-key",
      FX_TEST_SKIP_ONBOARDING: "1",
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_GATEWAY_BASE_URL: this.gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${this.gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CHAT_URL: this.gateway.chatUrl,
    });
  }

  dispose() {
    this.gateway?.stop();
    rmSync(this.root, { recursive: true, force: true });
  }
}

/// The number of a text that is exactly one TE_TEXT_<n> marker, else 0.
function textNumber(body: string): number {
  return Number(/^TE_TEXT_(\d)$/.exec(body.trim())?.[1] ?? 0);
}

function failure(err: unknown): string {
  return err instanceof Error ? err.message : String(err);
}

/// Adds a piece of text: pieces with nothing between them are one event,
/// numbered n only when the merged text is exactly the marker TE_TEXT_<n>,
/// and 0 otherwise, so a text sent twice is not taken for one.
function pushText(events: Event[], open: { body: string; event: Event | null }, piece: string) {
  if (!piece.trim()) return;
  if (open.event && events.at(-1) === open.event) {
    open.body += piece;
  } else {
    open.body = piece;
    open.event = { k: "text", c: 0 };
    events.push(open.event);
  }
  open.event.c = textNumber(open.body);
}

/// fx acp: everything a plain ACP client read after its prompt, in order,
/// with the prompt's answer as the end.
async function runAcp(): Promise<Run> {
  const fixture = new Fixture();
  let client: Client | null = null;
  let closed = false;
  try {
    const env = await fixture.env();
    client = new Client(Bun.spawn([binary, "acp"], { cwd: fixture.workspace, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" }));
    await client.request("initialize", { protocolVersion: 1, clientCapabilities: {} });
    const created = await client.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
    const sessionId = created.answer.result.sessionId;
    const from = client.inbox.length;
    const { answer, id } = await client.request("session/prompt", { sessionId, prompt: [{ type: "text", text: PROMPT }] });
    if (answer.result?.stopReason !== "end_turn") throw new Error(`prompt failed: ${JSON.stringify(answer)}`);
    // Anything fx still sends after the answer shows up here.
    await Bun.sleep(300);
    const end = await client.close();
    closed = true;
    if (end.exit !== 0 || end.stderr !== "") throw new Error(`fx acp exited ${end.exit}: ${end.stderr.slice(0, 300)}`);
    const events: Event[] = [START];
    const open = { body: "", event: null as Event | null };
    const started = new Set<string>();
    for (const message of client.inbox.slice(from)) {
      if (message.id === id && !("method" in message)) {
        events.push(END);
        continue;
      }
      const update = message.method === "session/update" ? message.params?.update : null;
      if (!update) continue;
      if (update.sessionUpdate === "agent_message_chunk") pushText(events, open, String(update.content?.text ?? ""));
      else if (update.sessionUpdate === "tool_call" && !started.has(update.toolCallId)) {
        started.add(update.toolCallId);
        events.push({ k: "tool_start", c: CALLS[update.toolCallId] ?? 0 });
      } else if (update.sessionUpdate === "tool_call_update" && ["completed", "failed"].includes(update.status)) {
        events.push({ k: "tool_end", c: CALLS[update.toolCallId] ?? 0 });
      }
    }
    return { events, error: null };
  } catch (err) {
    return { events: [], error: failure(err) };
  } finally {
    // A failed run still ends its fx acp: close() ends its input and kills it after 5 s.
    if (client && !closed) await client.close().catch(() => {});
    fixture.dispose();
  }
}

/// Every marker of a line surface, in the order it appears in `shown`:
/// each text's TE_TEXT_<n>, and a tool call's line by the file it names. A
/// marker that shows twice is two events, so TLC sees a repeated line.
function lineEvents(shown: string): Event[] {
  const events: Event[] = [];
  for (const match of shown.matchAll(/TE_TEXT_\d|read-me\.txt|edit-me\.txt/g)) {
    const token = match[0];
    if (token.startsWith("TE_TEXT_")) events.push(text(Number(token.slice(-1))));
    else events.push({ k: "tool", c: token === "read-me.txt" ? 1 : 2 });
  }
  return events;
}

/// How long fx ask may take; a hung fx ask fails this run, not the CI job.
const ASK_LIMIT_MS = 60_000;

/// The self-check's changes to fx ask's real output, as a wrapper that
/// rewrote what fx printed would make them.
const ASK_MUTANTS: Record<string, (output: string) => string> = {
  // The final answer printed twice.
  "final-answer-twice": (output) => {
    const last = output.split("\n").filter((line) => line.trim()).at(-1) ?? "";
    return `${output.replace(/\n*$/, "")}\n${last}\n`;
  },
  // The read tool's line printed again after the answer.
  "tool-line-twice": (output) => {
    const line = output.split("\n").find((entry) => entry.includes("read-me.txt")) ?? "";
    return `${output.replace(/\n*$/, "")}\n${line.replace(/TE_TEXT_\d/g, "")}\n`;
  },
};

/// fx ask: its text answer and its tool lines, written to one pipe in the
/// order fx wrote them, then its exit.
async function runAsk(mutant: string | null = null): Promise<Run> {
  const fixture = new Fixture();
  try {
    const env = await fixture.env();
    // exec, so the time limit's kill reaches fx itself.
    const child = Bun.spawn(["/bin/sh", "-c", 'exec "$0" ask --no-save "$1" 2>&1', binary, PROMPT], {
      cwd: fixture.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
    });
    let timedOut = false;
    const timer = setTimeout(() => {
      timedOut = true;
      child.kill("SIGKILL");
    }, ASK_LIMIT_MS);
    const chunks: Uint8Array[] = [];
    const reading = (async () => {
      for await (const chunk of child.stdout as ReadableStream<Uint8Array>) chunks.push(chunk);
    })();
    const exit = await child.exited;
    clearTimeout(timer);
    // A process fx left behind can hold the pipe open, so stop reading soon after the exit.
    await Promise.race([reading, Bun.sleep(2_000)]);
    const raw = Buffer.concat(chunks).toString("utf8");
    if (timedOut) throw new Error(`fx ask did not finish in ${ASK_LIMIT_MS / 1000} s: ${raw.slice(-300)}`);
    if (exit !== 0) throw new Error(`fx ask exited ${exit}: ${raw.slice(-300)}`);
    const output = mutant ? ASK_MUTANTS[mutant](raw) : raw;
    return { events: [START, ...lineEvents(output), END], error: null, output };
  } catch (err) {
    return { events: [], error: failure(err), output: "" };
  } finally {
    fixture.dispose();
  }
}

/// The TUI in tmux: the text and tool lines in the order its screen shows
/// them once the turn settled, then the end, then anything it shows later.
async function runTui(): Promise<Run> {
  const helpers = await targetHelpers();
  if (!helpers.tmuxAvailable()) return { events: [], error: "tmux is not installed" };
  const fixture = new Fixture();
  let session: any = null;
  try {
    const env = { ...(await fixture.env()), TERM: "xterm-256color", FX_PERMISSION_MODE: "full-access" };
    session = await helpers.TmuxSession.create({ cmd: helpers.shellQuote(binary), cwd: fixture.workspace, env, width: 120, height: 60, isolated: true });
    await session.waitForComposer(30_000);
    await session.sendText(PROMPT);
    await session.waitForPane((pane: string) => pane.includes("TE_TEXT_3") && helpers.hasEmptyComposer(pane) && helpers.turnSettled(pane), 30_000);
    const settled = await session.captureFullScrollback();
    await Bun.sleep(500);
    const later = await session.captureFullScrollback();
    const before = lineEvents(settled);
    // The scrollback only grows, so the markers past the settled capture's are what showed later.
    const after = lineEvents(later).slice(before.length);
    return { events: [START, ...before, END, ...after], error: null, output: later };
  } catch (err) {
    return { events: [], error: failure(err), output: "" };
  } finally {
    await session?.kill();
    fixture.dispose();
  }
}

/// The Node addon or fx-core.wasm, through the SDK, in turn_events_sdk.mjs.
async function runSdk(surface: "napi" | "wasm", mutant: string | null = null): Promise<Run> {
  const artifact = surface === "napi" ? join(worktree, "zig-out", "lib", "libfx.node") : join(worktree, "zig-out", "bin", "fx-core.wasm");
  if (!existsSync(artifact)) {
    const build = surface === "napi" ? "zig build libfx-napi -Dnapi-surface=core" : "zig build fx-core-wasm -Dwasm-surface=core";
    return { events: [], error: `missing ${artifact}; run ${build} first` };
  }
  const home = realpathSync(mkdtempSync(join(tmpdir(), "fx-tla-turn-events-sdk-")));
  try {
    const argv = [process.env.NODE ?? "node", ...(surface === "wasm" ? ["--experimental-wasm-jspi"] : []),
      join(import.meta.dirname, "turn_events_sdk.mjs"), surface === "napi" ? "native" : "wasm", ...(mutant ? ["--mutant", mutant] : [])];
    const child = Bun.spawn(argv, {
      cwd: worktree,
      env: testEnvironment({ HOME: home, FX_LIBFX_ADDON: join(worktree, "zig-out", "lib", "libfx.node"), FX_CORE_WASM: join(worktree, "zig-out", "bin", "fx-core.wasm") }),
      stdin: "ignore", stdout: "pipe", stderr: "pipe",
    });
    const [stdout, stderr, exit] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
    const line = stdout.trim().split("\n").at(-1) ?? "";
    let report: any = null;
    try {
      report = JSON.parse(line);
    } catch {
      return { events: [], error: `turn_events_sdk.mjs exited ${exit}: ${(stdout + stderr).slice(-400)}` };
    }
    if (exit !== 0 || report.error) return { events: [], error: `turn_events_sdk.mjs exited ${exit}: ${String(report.error).slice(0, 400)}` };
    if (report.stopReason !== "end_turn") return { events: [], error: `turn ended with ${report.stopReason}` };
    return { events: report.events, error: null, output: stderr };
  } finally {
    rmSync(home, { recursive: true, force: true });
  }
}

function record(event: Event): string {
  return `[k |-> ${JSON.stringify(event.k)}, c |-> ${event.c}]`;
}

function obsModule(script: Event[], events: Event[]): string {
  return [
    "--------------------------- MODULE TurnEventsObs ---------------------------",
    "(* Generated from one observed fx run. *)",
    "EXTENDS Integers",
    `TScript == <<${script.map(record).join(", ")}>>`,
    "TraceLog == <<",
    events.map((event) => `  ${record(event)}`).join(",\n"),
    ">>",
    "=============================================================================",
    "",
  ].join("\n");
}

const RULES_CFG = ["SPECIFICATION Spec", "INVARIANTS", ...RULES.map((rule) => `    ${rule}`), "CHECK_DEADLOCK FALSE", ""].join("\n");

function traceCfg(surface: Surface): string {
  return [
    "CONSTANTS",
    "    Script <- TScript",
    `    Queued = ${surface === "tui" ? "TRUE" : "FALSE"}`,
    `    Libfx = ${surface === "napi" || surface === "wasm" ? "TRUE" : "FALSE"}`,
    "    Clients = FALSE",
    "    MaxSteers = 0",
    "    Today = FALSE",
    '    Mutation = "none"',
    "INIT TraceInit",
    "NEXT TraceNext",
    "INVARIANT NotDone",
    "CHECK_DEADLOCK FALSE",
    "",
  ].join("\n");
}

/// The rules first, so a run that breaks one is rejected by its name; then
/// the whole model.
async function validate(surface: Surface, events: Event[], dir: string): Promise<Checked> {
  if (events.length === 0) return { verdict: "TOOL_ERROR", rule: null };
  const script = SCRIPTS[surface];
  const rulesDir = join(dir, "rules");
  const modelDir = join(dir, "model");
  for (const target of [rulesDir, modelDir]) {
    mkdirSync(target, { recursive: true });
    writeFileSync(join(target, "TurnEventsObs.tla"), obsModule(script, events));
  }
  writeFileSync(join(rulesDir, "TurnEventsRules.cfg"), RULES_CFG);
  const rules = await runTlc(rulesDir, "TurnEventsRules.tla", "TurnEventsRules.cfg", ["TurnRules.tla", "TurnEventsRules.tla"], SPEC_DIR);
  if (rules.exitCode === 12 && rules.violated && RULES.includes(rules.violated)) return { verdict: "REJECTED", rule: rules.violated };
  if (!(rules.exitCode === 0 && /No error has been found/.test(rules.output))) return { verdict: "TOOL_ERROR", rule: null };
  writeFileSync(join(modelDir, "TurnEventsTrace.cfg"), traceCfg(surface));
  const run = await runTlc(modelDir, "TurnEventsTrace.tla", "TurnEventsTrace.cfg", ["TurnRules.tla", "TurnEvents.tla", "TurnEventsTrace.tla"], SPEC_DIR);
  if (run.exitCode === 12 && run.violated === "NotDone") return { verdict: "ACCEPTED", rule: null };
  if (run.exitCode === 0 && /No error has been found/.test(run.output)) return { verdict: "REJECTED", rule: "TurnEvents" };
  return { verdict: "TOOL_ERROR", rule: null };
}

function surfacesFromArgs(argv: string[]): Surface[] | string {
  const at = argv.indexOf("--surface");
  if (at < 0) return SURFACES;
  const names = (argv[at + 1] ?? "").split(",").filter(Boolean);
  const unknown = names.filter((name) => !SURFACES.includes(name as Surface));
  if (names.length === 0 || unknown.length > 0) return `--surface takes a comma-separated list of ${SURFACES.join(", ")}`;
  return SURFACES.filter((name) => names.includes(name));
}

type Result = { name: string; verdict: Verdict; rule: string | null; expect: Verdict; expectRule: string | null; observed: Event[]; error: string | null };

async function main(): Promise<number> {
  try {
    readFileSync(binary);
  } catch {
    console.error(`missing ${binary}; run zig build first or set FX_BIN`);
    return 2;
  }
  const surfaces = surfacesFromArgs(process.argv);
  if (typeof surfaces === "string") {
    console.error(surfaces);
    return 2;
  }
  const selfCheck = process.argv.includes("--self-check");
  const reportDir = outDir("agent-runtime-turn-events");
  const results: Result[] = [];
  const outputs: Record<string, string> = {};
  const check = async (name: string, surface: Surface, run: Run, expect: Verdict, expectRule: string | null) => {
    const checked = run.error ? { verdict: "TOOL_ERROR" as Verdict, rule: null } : await validate(surface, run.events, join(reportDir, name.replaceAll(" ", "-")));
    results.push({ name, ...checked, expect, expectRule, observed: run.events, error: run.error });
  };
  const runs: Partial<Record<Surface, Run>> = {};
  for (const surface of surfaces) {
    const run = surface === "acp" ? await runAcp()
      : surface === "ask" ? await runAsk()
      : surface === "tui" ? await runTui()
      : await runSdk(surface);
    runs[surface] = run;
    if (run.output) outputs[surface] = run.output.slice(-2000);
    await check(surface, surface, run, "ACCEPTED", null);
  }
  if (selfCheck) {
    const acp = runs.acp;
    if (acp && !acp.error && acp.events.length >= 2) {
      const swapped = acp.events.map((event) => ({ ...event }));
      [swapped[1], swapped[2]] = [swapped[2], swapped[1]];
      await check("acp control swapped", "acp", { events: swapped, error: null }, "REJECTED", "TurnEvents");
      await check("acp control missing", "acp", { events: acp.events.slice(0, -1), error: null }, "REJECTED", "TurnEvents");
    }
    for (const surface of ["napi", "wasm"] as const) {
      if (!surfaces.includes(surface)) continue;
      await check(`${surface} mutant drop-tool-end`, surface, await runSdk(surface, "drop-tool-end"), "REJECTED", "ResultAfterCall");
      await check(`${surface} mutant late-text`, surface, await runSdk(surface, "late-text"), "REJECTED", "NothingAfterEnd");
      await check(`${surface} mutant double-final-text`, surface, await runSdk(surface, "double-final-text"), "REJECTED", "TurnEvents");
    }
    if (surfaces.includes("ask")) {
      await check("ask mutant final-answer-twice", "ask", await runAsk("final-answer-twice"), "REJECTED", "TurnEvents");
      await check("ask mutant tool-line-twice", "ask", await runAsk("tool-line-twice"), "REJECTED", "ResultAfterCall");
    }
    const tui = runs.tui;
    if (tui && !tui.error) {
      const end = tui.events.findIndex((event) => event.k === "end");
      const lastText = tui.events.slice(0, end).findLastIndex((event) => event.k === "text");
      const late = [...tui.events];
      const [moved] = late.splice(lastText, 1);
      late.push(moved);
      await check("tui mutant event-after-end", "tui", { events: late, error: null }, "REJECTED", "NothingAfterEnd");
      await check("tui mutant double-end", "tui", { events: [...tui.events, END], error: null }, "REJECTED", "EndsOnce");
    }
  }
  for (const result of results) {
    const order = result.observed.map((event) => `${event.k}${event.c || ""}`).join(" ");
    const verdict = result.rule ? `${result.verdict} by ${result.rule}` : result.verdict;
    const expected = result.expectRule ? `${result.expect} by ${result.expectRule}` : result.expect;
    console.log(`${result.name}: ${verdict} (expected ${expected}) [${order}]${result.error ? ` ${result.error}` : ""}`);
  }
  writeJson(join(reportDir, "summary.json"), { results, outputs });
  console.log(`report: ${reportDir}`);
  if (results.some((result) => result.verdict === "TOOL_ERROR")) return 2;
  return results.every((result) => result.verdict === result.expect && result.rule === result.expectRule) ? 0 : 1;
}

process.exit(await main());
