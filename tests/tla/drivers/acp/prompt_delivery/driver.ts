// Runtime driver: runs the real `fx acp` binary through plans of prompts,
// steers, queued prompts, tool calls and stops while a turn runs, and asks TLC
// whether each run is a behavior of tests/tla/acp/AcpPromptDelivery.tla.
//
//   bun tests/tla/drivers/acp/prompt_delivery/driver.ts                 # after zig build
//   bun tests/tla/drivers/acp/prompt_delivery/driver.ts --model today   # the baseline
//   bun tests/tla/drivers/acp/prompt_delivery/driver.ts --self-check    # and the planted fx bug
//
// --model rules (the default) checks the sh.fx rules for steers and queued
// prompts, which fx's ACP path follows; every plan must match them. --model
// today checks the model of fx's ACP path before the rules landed, which the
// plans that exercise a rule must now fail.
//
// The fake Gateway holds every model reply after its first text piece, or
// before any byte in a silent plan, until the driver ends it, with a shell
// tool call that waits for the driver or with final text, so each prompt
// arrives in a known phase of the turn. A steer in "gen" cuts the running
// model request short, even before its first byte; fx's trace says whether
// it did, and a steer that waits there is observed with phase "gen", which no
// rules step allows. A plan's race steer is followed by a close or a stop
// without waiting for the cut, and the run is checked in whichever order fx
// took them, both of which the model allows. No model calls.
//
// --self-check also builds fx with one planted bug, admission-not-reply:
// provider admission publishes no phase, so a steer that arrives before the
// first byte waits. The driver must reject that fx on the silent plan, and the
// replay under the model's Today semantics must name NoSteerWaitsOnReply. The
// bug is patched into a copy of the source in the report folder, so the
// product build never holds it.
import { copyFileSync, existsSync, mkdirSync, readFileSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { binary, worktree } from "../../lib/context";
import { type Acp, Fixture, waitFor } from "./harness";
import { outDir, sha256File, sha256Text, tlcToolchain, writeJson } from "./tlc";
import { type Answer, type Bounds, NO_ANSWER, type Observation, validate } from "./trace";

// ------------------------------------------------------------------ plans --

/// P and M are plain prompts, S1 and S2 steers, I a steer with an image, and
/// Q1 and Q2 queued prompts, as in the model.
type Label = "P" | "M" | "S1" | "S2" | "I" | "Q1" | "Q2";
type Step =
  | { op: "send"; msg: Label; race?: "now" | "queued" } // a prompt while no turn runs starts one; otherwise it arrives mid-turn
  | { op: "tool" }               // the held reply ends with a tool call, which runs
  | { op: "tool_end" }           // the tool ends, and the turn's next request arrives
  | { op: "final" }              // the held reply ends with final text, and the turn ends
  | { op: "cancel" }             // session/cancel
  | { op: "withdraw"; msg: Label } // $/cancel_request for a prompt that hasn't run
  | { op: "close" };             // session/close
/// `silent`: every held reply sends no byte until the driver ends it.
type Plan = { name: string; steps: Step[]; silent?: boolean };

const send = (msg: Label): Step => ({ op: "send", msg });
const TOOL: Step = { op: "tool" };
const TOOL_END: Step = { op: "tool_end" };
const FINAL: Step = { op: "final" };
const CANCEL: Step = { op: "cancel" };
const CLOSE: Step = { op: "close" };
const withdraw = (msg: Label): Step => ({ op: "withdraw", msg });
/// A steer in "gen" whose cut the driver does not wait for: the close or stop
/// that follows races the turn's next request. With "now" the driver sends it
/// at once, so it usually wins; with "queued", once fx's trace shows the steer
/// queued, so the cut usually wins. Either order must match the model.
const race = (msg: Label, when: "now" | "queued" = "now"): Step => ({ op: "send", msg, race: when });

const PLANS: Plan[] = [
  { name: "t1-steer-joins-after-tool", steps: [send("P"), send("S1"), TOOL, TOOL_END, FINAL] },
  { name: "t2-steer-continues-at-reply-end", steps: [send("P"), send("S1"), FINAL] },
  { name: "t3-stop-during-tool", steps: [send("P"), TOOL, send("S1"), CANCEL, FINAL] },
  { name: "t4-refusals", steps: [send("P"), send("M"), send("I"), send("Q1"), FINAL, FINAL] },
  { name: "t5-two-steers", steps: [send("P"), send("S1"), TOOL, send("S2"), TOOL_END, FINAL] },
  { name: "t6-steer-starts-a-turn", steps: [send("S1"), send("Q1"), FINAL, FINAL] },
  { name: "t7-stop-while-streaming", steps: [send("P"), send("S1"), CANCEL] },
  { name: "t8-second-turn", steps: [send("P"), FINAL, send("Q1"), send("S1"), TOOL, TOOL_END, FINAL] },
  { name: "t9-withdraw", steps: [send("P"), TOOL, send("S1"), send("Q1"), withdraw("S1"), withdraw("Q1"), TOOL_END, FINAL] },
  { name: "t10-close", steps: [send("P"), TOOL, send("S1"), send("Q1"), CLOSE] },
  { name: "t11-stopped-steers-run-together", steps: [send("P"), TOOL, send("S1"), send("S2"), send("Q1"), CANCEL, FINAL, FINAL] },
  { name: "t12-steer-before-first-byte", silent: true, steps: [send("P"), send("S1"), FINAL] },
  { name: "t13-steer-before-first-byte-then-close", silent: true, steps: [send("P"), race("S1"), CLOSE] },
  { name: "t14-steer-before-first-byte-then-stop", silent: true, steps: [send("P"), race("S1"), CANCEL] },
  { name: "t15-queued-steer-before-first-byte-then-close", silent: true, steps: [send("P"), race("S1", "queued"), CLOSE] },
  { name: "t16-queued-steer-before-first-byte-then-stop", silent: true, steps: [send("P"), race("S1", "queued"), CANCEL] },
];

/// The plan the planted fx bug must fail.
const MUTANT_PLAN = "t12-steer-before-first-byte";

const KIND: Record<Label, "plain" | "steer" | "queue"> = { P: "plain", M: "plain", S1: "steer", S2: "steer", I: "steer", Q1: "queue", Q2: "queue" };
// The model's NoDelivery: an answer with no sh.fx/delivery result.
const NO_DELIVERY = "no delivery result";
const marker = (label: string) => `${label}-mk7`;

function promptParams(sessionId: string, label: Label): Record<string, unknown> {
  const prompt = label === "I"
    ? [{ type: "image", mimeType: "image/png", data: "iVBORw0KGgo=" }]
    : [{ type: "text", text: `${marker(label)} please` }];
  const kind = KIND[label];
  const meta = kind === "plain" ? undefined : { "sh.fx/delivery": kind };
  return { sessionId, prompt, ...(meta ? { _meta: meta } : {}) };
}

function answerOf(response: any): Answer {
  if (response?.error) return { kind: "err", stop: "", delivery: "", code: Number(response.error.code) };
  const meta = response?.result?._meta ?? {};
  const delivery = meta["sh.fx/steeringDelivery"] ?? NO_DELIVERY;
  return { kind: "ok", stop: String(response?.result?.stopReason ?? ""), delivery: String(delivery), code: 0 };
}

// ------------------------------------------------------------------ runs --

async function runPlan(plan: Plan, dir: string, fxBin: string = binary) {
  mkdirSync(dir, { recursive: true });
  const fixture = new Fixture(fxBin, plan.silent ?? false);
  const observations: Observation[] = [];
  const answers: Record<string, Answer> = {};
  const outstanding = new Map<string, Promise<void>>();
  const requestIds = new Map<string, number>();
  const finished = new Set<string>();   // labels of turns that have ended
  let running = false;
  let phase: "gen" | "tool" = "gen";    // the running turn: streaming a reply, or running a tool
  let holdIndex = 0;                    // the held reply of the running request
  let error: string | null = null;
  /// A race steer fx queued, observed with the close or stop that follows.
  let racing: { label: Label; answersAtSend: Record<string, Answer>; requests: number } | null = null;

  type Check = { answers?: boolean; answersAt?: Record<string, Answer>; ctx?: string[]; phase?: string };
  const observe = (act: string, msg = "none", check: Check = {}) => {
    observations.push({
      act, msg, checkAnswers: (check.answers ?? false) || check.answersAt !== undefined,
      answers: structuredClone(check.answersAt ?? answers),
      checkCtx: check.ctx !== undefined, ctx: check.ctx ?? [],
      checkPhase: check.phase !== undefined, phase: check.phase ?? "",
    });
  };
  /// The reply_end check for a steer the turn took: the prompts of the first model request
  /// after `from` that holds `label`. A close or stop can end that request before it goes
  /// out, and the turn has still taken the steer, so without the request nothing is checked.
  const takenCheck = (label: Label, from: number): Check => {
    const index = fixture.holds.findIndex((hold, at) => at >= from && hold.body.includes(marker(label)));
    if (index === -1) return {};
    holdIndex = index + 1;
    return { ctx: currentCtx() };
  };
  /// Where fx's stream holds the update that shows steer `label` joining a turn, or -1.
  const steerShownAt = (acp: Acp, label: Label) => acp.inbound.findIndex((message) =>
    message.method === "session/update" && message.params?.update?.sessionUpdate === "user_message_chunk" &&
    message.params.update._meta?.["sh.fx/steerInput"]?.requestId === requestIds.get(label));
  const answerAt = (acp: Acp, label: string) => acp.inbound.findIndex((message) => !("method" in message) && message.id === requestIds.get(label));
  /// The prompts the latest model request holds for the running turn.
  const currentCtx = () => {
    const body = fixture.holds[holdIndex - 1]?.body ?? "";
    return (Object.keys(KIND) as Label[]).filter((label) => body.includes(marker(label)) && !finished.has(label));
  };
  const waitForRequest = async (count: number) => {
    await waitFor(`model request ${count}`, () => fixture.holds.length >= count);
    holdIndex = count;
  };
  const answered = (labels: string[]) => labels.every((label) => answers[label] !== undefined);
  /// Prompts fx holds that no turn has answered: they run next.
  const pending = () => [...outstanding.keys()].filter((label) => answers[label] === undefined);
  /// After a turn ends with `ctx`: the next turn starts with what waits, or
  /// nothing runs. Returns the next turn's prompts to check, or undefined.
  const startNext = async (ctx: string[], requests: number): Promise<string[] | undefined> => {
    for (const label of ctx) finished.add(label);
    for (const label of [...outstanding.keys()]) if (answers[label] !== undefined) outstanding.delete(label);
    if (pending().length === 0) {
      running = false;
      return undefined;
    }
    await waitForRequest(Math.max(requests + 1, fixture.holds.length));
    running = true;
    phase = "gen";
    return currentCtx();
  };

  try {
    await fixture.init();
    const acp = await fixture.start({ protocolVersion: 1, clientCapabilities: { _meta: { "sh.fx/promptDelivery": {} } } });
    const created = await acp.request("session/new", { cwd: fixture.workspace, mcpServers: [] });
    const sessionId = created.result?.sessionId;
    if (typeof sessionId !== "string") throw new Error(`session/new failed: ${JSON.stringify(created.error)}`);

    for (const step of plan.steps) {
      if (step.op === "send") {
        const label = step.msg;
        const requests = fixture.holds.length;
        const steersBefore = fixture.queuedSteers();
        const promptsBefore = fixture.queuedPrompts();
        let settled = false;
        const pendingAnswer = acp.request("session/prompt", promptParams(sessionId, label)).then((response) => {
          answers[label] = answerOf(response);
          settled = true;
        });
        requestIds.set(label, acp.lastRequestId);
        outstanding.set(label, pendingAnswer);
        let cut = false;
        let waits = false;
        if (!running) {
          // No turn runs: the prompt starts one.
          await waitForRequest(requests + 1);
          running = true;
          phase = "gen";
        } else if (KIND[label] === "steer" && label !== "I" && phase === "gen") {
          // A race steer is followed at once by the close or stop: fx reads its input in order,
          // so it takes the steer first, and the turn's next request races that close or stop.
          // Otherwise fx answers at once, or queues the steer, and its trace says whether the
          // steer cut the running model request short; the turn's next request then holds it.
          if (step.race !== "now") await waitFor(`fx to take ${label}`, () => settled || fixture.queuedSteers() > steersBefore);
          if (step.race) racing = { label, answersAtSend: structuredClone(answers), requests };
          if (step.race) {
            // Observed with the close or stop that follows.
          } else if (!settled && fixture.lastSteerInterrupts()) {
            await waitForRequest(requests + 1);
            cut = true;
          } else if (!settled) {
            waits = true;
          }
        } else if (KIND[label] === "queue") {
          await waitFor(`fx to queue ${label}`, () => settled || fixture.queuedPrompts() > promptsBefore);
        } else {
          // fx answers at once, or the steer waits for the turn's next request.
          await waitFor(`fx to take ${label}`, () => settled || fixture.queuedSteers() > steersBefore);
        }
        if (settled) outstanding.delete(label);
        if (step.race) {
          // Observed with the close or stop that follows, once the order is known.
        } else if (waits) {
          // The steer waits while the model request runs, which no rules step allows
          // (NoSteerWaitsOnReply), so TLC rejects the run here.
          observe("send", label, { answers: true, phase: "gen" });
        } else if (cut) {
          // In the model the steer ends the stream and waits, and the turn's
          // next request takes it (ReplyEnd with steers waiting).
          observe("send", label, { answers: true });
          observe("reply_end", "none", { ctx: currentCtx() });
        } else {
          observe("send", label, { answers: true, ctx: currentCtx() });
        }
      } else if (step.op === "tool") {
        fixture.holds[holdIndex - 1]!.end("tool");
        const files = fixture.toolFiles(fixture.toolCount);
        await waitFor("the tool to start", () => existsSync(files.started));
        phase = "tool";
        observe("stream_end");
        observe("tool_call");
      } else if (step.op === "tool_end") {
        writeFileSync(fixture.toolFiles(fixture.toolCount).go, "");
        await waitForRequest(fixture.holds.length + 1);
        phase = "gen";
        observe("tool_end", "none", { ctx: currentCtx() });
      } else if (step.op === "final") {
        // End the held reply with final text. If steers wait, fx goes on with
        // them in a new request of the same turn, which this step ends too.
        for (let round = 1; ; round += 1) {
          if (round > 5) throw new Error("the turn kept going after 5 final replies");
          const requests = fixture.holds.length;
          const ctx = currentCtx();
          fixture.holds[holdIndex - 1]!.end("final");
          // A turn that ended answers its prompts before the next turn's
          // request; one that goes on sends a request and answers nothing.
          let seenRequestAt = 0;
          const outcome = await waitFor("the turn to end or go on", () => {
            if (answered(ctx)) return "ended";
            if (fixture.holds.length > requests) {
              seenRequestAt ||= Date.now();
              if (Date.now() - seenRequestAt > 500) return "continued";
            }
            return null;
          });
          observe("stream_end");
          if (outcome === "continued") {
            await waitForRequest(requests + 1);
            observe("reply_end", "none", { ctx: currentCtx() });
            continue;
          }
          observe("reply_end");
          observe("stop_input");
          const next = await startNext(ctx, requests);
          observe("finish", "none", next === undefined ? { answers: true } : { answers: true, ctx: next });
          break;
        }
      } else if (step.op === "cancel") {
        const ctx = currentCtx();
        const requests = fixture.holds.length;
        acp.notify("session/cancel", { sessionId });
        await waitFor("the stopped turn's answers", () => answered(ctx));
        let stopped = ctx;
        if (racing) {
          const { label, answersAtSend, requests: before } = racing;
          racing = null;
          observe("send", label, { answersAt: answersAtSend });
          // fx shows a steer where it joins a turn: before the stopped turn's answer when that
          // turn took it, or after it when the stop came first and the steer starts the next turn.
          const owner = ctx[0]!;
          const order = await waitFor(`the order of ${label} and the stop`, () => {
            const shown = steerShownAt(acp, label);
            return shown === -1 ? null : shown < answerAt(acp, owner) ? "taken" : "next";
          });
          if (order === "taken") {
            observe("reply_end", "none", takenCheck(label, before));
            stopped = [...ctx, label];
          }
        }
        const next = await startNext(stopped, requests);
        observe("cancel", "none", next === undefined ? { answers: true } : { answers: true, ctx: next });
      } else if (step.op === "withdraw") {
        const label = step.msg;
        acp.notify("$/cancel_request", { requestId: requestIds.get(label) });
        await waitFor(`${label} to be withdrawn`, () => answers[label] !== undefined);
        outstanding.delete(label);
        observe("withdraw", label, { answers: true });
      } else {
        const ctx = currentCtx();
        const closed = await acp.request("session/close", { sessionId });
        if (closed.error) throw new Error(`session/close failed: ${JSON.stringify(closed.error)}`);
        await waitFor("every prompt's answer", () => answered([...outstanding.keys()]));
        outstanding.clear();
        if (racing) {
          const { label, answersAtSend, requests: before } = racing;
          racing = null;
          observe("send", label, { answersAt: answersAtSend });
          // A steer the turn took before the close is answered with the turn; one still
          // waiting is answered -32800.
          if (answers[label]?.kind === "ok") {
            observe("reply_end", "none", takenCheck(label, before));
            finished.add(label);
          }
        }
        for (const label of ctx) finished.add(label);
        running = false;
        observe("close", "none", { answers: true });
      }
    }
  } catch (caught) {
    error = caught instanceof Error ? caught.message : String(caught);
  } finally {
    await fixture.dispose();
  }
  writeJson(join(dir, "observations.json"), observations);
  writeFileSync(join(dir, "acp.jsonl"), fixture.acpLog.map((entry) => JSON.stringify(entry)).join("\n") + "\n");
  writeJson(join(dir, "model-requests.json"), fixture.holds.map((hold) => ({ aborted: hold.aborted, body: hold.body.slice(0, 20_000) })));
  writeJson(join(dir, "processes.json"), fixture.processes);
  return { observations, processes: fixture.processes, error };
}

function boundsOf(plan: Plan, rules: boolean): Bounds {
  const msgs = [...new Set(["P", ...plan.steps.flatMap((step) => (step.op === "send" ? [step.msg] : []))])];
  return {
    rules,
    msgs,
    maxTools: plan.steps.filter((step) => step.op === "tool").length,
    maxCancels: plan.steps.filter((step) => step.op === "cancel").length,
    allowClose: plan.steps.some((step) => step.op === "close"),
  };
}

// ---------------------------------------------------------------- controls --

const ok = (stop: string, delivery: string): Answer => ({ kind: "ok", stop, delivery, code: 0 });
const err = (code: number): Answer => ({ kind: "err", stop: "", delivery: "", code });

/// t2 as fx's ACP path runs it today: the steer waiting at the reply's end joins
/// the turn's next request.
function syntheticTrace(): Observation[] {
  const step = (act: string, msg: string, answers: Record<string, Answer> | null, ctx: string[] | null): Observation => ({
    act, msg, checkAnswers: answers !== null, answers: answers ?? {}, checkCtx: ctx !== null, ctx: ctx ?? [],
  });
  return [
    step("send", "P", {}, ["P"]),
    step("send", "S1", {}, null),
    step("stream_end", "none", null, null),
    step("reply_end", "none", null, ["P", "S1"]),
    step("stream_end", "none", null, null),
    step("reply_end", "none", null, null),
    step("stop_input", "none", null, null),
    step("finish", "none", { P: ok("end_turn", NO_DELIVERY), S1: ok("end_turn", "absorbed") }, null),
  ];
}

/// Changes the latest checked answer, so the run stops matching the model.
function tamper(observations: Observation[]): Observation[] | null {
  const copy: Observation[] = structuredClone(observations);
  for (let index = copy.length - 1; index >= 0; index -= 1) {
    const current = copy[index]!;
    if (current.checkAnswers && Object.keys(current.answers).length > 0) {
      const label = Object.keys(current.answers)[0]!;
      const before = current.answers[label] ?? NO_ANSWER;
      current.answers[label] = before.kind === "err" ? ok("end_turn", "absorbed") : err(-32600);
      return copy;
    }
  }
  return null;
}

// ------------------------------------------------------------ planted bug --

/// fx with admission not counting as the reply: a steer that arrives after fx
/// sent the model request and before its first byte waits, as the sh.fx spec's
/// "Steers" rules forbid.
const MUTANT = {
  name: "admission-not-reply",
  file: "src/libfx/agent/runtime/orchestrator.zig",
  from: "runtime_assistant_stream.publishTurnPhase(self.stream, .thinking);",
  to: "_ = self.stream;",
};

/// The source a zig build of fx reads.
const BUILD_INPUTS = /^(build\.zig|build\.zig\.zon|src\/|benchmarks\/|tests\/fuzz\/)/;

/// Builds fx with MUTANT from a copy of this checkout's source in `dir`, and
/// returns the binary. The checkout itself stays unchanged.
function buildMutant(dir: string): string {
  const source = join(dir, "source");
  const files = git("ls-files", "--cached", "--others", "--exclude-standard").split("\n").filter((file) => BUILD_INPUTS.test(file));
  for (const file of files) {
    const from = join(worktree, file);
    if (!existsSync(from)) continue;
    mkdirSync(dirname(join(source, file)), { recursive: true });
    copyFileSync(from, join(source, file));
  }
  const target = join(source, MUTANT.file);
  const text = readFileSync(target, "utf8");
  if (text.split(MUTANT.from).length !== 2) throw new Error(`self-check: ${MUTANT.name} must patch exactly one line of ${MUTANT.file}`);
  writeFileSync(target, text.replace(MUTANT.from, MUTANT.to));
  const out = join(dir, "out");
  const built = Bun.spawnSync(["zig", "build", "-p", out], { cwd: source, stdout: "pipe", stderr: "pipe" });
  if (built.exitCode !== 0) throw new Error(`self-check: zig build of ${MUTANT.name} failed: ${new TextDecoder().decode(built.stderr).slice(-2000)}`);
  return join(out, "bin", "fx");
}

// -------------------------------------------------------------------- main --

function argValue(name: string): string | undefined {
  const index = process.argv.indexOf(name);
  return index === -1 ? undefined : process.argv[index + 1];
}

function git(...args: string[]): string {
  const result = Bun.spawnSync(["git", "-C", worktree, ...args], { stdout: "pipe", stderr: "pipe" });
  return new TextDecoder().decode(result.stdout).trim();
}

async function main() {
  if (!existsSync(binary)) throw new Error(`missing ${binary}; run zig build first or set FX_BIN`);
  const model = argValue("--model") ?? "rules";
  if (model !== "today" && model !== "rules") throw new Error(`--model must be today or rules, not ${model}`);
  const rules = model === "rules";
  const only = argValue("--only");
  const selfCheck = process.argv.includes("--self-check");
  if (selfCheck && !rules) throw new Error("--self-check checks the rules model; drop --model today");

  const reportDir = outDir(`acp-prompt-delivery-${model}`);
  const status = git("status", "--porcelain");
  const manifest = {
    model, worktree, binary, head: git("rev-parse", "HEAD"), dirty: status.length > 0,
    diff_sha256: status ? sha256Text(git("diff", "HEAD")) : null, fx_binary_sha256: sha256File(binary),
    toolchain: tlcToolchain(), bun: Bun.version, argv: process.argv.slice(1),
  };
  writeJson(join(reportDir, "manifest.json"), manifest);

  const plans = PLANS.filter((plan) => !only || new RegExp(only).test(plan.name));
  const results = [];
  for (const plan of plans) {
    const dir = join(reportDir, "traces", plan.name);
    const run = await runPlan(plan, dir);
    const processFailed = run.processes.some((proc) => proc.exit !== 0);
    const checked = run.error ? null : await validate(run.observations, dir, boundsOf(plan, rules));
    const verdict = run.error ? "RUN_ERROR" : processFailed ? "PROCESS_ERROR" : checked!.verdict;
    results.push({ name: plan.name, verdict, steps: run.observations.length, error: run.error, firstDivergence: checked?.firstDivergence ?? null, processes: run.processes.map((proc) => proc.exit) });
    const divergence = checked?.firstDivergence;
    const where = divergence ? ` first divergence at step ${divergence.step}: ${JSON.stringify({ act: divergence.observation?.act, msg: divergence.observation?.msg, answers: divergence.observation?.checkAnswers ? divergence.observation.answers : undefined, ctx: divergence.observation?.checkCtx ? divergence.observation.ctx : undefined, violates: divergence.violates })}` : "";
    console.log(`${plan.name}: ${verdict} (${run.observations.length} steps)${run.error ? ` ${run.error}` : where}`);
  }

  // Controls show the checker separates runs the model allows from runs it doesn't.
  const controls = [];
  if (!rules) {
    const synthetic = syntheticTrace();
    const bounds: Bounds = { rules: false, msgs: ["P", "S1"], maxTools: 0, maxCancels: 0, allowClose: false };
    controls.push({ name: "synthetic-conforming", expect: "ACCEPTED", got: (await validate(synthetic, join(reportDir, "controls", "synthetic-conforming"), bounds)).verdict });
    controls.push({ name: "synthetic-tampered", expect: "REJECTED", got: (await validate(tamper(synthetic)!, join(reportDir, "controls", "synthetic-tampered"), bounds)).verdict });
  }
  controls.push({ name: "empty-trace", expect: "TOOL_ERROR", got: (await validate([], join(reportDir, "controls", "empty-trace"), { rules, msgs: ["P"], maxTools: 0, maxCancels: 0, allowClose: false })).verdict });
  const firstAccepted = results.find((result) => result.verdict === "ACCEPTED");
  if (firstAccepted) {
    const plan = PLANS.find((candidate) => candidate.name === firstAccepted.name)!;
    const observed = (await Bun.file(join(reportDir, "traces", firstAccepted.name, "observations.json")).json()) as Observation[];
    const tampered = tamper(observed);
    if (tampered) controls.push({ name: `tampered-${firstAccepted.name}`, expect: "REJECTED", got: (await validate(tampered, join(reportDir, "controls", `tampered-${firstAccepted.name}`), boundsOf(plan, rules))).verdict });
  }
  if (selfCheck) {
    const plan = PLANS.find((candidate) => candidate.name === MUTANT_PLAN)!;
    const dir = join(reportDir, "self-check", MUTANT.name);
    const run = await runPlan(plan, join(dir, "trace"), buildMutant(dir));
    const checked = run.error ? null : await validate(run.observations, join(dir, "trace"), boundsOf(plan, rules));
    const divergence = checked?.firstDivergence;
    const got = run.error ? `RUN_ERROR ${run.error}` : `${checked!.verdict}${divergence ? ` at step ${divergence.step} (${divergence.observation?.act} ${divergence.observation?.msg}), violates ${divergence.violates}` : ""}`;
    controls.push({ name: `mutant-${MUTANT.name}-on-${plan.name}`, expect: "REJECTED, violates NoSteerWaitsOnReply", got: divergence?.violates === "NoSteerWaitsOnReply" ? "REJECTED, violates NoSteerWaitsOnReply" : got });
    console.log(`self-check: ${MUTANT.name} on ${plan.name}: ${got}`);
  }
  for (const control of controls) console.log(`control ${control.name}: ${control.got} (expected ${control.expect})`);

  const counts = results.reduce<Record<string, number>>((acc, result) => ({ ...acc, [result.verdict]: (acc[result.verdict] ?? 0) + 1 }), {});
  const controlsPassed = controls.every((control) => control.got === control.expect);
  writeJson(join(reportDir, "summary.json"), { manifest, counts, controlsPassed, controls, results });
  console.log(`verdicts: ${JSON.stringify(counts)}; controls ${controlsPassed ? "passed" : "FAILED"}`);
  console.log(`report: ${reportDir}`);
  process.exit(controlsPassed && results.every((result) => result.verdict === "ACCEPTED") ? 0 : 1);
}

await main();
