// Every session this build writes must open in the last stable release, and
// every session that release writes must open in this build, also after the
// other one wrote to it (RULES.md R3.5). Each scenario writes a session with
// one fx, then the other fx shows it with `fx session <id>` and resumes it
// with `fx ask --resume`, and the first fx resumes it once more.
//
// It needs the stable binary in FX_STABLE_BIN. The Session compatibility
// workflow (.github/workflows/session-compat.yml) downloads it and runs
// this file through tests/e2e/session-compat/run.sh, which you can run the
// same way.
import { afterEach, describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FX_BIN } from "../../evals/eval-helpers";
import { childLines, childWork, endedLogLines, logLines, rewriteLogLines, rootSessionIds } from "../saved-sessions";

process.env.FX_E2E_DISABLE_DOTENV = "1";
const { fakeGatewayFinalText, fakeGatewaySse, fakeGatewayToolCall, startDynamicFakeGateway } = await import("../tmux-helpers");
const { bunSpawnFx } = await import("../fx-spawn");

const STABLE_BIN = process.env.FX_STABLE_BIN ?? "";
const MODEL = "fixture/compaction";
const RUN_TIMEOUT_MS = 60_000;
const TEST_TIMEOUT_MS = 240_000;
// The text fx prints, and the error its JSON answer names.
const UNSUPPORTED = /unsupported ?session ?format/i;
const CHECKPOINT_MARKER = "fx-compactor-v1\n";
// A reply as large as the reply that makes fx compact in compaction-policy.test.ts.
const BIG_TEXT = Array.from({ length: 14_000 }, (_, n) => `Reference line ${n}: detail that only the summary keeps.\n`).join("");

type Binary = { name: "new" | "stable"; bin: string };
const NEW: Binary = { name: "new", bin: FX_BIN };
const STABLE: Binary = { name: "stable", bin: STABLE_BIN };
const other = (b: Binary) => (b.name === "new" ? STABLE : NEW);

type Script = (request: any, raw: string) => Response | Promise<Response>;
type Run = { code: number | null; stdout: string; stderr: string };

const isSummary = (request: any) => request.tools?.length === 0 && request.toolChoice?.type === "none";
// A request holds a call's id once the model made the call, with its result.
const toolResultSeen = (raw: string, callId: string) => raw.includes(`"${callId}"`);

// One profile, one workspace, and one fake gateway that both binaries share.
class World {
  root = mkdtempSync(join(tmpdir(), "fx-session-compat-"));
  home = join(this.root, "home");
  cwd = join(this.root, "workspace");
  script: Script = () => fakeGatewayFinalText("DONE");
  bodies: string[] = [];
  gateway = startDynamicFakeGateway(async (raw: string) => {
    this.bodies.push(raw);
    const request = JSON.parse(raw);
    if (isSummary(request)) return fakeGatewayFinalText("Facts:\nF1: the earlier work read big.txt.");
    return this.script(request, raw);
  }, { models: [{ id: MODEL, type: "language", tags: ["tool-use", "vision"], context_window: 128000, max_tokens: 8192 }] });
  runs = 0;
  passed = false;

  constructor() {
    mkdirSync(join(this.home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(this.cwd, { mode: 0o700 });
    writeFileSync(join(this.home, ".fx/settings.json"), JSON.stringify({ model: MODEL, auto_upgrade: false }), { mode: 0o600 });
  }

  env(): Record<string, string> {
    return {
      PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: this.home, TMPDIR: this.root,
      AI_GATEWAY_API_KEY: "synthetic-session-compat", FX_DISABLE_KEYCHAIN: "1", FX_E2E_DISABLE_DOTENV: "1",
      FX_AUTO_UPGRADE: "0", FX_SOUND: "0", FX_MODEL: MODEL,
      FX_GATEWAY_BASE_URL: this.gateway.baseUrl, FX_GATEWAY_CHAT_URL: this.gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: this.gateway.chatUrl, FX_TEST_GATEWAY_MODELS_URL: `${this.gateway.baseUrl}/coding-agent/v1/models`,
    };
  }

  // Starts fx; the caller waits for it or stops it.
  start(who: Binary, args: string[]) {
    const label = `${++this.runs}-${who.name}`;
    const stdout = join(this.root, `${label}.stdout`), stderr = join(this.root, `${label}.stderr`);
    writeFileSync(join(this.root, `${label}.args`), JSON.stringify(args));
    const child = bunSpawnFx(args, { bin: who.bin, cwd: this.cwd, env: this.env(), stdin: "ignore", stdout: Bun.file(stdout), stderr: Bun.file(stderr) });
    const result = async (): Promise<Run> => {
      const timer = setTimeout(() => child.kill("SIGKILL"), RUN_TIMEOUT_MS);
      try {
        const code = await child.exited;
        return { code, stdout: readFileSync(stdout, "utf8"), stderr: readFileSync(stderr, "utf8") };
      } finally { clearTimeout(timer); }
    };
    return { child, result };
  }

  async run(who: Binary, args: string[]): Promise<Run> {
    return this.start(who, args).result();
  }

  // A turn that must end on its own: exit 0 and the JSON answer.
  async ask(who: Binary, args: string[]): Promise<any> {
    const out = await this.run(who, ["ask", "--json", "--full-access", ...args]);
    expect({ who: who.name, args, code: out.code, unsupported: UNSUPPORTED.test(out.stderr + out.stdout), stderr: out.stderr })
      .toMatchObject({ who: who.name, args, code: 0, unsupported: false });
    return JSON.parse(out.stdout);
  }

  // `who` shows the session, and each of its subagents in `agents`, and
  // resumes it with one short turn.
  async opens(who: Binary, id: string, agents: string[] = []) {
    for (const target of [id, ...agents.map((agent) => `${id}/${agent}`)]) {
      const shown = await this.run(who, ["session", target, "--json"]);
      expect({ who: who.name, shown: target, code: shown.code, unsupported: UNSUPPORTED.test(shown.stderr + shown.stdout), stderr: shown.stderr })
        .toMatchObject({ who: who.name, shown: target, code: 0, unsupported: false });
    }
    this.script = () => fakeGatewayFinalText(`RESUMED_BY_${who.name.toUpperCase()}`);
    const answer = await this.ask(who, ["--resume", id, "Say that you resumed."]);
    expect(answer.output).toBe(`RESUMED_BY_${who.name.toUpperCase()}`);
    expect(answer.session_id).toBe(id);
  }

  // A reply that fx holds until `release`, and a promise that settles when
  // the reply's request arrives.
  holdNext() {
    let arrived!: () => void;
    let release!: () => void;
    const seen = new Promise<void>((resolve) => { arrived = resolve; });
    const reply = new Promise<Response>((resolve) => { release = () => resolve(fakeGatewayFinalText("LATE")); });
    return { seen, reply, arrived: () => arrived(), release: () => release() };
  }

  finish() {
    this.gateway.stop();
    if (this.passed) rmSync(this.root, { recursive: true, force: true });
    else console.error(`session compatibility evidence retained: ${this.root}`);
  }
}

let world: World | null = null;
function newWorld() {
  world = new World();
  return world;
}
afterEach(() => {
  world?.finish();
  world = null;
});

// A turn that reads a file with a tool, then ends.
function toolTurn(w: World, callId: string, path: string, final: string): Script {
  return (_request, raw) => toolResultSeen(raw, callId) ? fakeGatewayFinalText(final) : fakeGatewayToolCall(callId, "read_file", { path });
}

// Each scenario writes a session with `writer` and returns its id. Each
// subagent in `agents` must show as `fx session <id>/<agent>` too.
type Scenario = { name: string; write: (w: World, writer: Binary) => Promise<string>; agents?: string[] };

const scenarios: Scenario[] = [
  {
    name: "a short turn",
    async write(w, writer) {
      w.script = () => fakeGatewayFinalText("SHORT_DONE");
      const answer = await w.ask(writer, ["Say a short thing."]);
      expect(answer.output).toBe("SHORT_DONE");
      return answer.session_id;
    },
  },
  {
    // The other fx starts the session, and the writer runs one long turn with
    // a compaction inside it: the provider refuses the turn's fourth request
    // for its size, after three tool calls, so fx compacts in the middle of
    // the turn and keeps the turn's earlier part in part records.
    name: "a long turn with a compaction inside it",
    async write(w, writer) {
      w.script = () => fakeGatewayFinalText("SEED_DONE");
      const seed = await w.ask(other(writer), ["Start the work."]);
      writeFileSync(join(w.cwd, "big.txt"), BIG_TEXT);
      let refused = false;
      w.script = (_request, raw) => {
        for (const n of [1, 2, 3]) if (!toolResultSeen(raw, `long_read_${n}`)) return fakeGatewayToolCall(`long_read_${n}`, "read_file", { path: "big.txt" });
        if (!refused) {
          refused = true;
          return Response.json({ error: { type: "invalid_request_error", code: "context_length_exceeded", message: "This model's maximum context length is 128000 tokens. The request exceeds the context window." } }, { status: 400 });
        }
        return fakeGatewayFinalText("LONG_DONE");
      };
      const answer = await w.ask(writer, ["--resume", seed.session_id, "Read big.txt three times, then finish."]);
      expect(answer.output).toBe("LONG_DONE");
      expect(refused).toBe(true);
      const compacted = endedLogLines(w.home, seed.session_id).filter((line: any) => line.kind === "compacted");
      expect(compacted.length).toBeGreaterThan(0);
      if (writer.name === "new") {
        // The compaction kept the turn in progress in part records, the
        // case that made fx raise the session's format version before.
        const summary: string = (compacted.at(-1) as any).data.summary;
        expect(summary.startsWith(CHECKPOINT_MARKER)).toBe(true);
        expect(JSON.parse(summary.slice(CHECKPOINT_MARKER.length)).open?.last_part).toBeGreaterThan(0);
      }
      return seed.session_id;
    },
  },
  {
    name: "a turn killed with SIGKILL after a tool call",
    async write(w, writer) {
      w.script = () => fakeGatewayFinalText("SEED_DONE");
      const seed = await w.ask(writer, ["Start the work."]);
      writeFileSync(join(w.cwd, "notes.txt"), "KILL_NOTES\n");
      const hold = w.holdNext();
      w.script = (_request, raw) => {
        if (!toolResultSeen(raw, "kill_read")) return fakeGatewayToolCall("kill_read", "read_file", { path: "notes.txt" });
        hold.arrived();
        return hold.reply;
      };
      const fx = w.start(writer, ["ask", "--json", "--full-access", "--resume", seed.session_id, "Read notes.txt."]);
      await hold.seen;
      fx.child.kill("SIGKILL");
      await fx.result();
      hold.release();
      return seed.session_id;
    },
  },
  {
    name: "a turn cancelled with SIGINT while its request runs",
    async write(w, writer) {
      writeFileSync(join(w.cwd, "notes.txt"), "CANCEL_NOTES\n");
      const hold = w.holdNext();
      w.script = (_request, raw) => {
        if (!toolResultSeen(raw, "cancel_read")) return fakeGatewayToolCall("cancel_read", "read_file", { path: "notes.txt" });
        hold.arrived();
        return hold.reply;
      };
      const fx = w.start(writer, ["ask", "--json", "--full-access", "Read notes.txt."]);
      await hold.seen;
      fx.child.kill("SIGINT");
      const out = await fx.result();
      hold.release();
      expect({ who: writer.name, code: out.code, unsupported: UNSUPPORTED.test(out.stderr) }).toMatchObject({ who: writer.name, unsupported: false });
      expect(out.code).not.toBe(0);
      const ids = rootSessionIds(w.home);
      expect(ids).toHaveLength(1);
      return ids[0]!;
    },
  },
  {
    name: "a fork",
    async write(w, writer) {
      w.script = toolTurn(w, "fork_read", "notes.txt", "FORK_SOURCE_DONE");
      writeFileSync(join(w.cwd, "notes.txt"), "FORK_NOTES\n");
      const source = await w.ask(other(writer), ["Read notes.txt."]);
      const forked = await w.run(writer, ["session", "fork", source.session_id, "--json"]);
      expect({ who: writer.name, code: forked.code, stderr: forked.stderr }).toMatchObject({ who: writer.name, code: 0 });
      const id: string = JSON.parse(forked.stdout).fork_id;
      expect(id).toBeString();
      expect(id).not.toBe(source.session_id);
      w.script = () => fakeGatewayFinalText("FORK_DONE");
      const answer = await w.ask(writer, ["--resume", id, "Go on in the fork."]);
      expect(answer.output).toBe("FORK_DONE");
      return id;
    },
  },
  {
    name: "a turn with a subagent",
    async write(w, writer) {
      w.script = (_request, raw) => {
        if (raw.includes("You are the subagent")) return fakeGatewayFinalText("CHILD_DONE");
        if (toolResultSeen(raw, "sub_call")) return fakeGatewayFinalText("PARENT_DONE");
        return fakeGatewayToolCall("sub_call", "subagent", { request: { action: "message", agent: "worker", message: "Reply CHILD_DONE." } });
      };
      const answer = await w.ask(writer, ["Ask a subagent for one reply."]);
      // The child's report starts one more step, which replies again.
      expect(answer.output).toStartWith("PARENT_DONE");
      expect(childWork(w.home, answer.session_id)).toMatchObject({ spawns: 1, outcome: expect.anything() });
      return answer.session_id;
    },
    agents: ["worker"],
  },
  {
    name: "a turn with a subagent that recovered after a retry",
    async write(w, writer) {
      let childTries = 0;
      let sawReport = false;
      w.script = (request, raw) => {
        const isWorker = (request.prompt ?? []).some((m: any) => {
          if (m.role !== "system") return false;
          const text = typeof m.content === "string"
            ? m.content
            : Array.isArray(m.content)
              ? m.content.map((p: any) => (typeof p?.text === "string" ? p.text : "")).join("")
              : "";
          return text.includes('You are the subagent "worker"');
        });
        if (isWorker) {
          childTries += 1;
          if (childTries === 1) {
            return new Response(JSON.stringify({ error: { message: "transient retry fixture" } }), {
              status: 503,
              headers: { "content-type": "application/json", "retry-after": "0" },
            });
          }
          return fakeGatewayFinalText("CHILD_RECOVERED_DONE");
        }
        if (raw.includes("Subagent report (untrusted agent output")) {
          sawReport = true;
          return fakeGatewayFinalText("PARENT_RECOVERED_DONE");
        }
        if (toolResultSeen(raw, "sub_retry_call")) return fakeGatewayFinalText("PARENT_WAITING");
        return fakeGatewayToolCall("sub_retry_call", "subagent", { request: { action: "message", agent: "worker", message: "Reply CHILD_RECOVERED_DONE." } });
      };
      const answer = await w.ask(writer, ["Ask a subagent that retries once."]);
      expect(childTries).toBe(2);
      expect(sawReport).toBe(true);
      expect(answer.output).toContain("PARENT_RECOVERED_DONE");
      expect(childWork(w.home, answer.session_id)).toMatchObject({ spawns: 1, outcome: "ok" });
      const finished = childLines(w.home, answer.session_id).find((line) => line.kind === "child_finished");
      if (writer.name === "new") {
        expect(finished?.data?.recovered).toBe(true);
      } else {
        expect(finished?.data?.recovered).toBeUndefined();
      }
      return answer.session_id;
    },
    agents: ["worker"],
  },
  {
    name: "a turn with an image",
    async write(w, writer) {
      // A 1x1 PNG.
      const png = Buffer.from("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==", "base64");
      writeFileSync(join(w.cwd, "dot.png"), png);
      w.script = () => fakeGatewayFinalText("IMAGE_DONE");
      const answer = await w.ask(writer, ["--image", join(w.cwd, "dot.png"), "Describe the image."]);
      expect(answer.output).toBe("IMAGE_DONE");
      if (writer.name === "new") {
        // This build saves the image order with the request's estimate,
        // which the stable release reads past.
        const calls = (logLines(w.home, answer.session_id) as Array<{ kind: string; type?: string; data?: any }>)
          .filter((line) => line.kind === "item" && line.type === "model_call");
        expect(calls.at(-1)?.data?.request_estimate?.image_order?.count).toBe(1);
      }
      return answer.session_id;
    },
  },
  {
    name: "a turn whose tool result fx saved as a preview with a handle",
    async write(w, writer) {
      writeFileSync(join(w.cwd, "big.txt"), BIG_TEXT);
      w.script = toolTurn(w, "big_read", "big.txt", "PREVIEW_DONE");
      const answer = await w.ask(writer, ["--config", "max_tool_result_bytes=1024", "Read big.txt."]);
      expect(answer.output).toBe("PREVIEW_DONE");
      return answer.session_id;
    },
  },
  {
    // With experimental.provider_usage on, this build also saves each
    // request under its provider in the session's `set usage` value (D121).
    // The stable release reads that value's totals and passes over the rest.
    name: "a turn whose requests this build saves under their provider",
    async write(w, writer) {
      writeFileSync(join(w.home, ".fx/settings.json"), JSON.stringify({ model: MODEL, auto_upgrade: false, experimental: { provider_usage: true } }), { mode: 0o600 });
      writeFileSync(join(w.cwd, "notes.txt"), "usage notes\n");
      const finish = (reason: string, input: number, n: number) => ({
        type: "finish",
        finishReason: { unified: reason, raw: reason },
        usage: { inputTokens: { total: input }, outputTokens: { total: 2 } },
        providerMetadata: { gateway: { generationId: `gen_01JC7P5XQ2M8VZ${String(n).padStart(12, "0")}` } },
      });
      w.script = (_request, raw) => toolResultSeen(raw, "usage_read")
        ? fakeGatewaySse([{ type: "text-delta", id: "usage_done", delta: "USAGE_DONE" }, finish("stop", 20, 2)])
        : fakeGatewaySse([{ type: "tool-call", toolCallId: "usage_read", toolName: "read_file", input: { path: "notes.txt" } }, finish("tool-calls", 10, 1)]);
      const answer = await w.ask(writer, ["Read notes.txt."]);
      expect(answer.output).toBe("USAGE_DONE");
      const usage = (logLines(w.home, answer.session_id) as Array<{ kind: string; key?: string; value?: any }>)
        .filter((line) => line.kind === "set" && line.key === "usage").at(-1)?.value;
      expect(usage?.input_tokens).toBe(30);
      if (writer.name === "new") expect(usage?.providers?.open?.length).toBe(2);
      else expect(usage?.providers).toBeUndefined();
      return answer.session_id;
    },
  },
];

describe.skipIf(STABLE_BIN === "")("sessions open in the last stable release and in this build", () => {
  for (const scenario of scenarios) {
    for (const writer of [NEW, STABLE]) {
      const reader = other(writer);
      test(`${scenario.name}: written by ${writer.name}, read and resumed by ${reader.name}, then by ${writer.name}`, async () => {
        const w = newWorld();
        const id = await scenario.write(w, writer);
        await w.opens(reader, id, scenario.agents);
        await w.opens(writer, id, scenario.agents);
        await w.opens(reader, id, scenario.agents);
        w.passed = true;
      }, TEST_TIMEOUT_MS);
    }
  }

  // Development builds wrote format version 2 from the first compaction that
  // kept a turn in progress in part records. Releases before v0.0.21 refuse
  // such a session when its last lines have version 2; v0.0.21 and later
  // read version 2, so the stable release no longer refuses it. This build
  // writes version 1, so its next turn makes the last lines, which an older
  // release checks, version 1 again.
  test("a session that a development build raised to version 2 opens in the stable release again after one turn of this build", async () => {
    const w = newWorld();
    const long = scenarios.find((scenario) => scenario.name === "a long turn with a compaction inside it")!;
    const id = await long.write(w, NEW);
    let compacted = false;
    rewriteLogLines(w.home, id, (head) => {
      if (head.includes('"kind":"compacted"')) compacted = true;
      return compacted ? head.replace(/^\{"v":1,/, '{"v":2,') : head;
    });
    expect(compacted).toBe(true);
    const raised = endedLogLines(w.home, id) as Array<{ v?: number }>;
    expect(raised.at(-1)?.v).toBe(2);
    await w.opens(NEW, id);
    const written = (endedLogLines(w.home, id) as Array<{ v?: number }>).slice(raised.length);
    expect(written.length).toBeGreaterThan(1);
    expect(written.map((line) => line.v)).toEqual(written.map(() => 1));
    await w.opens(STABLE, id);
    await w.opens(NEW, id);
    w.passed = true;
  }, TEST_TIMEOUT_MS);
});
