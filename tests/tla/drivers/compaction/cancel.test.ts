// Runs fx along tests/tla/compaction/CompactionCancel.tla: a turn whose first
// request compacts while the person cancels it or fx crashes.
//
// TLC simulates behaviors of compaction-cancel.cfg. Each one runs on the built
// fx, on the provider the behavior names: the Gateway, whose build sees a
// cancel, or a custom chat-completions connection, whose build does not. A
// saved turn with a tool call and a long reply comes first, then `fx ask
// --resume`. A behavior with no retry status runs at FX_AUTO_COMPACT_PERCENT=10,
// so its first request compacts; one whose request shows a retry first gets a
// 503 and then a refusal for its size, so the compaction follows them. The
// fake provider answers the first notes so that they leave the turn out when
// the behavior asks a follow-up, and holds the request where the behavior
// cancels (SIGINT) or crashes (SIGKILL). A cancel or crash at a step fx passes
// without waiting on the network, such as the commit, cannot be forced, and
// that behavior is skipped with its reason.
//
// Spec to binary: the session log must end as the behavior's last state says:
// whether it holds the prompt and the summary, how it ends the turn, whether a
// turn request went out after the summary, and how the request's retry status
// ended. Binary to spec: TLC checks that the model reaches the end state fx
// left.
//
//   FX_TLA_TRACES  behaviors to simulate (default 2000)
//   FX_TLA_SEED    TLC's seed (default 1)
import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { TLA_ROOT, runTlc, tlcToolchain } from "../lib/tlc";
import { artifacts, binary, targetHelpers, targetModule, testEnvironment } from "../lib/context";
import { parseBehavior, type State } from "./behavior";

const helpers = await targetHelpers();
const chat = await targetModule("fixtures/chat-completions.ts");
const { parseCompleteJsonlLines, parseEndedJsonlLines } = await targetModule("saved-sessions.ts");
const SPECS = join(TLA_ROOT, "compaction");
const PROMPT = "CANCEL_DRIVER_PROMPT continue";
const LONG_REPLY = "alpha beta gamma ".repeat(14_000);
const MODELS = { models: [{ id: helpers.FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"], context_window: 200_000, max_tokens: 8_192 }] };

type Waits = "notes" | "followup" | "sent";
type Provider = "gateway" | "other";
type Recovery = "none" | "shown" | "failed" | "recovered";
type Plan = { provider: Provider; retried: boolean; followUp: boolean; stop: { at: Waits; signal: "SIGINT" | "SIGKILL" } | null; end: End };
type End = { logPrompt: boolean; logSummary: boolean; ending: string; sent: boolean; recovery: Recovery };

/// The status the log keeps for the model's `recovery`. A cancel saves no
/// status of its own: the module clears the one shown, so the log's last is
/// still the one it showed.
function savedRecovery(recovery: string): Recovery {
  return recovery === "cancelled" ? "shown" : (recovery as Recovery);
}

/// What fx must do for one behavior, or why it cannot be forced.
function plan(states: State[]): Plan | { skip: string } {
  const first = states[0]!;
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
  return {
    provider: first.provider as Provider,
    retried: first.recovery === "shown",
    followUp,
    stop,
    end: {
      logPrompt: last.logPrompt as boolean,
      logSummary: last.logSummary as boolean,
      ending: last.ending as string,
      sent: states.some((state) => state.phase === "sent"),
      recovery: savedRecovery(last.recovery as string),
    },
  };
}

/// Simulates into a folder of its own, so it reads only the behaviors this
/// run wrote, whatever else shares `artifacts`.
function simulate(out: string, traces: number, seed: number): string[] {
  const dir = mkdtempSync(join(out, "traces-"));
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
const held = () => new Promise<Response>(() => {});
const unavailable = () => new Response(JSON.stringify({ error: { message: "upstream unavailable" } }), { status: 503, headers: { "content-type": "application/json", "retry-after": "0" } });
const tooLarge = () => new Response(JSON.stringify({ error: { code: "context_length_exceeded", message: "maximum context length exceeded" } }), { status: 400, headers: { "content-type": "application/json" } });

/// One provider's replies, in its own wire format.
type Replies = { answer: (text: string) => Response; readNote: () => Response };
const gatewayReplies: Replies = {
  answer: (text) => helpers.fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    { type: "finish", finishReason: { unified: "stop", raw: "stop" } },
  ]),
  readNote: () => helpers.fakeGatewaySse([
    { type: "tool-call", toolCallId: "seed_read", toolName: "read_file", input: { path: "note.txt" } },
    { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
  ]),
};
const otherReplies: Replies = {
  // No usage, as the Gateway's replies here carry none: a count would
  // calibrate the resumed turn's estimate and move where it compacts.
  answer: (text) => {
    const chunks = [
      { id: "chat-local", model: "local-model", choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
      { id: "chat-local", model: "local-model", choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    ];
    return new Response(chunks.map((value) => `data: ${JSON.stringify(value)}\n\n`).join("") + "data: [DONE]\n\n", { headers: { "content-type": "text/event-stream" } });
  },
  readNote: () => chat.toolCompletion("local-model", "read_file", { path: "note.txt" }, "seed_read"),
};

async function until(check: () => boolean, ms: number): Promise<boolean> {
  const end = Date.now() + ms;
  while (!check()) {
    if (Date.now() > end) return false;
    await Bun.sleep(20);
  }
  return true;
}

/// The model's view of what the session log holds for the driven turn.
/// `reached`: a turn request reached the provider after the notes. A request
/// that a transport ends before it connects reaches nothing, but the log
/// still records the turn's call, so a turn call past the `before` requests
/// the turn sent before its compaction counts as sent too.
function observe(home: string, id: string, reached: boolean, before: number, copy: string, killed: boolean): End {
  const text = readFileSync(join(home, ".fx", "sessions", "v2", id, "log.jsonl"), "utf8");
  writeFileSync(copy, text);
  const lines: any[] = (killed ? parseCompleteJsonlLines : parseEndedJsonlLines)(text);
  const promptAt = lines.findIndex((line) => line.kind === "item" && JSON.stringify(line).includes(PROMPT));
  const after = promptAt < 0 ? [] : lines.slice(promptAt);
  const turnCalls = after.filter((line) => line.kind === "item" && line.type === "model_call" && line.data?.purpose === "turn").length;
  const sent = reached || turnCalls > before;
  const end = after.find((line) => line.kind === "turn_committed" || line.kind === "turn_interrupted");
  let ending = "open";
  if (end?.kind === "turn_committed") ending = "done";
  if (end?.kind === "turn_interrupted") ending = JSON.stringify(end).includes("fail") ? "failed" : "interrupted";
  const statuses = after.filter((line) => line.kind === "item" && line.type === "model_recovery").map((line) => line.data?.state as string);
  const recovery: Recovery = statuses.includes("failed") ? "failed" : statuses.includes("recovered") ? "recovered" : statuses.length > 0 ? "shown" : "none";
  return { logPrompt: promptAt >= 0, logSummary: lines.some((line) => line.kind === "compacted"), ending, sent, recovery };
}

/// A fake provider for one behavior: the Gateway, or a custom connection.
/// `reply` answers each request from its body.
function startProvider(provider: Provider, root: string, reply: (body: string) => Response | Promise<Response>) {
  if (provider === "gateway") {
    const home = join(root, "home");
    const gateway = helpers.startDynamicFakeGateway(reply, MODELS);
    return {
      home,
      env: {
        HOME: home,
        AI_GATEWAY_API_KEY: "cancel-driver-key",
        FX_MODEL: helpers.FAKE_GATEWAY_MODEL,
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      } as Record<string, string>,
      close: () => gateway.stop(),
    };
  }
  const fixture = chat.createConfiguredProviderFixture((body: unknown) => reply(JSON.stringify(body)));
  fixture.settings.providers.local.model_metadata["local-model"].context_window = 200_000;
  fixture.save();
  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(fixture.env)) if (typeof value === "string") env[key] = value;
  return { home: fixture.home as string, env, close: () => fixture.close() };
}

async function drive(file: string, out: string): Promise<{ status: "pass" | "fail" | "skip"; reasons: string[] }> {
  const steps = plan(parseBehavior(readFileSync(file, "utf8")));
  if ("skip" in steps) return { status: "skip", reasons: [steps.skip] };
  const root = mkdtempSync(join(out, "run-"));
  const replies = steps.provider === "gateway" ? gatewayReplies : otherReplies;
  let phase: "seed" | "turn" = "seed";
  let seedSteps = 0;
  // Requests of the turn's own before its compaction: a 503, then a
  // refusal for the request's size.
  let turnRequests = 0;
  let compacting = false;
  const seen = { notes: 0, followup: 0, sent: 0 };
  const route = startProvider(steps.provider, root, (body: string) => {
    if (phase === "seed") {
      seedSteps += 1;
      return seedSteps === 1 ? replies.readNote() : replies.answer(LONG_REPLY);
    }
    if (!isFollowUp(body) && !isNotes(body) && !compacting) {
      turnRequests += 1;
      if (steps.retried && turnRequests === 1) return unavailable();
      if (steps.retried && turnRequests === 2) return tooLarge();
    }
    const kind: Waits = isFollowUp(body) ? "followup" : isNotes(body) ? "notes" : "sent";
    if (kind === "notes") compacting = true;
    seen[kind] += 1;
    if (steps.stop?.at === kind) return held();
    if (kind === "notes") return replies.answer(steps.followUp ? "Facts:\nF1 (T1): the note was read" : "Turn 1\nIn between: Read the note.\nT1: read the note\n");
    if (kind === "followup") return replies.answer("Turn 1\nIn between: Read the note.");
    return replies.answer("CANCEL_DRIVER_REPLY");
  });
  const workspace = join(route.home, "workspace");
  mkdirSync(workspace, { recursive: true });
  writeFileSync(join(workspace, "note.txt"), "a short note\n");
  const ask = (percent: number, args: string[], prompt: string) => Bun.spawn([binary, "ask", "--json", "--auto", ...args, prompt], {
    cwd: workspace,
    env: testEnvironment({ ...route.env, FX_AUTO_COMPACT_PERCENT: String(percent) }),
    stdin: "ignore",
    stdout: "pipe",
    stderr: "pipe",
  });
  const reasons: string[] = [];
  try {
    const seed = ask(80, [], "Read note.txt, then write the long reply.");
    const seedOut = await new Response(seed.stdout).text();
    if ((await seed.exited) !== 0) return { status: "fail", reasons: [`seed run failed: ${await new Response(seed.stderr).text()}`, `evidence: ${root}`] };
    const id = (JSON.parse(seedOut) as { session_id: string }).session_id;
    phase = "turn";
    const turn = ask(steps.retried ? 80 : 10, ["--resume", id], PROMPT);
    if (steps.stop) {
      const at = steps.stop.at;
      // The server holds the whole request it received, so fx waits for its
      // reply, and the stop comes during that wait.
      if (!(await until(() => seen[at] > 0, 20_000))) reasons.push(`fx never sent the ${at} request`);
      turn.kill(steps.stop.signal);
    }
    await turn.exited;
    if (seen.followup > 0 !== steps.followUp && steps.stop?.at !== "notes") reasons.push(`follow-ups: ${seen.followup}, the behavior asks ${steps.followUp ? "one" : "none"}`);
    const observed = observe(route.home, id, seen.sent > 0, turnRequests, join(root, "log.jsonl"), steps.stop?.signal === "SIGKILL");
    writeFileSync(join(root, "observed.json"), JSON.stringify({ plan: steps, observed, seen, turnRequests }, null, 1));
    if (JSON.stringify(observed) !== JSON.stringify(steps.end)) reasons.push(`log ${JSON.stringify(observed)}, the model ends ${JSON.stringify(steps.end)}`);
    // Binary to spec: the model must reach the end state fx left.
    const dir = join(root, "tlc");
    mkdirSync(dir, { recursive: true });
    const tla = (value: boolean) => (value ? "TRUE" : "FALSE");
    const recoveries = observed.recovery === "shown" ? `{"shown", "cancelled"}` : `{"${observed.recovery}"}`;
    writeFileSync(join(dir, "CompactionCancelObserved.tla"), `---- MODULE CompactionCancelObserved ----\nEXTENDS CompactionCancel\nUnseen == ~(phase \\in {"ended", "crashed"} /\\ logPrompt = ${tla(observed.logPrompt)} /\\ logSummary = ${tla(observed.logSummary)} /\\ ending = "${observed.ending}" /\\ provider = "${steps.provider}" /\\ recovery \\in ${recoveries})\n====\n`);
    writeFileSync(join(dir, "observed.cfg"), "SPECIFICATION Spec\nCONSTANTS\n  SavesAtStart = TRUE\n  KeepsFinished = TRUE\n  ChecksEachAttempt = TRUE\n  SaveFaults = FALSE\n  FaultHandling = \"uncertain\"\nINVARIANTS\n  Unseen\n");
    const run = await runTlc(dir, "CompactionCancelObserved", "observed.cfg", ["CompactionCancel.tla"], SPECS, ["-deadlock"]);
    if (run.violated !== "Unseen") reasons.push(`TLC: the model never ends as fx did (see ${join(dir, "tlc.log")})`);
  } finally {
    route.close();
  }
  if (reasons.length === 0) rmSync(root, { recursive: true, force: true });
  return { status: reasons.length === 0 ? "pass" : "fail", reasons: reasons.length === 0 ? [] : [...reasons, `evidence: ${root}`] };
}

describe("compaction cancel along CompactionCancel.tla", () => {
  test("every behavior fx can be forced into ends as the model says", async () => {
    const out = artifacts;
    const seed = Number(process.env.FX_TLA_SEED ?? "1");
    const files = simulate(out, Number(process.env.FX_TLA_TRACES ?? "2000"), seed);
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
      const shape = "skip" in steps ? "" : `${steps.provider}${steps.retried ? " retried" : ""} ${steps.stop ? `${steps.stop.signal}@${steps.stop.at}` : "no stop"}${steps.followUp ? " follow-up" : ""}`;
      console.log(`${result.status.padEnd(5)} ${file.split("/").pop()}  ${shape}  ${result.reasons.join(" | ")}`);
    }
    writeFileSync(join(out, "results.json"), JSON.stringify({ seed, results }, null, 1));
    const failed = results.filter((result) => result.status === "fail");
    expect(failed.map((result) => `${result.trace.split("/").pop()}: ${result.reasons.join("; ")}`)).toEqual([]);
    // Each provider runs behaviors, with and without a retry first.
    const passed = results.filter((result) => result.status === "pass").map((result) => plan(parseBehavior(readFileSync(result.trace, "utf8"))) as Plan);
    for (const provider of ["gateway", "other"] as const) {
      for (const retried of [false, true]) {
        expect(passed.some((one) => one.provider === provider && one.retried === retried), `${provider} retried=${retried}`).toBe(true);
      }
    }
    // The two cancels in the follow-up the summary survives: on a build that
    // does not look at the cancel, and on a request that showed a retry.
    const cancelledInFollowUp = (one: Plan) => one.stop?.at === "followup" && one.stop.signal === "SIGINT";
    expect(passed.some((one) => one.provider === "other" && cancelledInFollowUp(one))).toBe(true);
    expect(passed.some((one) => one.provider === "gateway" && one.retried && cancelledInFollowUp(one))).toBe(true);
  }, 1_800_000);
});
