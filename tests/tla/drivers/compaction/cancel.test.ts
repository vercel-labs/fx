// Runs fx along tests/tla/compaction/CompactionCancel.tla: a turn whose first
// request compacts while the person cancels it or fx crashes.
//
// TLC simulates behaviors of compaction-cancel.cfg. Each one runs on the built
// fx: a saved turn with a tool call and a long reply, then `fx ask --resume`
// at FX_AUTO_COMPACT_PERCENT=10, so its first request compacts. The fake
// gateway answers the first notes so that they leave the turn out when the
// behavior asks a follow-up, and holds the request where the behavior cancels
// (SIGINT) or crashes (SIGKILL). A cancel or crash at a step fx passes without
// waiting on the network, such as the commit, cannot be forced, and that
// behavior is skipped with its reason.
//
// Spec to binary: the session log must end as the behavior's last state says:
// whether it holds the prompt and the summary, and how it ends the turn.
// Binary to spec: TLC checks that the model reaches the end state fx left.
//
//   FX_TLA_TRACES  behaviors to simulate (default 300)
//   FX_TLA_SEED    TLC's seed (default 1)
import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { TLA_ROOT, runTlc, tlcToolchain } from "../lib/tlc";
import { artifacts, binary, targetHelpers, testEnvironment } from "../lib/context";
import { parseBehavior, type State } from "./behavior";

const helpers = await targetHelpers();
const SPECS = join(TLA_ROOT, "compaction");
const PROMPT = "CANCEL_DRIVER_PROMPT continue";
const LONG_REPLY = "alpha beta gamma ".repeat(14_000);
const MODELS = { models: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_192 }] };

type Waits = "notes" | "followup" | "sent";
type Plan = { followUp: boolean; stop: { at: Waits; signal: "SIGINT" | "SIGKILL" } | null; end: End };
type End = { logPrompt: boolean; logSummary: boolean; ending: string };

/// What fx must do for one behavior, or why it cannot be forced.
function plan(states: State[]): Plan | { skip: string } {
  const last = states.at(-1)!;
  if (last.phase !== "ended" && last.phase !== "crashed") return { skip: `stops at ${last.phase}` };
  const followUp = states.some((state) => state.phase === "followup");
  // fx ends a cancelled turn at once, so a crash between the cancel and that
  // end cannot be timed from outside.
  if (last.phase === "crashed" && last.cancelled) return { skip: "a crash after the cancel, before fx ends the turn" };
  let stop: Plan["stop"] = null;
  for (let index = 1; index < states.length; index += 1) {
    const before = states[index - 1]!;
    const after = states[index]!;
    const signal = after.phase === "crashed" ? "SIGKILL" : !before.cancelled && after.cancelled ? "SIGINT" : null;
    if (!signal) continue;
    const at = before.phase as string;
    if (at !== "notes" && at !== "followup" && at !== "sent") return { skip: `${signal} at ${at}, where fx waits on nothing` };
    // A cancel as the notes end: the reply and the signal cannot be timed
    // against each other from outside; text_completion.zig's tests cover it.
    if (signal === "SIGINT" && at === "notes" && states.slice(index).some((state) => state.notes === "whole")) {
      return { skip: "a cancel exactly as the notes end" };
    }
    stop = { at, signal };
    break;
  }
  return { followUp, stop, end: { logPrompt: last.logPrompt as boolean, logSummary: last.logSummary as boolean, ending: last.ending as string } };
}

function simulate(dir: string, traces: number, seed: number): string[] {
  const { java, jar } = tlcToolchain();
  const run = Bun.spawnSync([
    java, "-XX:+UseParallelGC", `-Djava.io.tmpdir=${dir}`, "-cp", jar, "tlc2.TLC",
    "-config", join(SPECS, "compaction-cancel.cfg"), "-metadir", join(dir, ".tlc-states"), "-deadlock",
    "-simulate", `file=${join(dir, "t")},num=${traces}`, "-depth", "20", "-seed", String(seed),
    join(SPECS, "CompactionCancel.tla"),
  ], { cwd: dir, stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) throw new Error(`TLC simulation failed (${run.exitCode}):\n${run.stdout.toString()}\n${run.stderr.toString()}`);
  return readdirSync(dir).filter((name) => name.startsWith("t_")).sort().map((name) => join(dir, name));
}

const isNotes = (body: string) => body.includes("Write the compaction notes");
const isFollowUp = (body: string) => body.includes("left some out");
const answer = (text: string) => helpers.fakeGatewaySse([
  { type: "text-delta", id: "answer_1", delta: text },
  { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
]);
const readNote = (id: string) => helpers.fakeGatewaySse([
  { type: "tool-call", toolCallId: id, toolName: "read_file", input: { path: "note.txt" } },
  { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
]);
const held = () => new Promise<Response>(() => {});

async function until(check: () => boolean, ms: number): Promise<boolean> {
  const end = Date.now() + ms;
  while (!check()) {
    if (Date.now() > end) return false;
    await Bun.sleep(20);
  }
  return true;
}

/// The model's view of what the session log holds for the driven turn.
function observe(home: string, id: string): End {
  const lines = readFileSync(join(home, ".fx", "sessions", "v2", id, "log.jsonl"), "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
  const promptAt = lines.findIndex((line) => line.kind === "item" && JSON.stringify(line).includes(PROMPT));
  const after = promptAt < 0 ? [] : lines.slice(promptAt);
  const end = after.find((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted");
  let ending = "open";
  if (end?.kind === "turn_committed") ending = "done";
  if (end?.kind === "turn_interrupted") ending = JSON.stringify(end).includes("fail") ? "failed" : "interrupted";
  return { logPrompt: promptAt >= 0, logSummary: lines.some((line) => line.kind === "compacted"), ending };
}

async function drive(file: string, out: string): Promise<{ status: "pass" | "fail" | "skip"; reasons: string[] }> {
  const steps = plan(parseBehavior(readFileSync(file, "utf8")));
  if ("skip" in steps) return { status: "skip", reasons: [steps.skip] };
  const root = mkdtempSync(join(out, "run-"));
  const home = join(root, "home");
  const workspace = join(home, "workspace");
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "note.txt"), "a short note\n");
  let phase: "seed" | "turn" = "seed";
  let seedSteps = 0;
  const seen = { notes: 0, followup: 0, sent: 0 };
  const gateway = helpers.startDynamicFakeGateway((body: string) => {
    if (phase === "seed") {
      seedSteps += 1;
      return seedSteps === 1 ? readNote("seed_read") : answer(LONG_REPLY);
    }
    const kind: Waits = isFollowUp(body) ? "followup" : isNotes(body) ? "notes" : "sent";
    seen[kind] += 1;
    if (steps.stop?.at === kind) return held();
    if (kind === "notes") return answer(steps.followUp ? "Facts:\nF1 (T1): the note was read" : "Turn 1\nIn between: Read the note.\nT1: read the note\n");
    if (kind === "followup") return answer("Turn 1\nIn between: Read the note.");
    return answer("CANCEL_DRIVER_REPLY");
  }, MODELS);
  const ask = (percent: number, args: string[], prompt: string) => Bun.spawn([binary, "ask", "--json", "--auto", ...args, prompt], {
    cwd: workspace,
    env: testEnvironment({
      HOME: home,
      AI_GATEWAY_API_KEY: "cancel-driver-key",
      FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
      FX_AUTO_COMPACT_PERCENT: String(percent),
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    }),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const reasons: string[] = [];
  try {
    const seed = ask(80, [], "Read note.txt, then write the long reply.");
    const seedOut = await new Response(seed.stdout).text();
    if ((await seed.exited) !== 0) return { status: "fail", reasons: [`seed run failed: ${await new Response(seed.stderr).text()}`] };
    const id = (JSON.parse(seedOut) as { session_id: string }).session_id;
    phase = "turn";
    const turn = ask(10, ["--resume", id], PROMPT);
    if (steps.stop) {
      const at = steps.stop.at;
      if (!(await until(() => seen[at] > 0, 20_000))) reasons.push(`fx never sent the ${at} request`);
      // fx reads the held request's stream by now.
      await Bun.sleep(200);
      turn.kill(steps.stop.signal);
    }
    await turn.exited;
    if (seen.followup > 0 !== steps.followUp && steps.stop?.at !== "notes") reasons.push(`follow-ups: ${seen.followup}, the behavior asks ${steps.followUp ? "one" : "none"}`);
    const observed = observe(home, id);
    writeFileSync(join(root, "observed.json"), JSON.stringify({ plan: steps, observed, seen }, null, 1));
    if (JSON.stringify(observed) !== JSON.stringify(steps.end)) reasons.push(`log ${JSON.stringify(observed)}, the model ends ${JSON.stringify(steps.end)}`);
    // Binary to spec: the model must reach the end state fx left.
    const dir = join(root, "tlc");
    mkdirSync(dir, { recursive: true });
    const tla = (value: boolean) => (value ? "TRUE" : "FALSE");
    writeFileSync(join(dir, "CompactionCancelObserved.tla"), `---- MODULE CompactionCancelObserved ----\nEXTENDS CompactionCancel\nUnseen == ~(phase \\in {"ended", "crashed"} /\\ logPrompt = ${tla(observed.logPrompt)} /\\ logSummary = ${tla(observed.logSummary)} /\\ ending = "${observed.ending}")\n====\n`);
    writeFileSync(join(dir, "observed.cfg"), "SPECIFICATION Spec\nCONSTANTS\n  SavesAtStart = TRUE\n  KeepsFinished = TRUE\n  CancelsEndInterrupted = TRUE\nINVARIANTS\n  Unseen\n");
    const run = await runTlc(dir, "CompactionCancelObserved", "observed.cfg", ["CompactionCancel.tla"], SPECS, ["-deadlock"]);
    if (run.violated !== "Unseen") reasons.push(`TLC: the model never ends as fx did (see ${join(dir, "tlc.log")})`);
  } finally {
    gateway.stop();
  }
  if (reasons.length === 0) rmSync(root, { recursive: true, force: true });
  return { status: reasons.length === 0 ? "pass" : "fail", reasons: reasons.length === 0 ? [] : [...reasons, `evidence: ${root}`] };
}

describe("compaction cancel along CompactionCancel.tla", () => {
  test("every behavior fx can be forced into ends as the model says", async () => {
    const out = artifacts;
    const traces = join(out, "traces");
    mkdirSync(traces, { recursive: true });
    const seed = Number(process.env.FX_TLA_SEED ?? "1");
    const files = simulate(traces, Number(process.env.FX_TLA_TRACES ?? "300"), seed);
    const results: Array<{ trace: string; status: string; reasons: string[] }> = [];
    const driven = new Set<string>();
    for (const file of files) {
      const steps = plan(parseBehavior(readFileSync(file, "utf8")));
      // Behaviors that drive fx the same way run once.
      const key = JSON.stringify(steps);
      if (driven.has(key)) continue;
      driven.add(key);
      const result = await drive(file, out);
      results.push({ trace: file, ...result });
      console.log(`${result.status.padEnd(5)} ${file.split("/").pop()}  ${result.reasons.join(" | ")}`);
    }
    writeFileSync(join(out, "results.json"), JSON.stringify({ seed, results }, null, 1));
    const failed = results.filter((result) => result.status === "fail");
    expect(failed.map((result) => `${result.trace.split("/").pop()}: ${result.reasons.join("; ")}`)).toEqual([]);
    expect(results.filter((result) => result.status === "pass").length).toBeGreaterThanOrEqual(5);
  }, 1_800_000);
});
