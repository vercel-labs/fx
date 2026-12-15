// Walks fx's healing of a refused compaction block along
// tests/tla/compaction/RefusedBlock.tla.
//
// TLC simulates behaviors of RDriveSpec (refused-block-drive.cfg), and each
// one that holds a refusal runs on the built fx against
// tests/e2e/provider-compaction-gateway.ts, one `fx ask --resume last` per
// turn with the turn's model (m1 is anthropic/claude-fable-5.2, m2
// openai/gpt-6.1-sol). A compaction that keeps turns gets the provider's
// block; BlockGoesBad makes the gateway refuse every later request that
// carries that block; Crash holds the summary fx writes to heal a refusal and
// kills fx, and that turn ends.
//
// Spec to binary: fx sends exactly the requests the model sends, in order,
// each with the model's items and refused where the model's is; a turn the
// model fails exits 1, and every other turn exits 0. fx before the healing
// fails the turn at the first refusal, so this driver fails on it.
//
//   FX_TLA_TRACES  behaviors to simulate (default 300; about 1 in 15 holds a refusal)
//   FX_TLA_DEPTH   steps per behavior (default 40)
//   FX_TLA_SEED    TLC's seed (default 1)
//   FX_TLA_FILES   comma-separated behavior files to replay instead
import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, readdirSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { TLA_ROOT, tlcToolchain } from "../lib/tlc";
import { artifacts, binary, targetModule, testEnvironment } from "../lib/context";
import { parseBehavior, type State, type Value } from "./behavior";
import { BIG, MODELS, abstract, shape, wire, type Item, type Rec } from "./requests";

const provider = await targetModule("provider-compaction-gateway.ts");
const SPECS = join(TLA_ROOT, "compaction");

type Request = { refused: boolean; step: number; owner: string; final: boolean; big: boolean; expected: Item[] };
type Turn = { turn: number; model: string; low: boolean; crash: boolean; fails: boolean; badBefore: number[] };
type Plan = { requests: Request[]; turns: Turn[]; blocks: number[]; first: string };

function plan(states: State[]): Plan | { skip: string } {
  const requests: Request[] = [];
  const turns: Turn[] = [];
  const blocks: number[] = [];
  const big = new Set<number>();
  const keptSteps: number[][] = [];
  let goneBad: number[] = [];
  let refusals = 0;
  for (let i = 1; i < states.length; i += 1) {
    const before = states[i - 1]!;
    const after = states[i]!;
    switch (after.last) {
      case "NewTurn":
        turns.push({ turn: after.open as number, model: after.model as string, low: false, crash: false, fails: false, badBefore: goneBad });
        goneBad = [];
        break;
      case "AddStep":
      case "Refused":
        if (after.last === "Refused") refusals += 1;
        requests.push({
          refused: after.last === "Refused", step: before.nextStep as number, owner: before.model as string, final: false, big: false,
          expected: wire(before.ctx as Value[], before.model as string),
        });
        break;
      case "EndTurn":
        requests.filter((one) => !one.refused).at(-1)!.final = true;
        break;
      case "FailTurn":
        turns.at(-1)!.fails = true;
        break;
      case "Crash":
        turns.at(-1)!.crash = true;
        break;
      case "BlockGoesBad":
        goneBad.push(...(after.bad as number[]).filter((n) => !(before.bad as number[]).includes(n)));
        break;
      case "KeepCompaction": {
        const pending = after.pending as Record<string, Value>;
        const older = pending.older as Rec[];
        turns.at(-1)!.low = true;
        const last = older.at(-1);
        if (!last || last.k !== "step") return { skip: "the cut follows no step" };
        big.add(last.n);
        keptSteps.push((pending.kept as Rec[]).filter((kept) => kept.k === "step").map((kept) => kept.n));
        break;
      }
      case "Commit":
        if ((before.pending as Record<string, Value>).state === "block") blocks.push((after.ctx as Rec[])[0]!.n);
        break;
    }
  }
  const end = states.at(-1)!;
  if ((end.pending as Record<string, Value>).state !== "none") return { skip: "ends inside a compaction" };
  if (end.refusal !== "none") return { skip: "ends inside a refusal" };
  if (refusals === 0) return { skip: "no refusal" };
  // fx can't stop inside a turn: an open turn gets its final reply.
  if ((end.open as number) !== 0) {
    requests.push({ refused: false, step: end.nextStep as number, owner: end.model as string, final: true, big: false, expected: wire(end.ctx as Value[], end.model as string) });
  }
  if (keptSteps.some((steps) => steps.some((one) => big.has(one)))) return { skip: "a large step would be kept" };
  for (const request of requests) request.big = !request.refused && big.has(request.step);
  // A turn that compacts at 10 % would compact early with a large step saved.
  let at = 0;
  for (let i = 1; i < states.length; i += 1) {
    const after = states[i]!;
    if (after.last !== "AddStep" && after.last !== "Refused") continue;
    const request = requests[at++]!;
    const before = states[i - 1]!;
    const turn = turns.find((one) => one.turn === before.open)!;
    if (!turn.low) continue;
    const saved = (before.ctx as Rec[]).filter((one) => (one.k === "step" || one.k === "text") && big.has(one.n));
    if (saved.length > 0) return { skip: `request for step ${request.step} would go with a large step still saved` };
  }
  return { requests, turns, blocks, first: states[0]!.model as string };
}

function simulate(out: string, traces: number, depth: number, seed: number): string[] {
  const dir = mkdtempSync(join(out, "refused-traces-"));
  const { java, jar } = tlcToolchain();
  const run = Bun.spawnSync([
    java, "-XX:+UseParallelGC", `-Djava.io.tmpdir=${dir}`, "-cp", jar, "tlc2.TLC",
    "-config", join(SPECS, "refused-block-drive.cfg"), "-metadir", join(dir, ".tlc-states"), "-deadlock",
    "-simulate", `file=${join(dir, "t")},num=${traces}`, "-depth", String(depth), "-seed", String(seed),
    join(SPECS, "RefusedBlock.tla"),
  ], { cwd: dir, stdout: "pipe", stderr: "pipe" });
  if (run.exitCode !== 0) throw new Error(`TLC simulation failed (${run.exitCode}):\n${run.stdout.toString()}\n${run.stderr.toString()}`);
  return readdirSync(dir).filter((name) => name.startsWith("t_")).sort().map((name) => join(dir, name));
}

async function replay(file: string, out: string): Promise<{ status: "pass" | "fail" | "skipped"; reasons: string[] }> {
  const planned = plan(parseBehavior(readFileSync(file, "utf8")));
  if ("skip" in planned) return { status: "skipped", reasons: [planned.skip] };
  const root = mkdtempSync(join(out, "refused-run-"));
  const home = join(root, "home"), cwd = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(cwd, { mode: 0o700 });
  writeFileSync(join(home, ".fx/settings.json"), JSON.stringify({ model: MODELS[planned.first], auto_upgrade: false }), { mode: 0o600 });

  const reasons: string[] = [];
  const steps = planned.requests.filter((one) => !one.refused);
  const stepOf = new Map<number, number>();
  const ownerOf = new Map<number, string>(planned.requests.map((one) => [one.step, one.owner]));
  const bad = new Set<string>();
  let stepAt = 0;
  let turn: Turn | null = null;
  let child: ReturnType<typeof Bun.spawn> | null = null;
  let held = false;
  const { gateway, edits, observed } = provider.startProviderGateway({
    models: Object.values(MODELS).map((id) => ({ id, type: "language", tags: ["tool-use", "reasoning"], context_window: 400_000, max_tokens: 20_000 })),
    defaultModel: MODELS[planned.first],
    step: (request: any) => {
      const next = steps[stepAt++];
      if (!next) {
        reasons.push(`request ${request.index}: no step planned`);
        return { kind: "final", text: `done s${request.index}` };
      }
      stepOf.set(request.index, next.step);
      return next.final ? { kind: "final", text: `done s${request.index}${next.big ? ` ${BIG}` : ""}` } : { kind: "tool", text: next.big ? BIG : undefined };
    },
    compaction: () => ({ kind: "block" }),
    refusesBlock: (key: string) => bad.has(key),
    summary: () => (turn?.crash ? "hold" : "answer"),
    onHold: () => {
      held = true;
      child?.kill("SIGKILL");
    },
  });
  try {
    let started = false;
    for (const current of planned.turns) {
      turn = current;
      // A block the model made bad between turns: the gateway's key for it.
      const keys = observed.filter((request: any) => request.block).map((request: any) => request.block as string);
      for (const n of current.badBefore) {
        const key = keys[planned.blocks.indexOf(n)];
        if (key) bad.add(key);
        else reasons.push(`turn ${current.turn}: block ${n} went bad before fx wrote it`);
      }
      const args = ["ask", "--json", "--full-access", "--model", MODELS[current.model]!];
      if (started) args.push("--resume", "last");
      args.push(`TURN ${current.turn}`);
      const log = join(root, `turn-${current.turn}`);
      child = Bun.spawn([binary, ...args], {
        cwd,
        env: testEnvironment({
          HOME: home, TMPDIR: root, AI_GATEWAY_API_KEY: "synthetic-provider-compaction",
          FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_AUTO_COMPACT_PERCENT: current.low ? "10" : "80",
          FX_TRACE_LOG: `${log}.trace`,
        }),
        stdin: "ignore", stdout: Bun.file(`${log}.stdout`), stderr: Bun.file(`${log}.stderr`),
      });
      const timer = setTimeout(() => child?.kill("SIGKILL"), 90_000);
      const code = await child.exited;
      clearTimeout(timer);
      started = true;
      if (current.crash) {
        if (!held) reasons.push(`turn ${current.turn}: fx wrote no summary to heal the refusal (exit ${code})`);
        held = false;
      } else if (code !== (current.fails ? 1 : 0)) {
        reasons.push(`turn ${current.turn}: fx exited ${code}, the model ${current.fails ? "fails" : "finishes"} the turn`);
      }
    }
  } finally {
    gateway.stop();
  }

  reasons.push(...edits);
  const agents = observed.filter((request: any) => request.kind === "agent");
  const blockAt = new Map<string, number>();
  if (agents.length !== planned.requests.length) reasons.push(`agent requests: ${agents.length}, planned ${planned.requests.length}`);
  planned.requests.forEach((wanted, index) => {
    const request = agents[index];
    if (!request) return;
    if ((request.refused !== undefined) !== wanted.refused) reasons.push(`request ${request.index}: refused=${request.refused !== undefined}, the model's refused=${wanted.refused}`);
    const sent = shape(abstract(request, stepOf, ownerOf, blockAt));
    const expected = shape(wanted.expected);
    if (JSON.stringify(sent) !== JSON.stringify(expected)) reasons.push(`request ${request.index} for step ${wanted.step} sent [${sent}], the model sends [${expected}]`);
  });
  writeFileSync(join(root, "requests.json"), JSON.stringify(observed.map((request: any) => ({ index: request.index, kind: request.kind, model: request.model, block: request.block, refused: request.refused, body: request.body })), null, 1));
  return { status: reasons.length === 0 ? "pass" : "fail", reasons: [...reasons, `evidence: ${root}`] };
}

describe("healing a refused compaction block along RefusedBlock.tla", () => {
  test("every simulated behavior with a refusal runs on fx as the model runs it", async () => {
    const out = artifacts;
    const given = process.env.FX_TLA_FILES?.split(",").filter(Boolean);
    const seed = Number(process.env.FX_TLA_SEED ?? "1");
    const files = given ?? simulate(out, Number(process.env.FX_TLA_TRACES ?? "300"), Number(process.env.FX_TLA_DEPTH ?? "40"), seed);
    const results: Array<{ trace: string; status: string; reasons: string[] }> = [];
    for (const file of files) {
      const result = await replay(file, out);
      results.push({ trace: file, ...result });
      console.log(`${result.status.padEnd(7)} ${file.split("/").pop()}  ${result.status === "pass" ? "" : result.reasons.join(" | ")}`);
    }
    writeFileSync(join(out, "refused-results.json"), JSON.stringify({ seed, results }, null, 1));
    const failed = results.filter((result) => result.status === "fail");
    expect(failed.map((result) => `${result.trace.split("/").pop()}: ${result.reasons.join("; ")}`)).toEqual([]);
    expect(results.filter((result) => result.status === "pass").length).toBeGreaterThanOrEqual(Math.min(3, files.length));
  }, 1_800_000);
});
