// The full-host control: runs the built `fx acp` through one case, with the
// fake Gateway from tests/e2e/tmux-helpers.ts and an ACP client that answers
// the permission requests the case asks for. No model calls: completions come
// from the fake Gateway.
//
// fx is the host here. Its built-in tools are the tools it registers, so each
// tool a case calls is registered before the call. The observations come from
// the protocol: session/new for the mode, session/update for the tool call and
// its end, session/request_permission for an ask, and the exit of the process
// for power off.
import { existsSync, mkdirSync, mkdtempSync, realpathSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { fxChildEnv } from "../../../evals/eval-helpers";
import type { Op, Trace } from "./trace";

export type AcpCase = {
  profile: "unset" | "ask" | "yolo";
  tool: string;
  input: Record<string, unknown>;
  client: "none" | "allow" | "reject";
  // Built-in tools fx registers at its start: the tools the case may call.
  registers: string[];
};

const WRITE = { path: "out.txt", content: "hi" };

export const ACP_CASES: Record<string, AcpCase> = {
  "acp-auto-read": { profile: "unset", tool: "read_file", input: { path: "note.txt" }, client: "none", registers: ["read_file"] },
  "acp-auto-missing": { profile: "unset", tool: "missing_tool", input: {}, client: "none", registers: [] },
  "acp-ask-write-allow": { profile: "ask", tool: "write_file", input: WRITE, client: "allow", registers: ["write_file"] },
  "acp-ask-write-reject": { profile: "ask", tool: "write_file", input: WRITE, client: "reject", registers: ["write_file"] },
  "acp-full-access-write": { profile: "yolo", tool: "write_file", input: WRITE, client: "none", registers: ["write_file"] },
};

// Process overrides that would mask what the profile and ACP decide.
const STRIPPED_ENV = ["VERCEL_OIDC_TOKEN", "FX_PROVIDER", "FX_MODEL", "FX_FAST", "FX_ULTRAFAST", "FX_PERMISSION_MODE", "FX_DEBUG_RECORD"];

type Message = { id?: number | string; method?: string; params?: any; result?: any; error?: any };

class AcpClient {
  private buffer = "";
  private lines: string[] = [];
  private waiters: Array<(line: string) => void> = [];
  private closed = false;
  private nextId = 1;
  stderr = "";
  readonly exited: Promise<number>;

  constructor(readonly proc: ReturnType<typeof Bun.spawn>) {
    this.exited = (async () => {
      const code = await proc.exited;
      this.closed = true;
      for (const waiter of this.waiters.splice(0)) waiter("");
      return code;
    })();
    (async () => {
      const decoder = new TextDecoder();
      for await (const chunk of proc.stdout as ReadableStream<Uint8Array>) {
        this.buffer += decoder.decode(chunk);
        const parts = this.buffer.split("\n");
        this.buffer = parts.pop() ?? "";
        for (const line of parts) {
          if (!line.trim()) continue;
          const waiter = this.waiters.shift();
          if (waiter) waiter(line);
          else this.lines.push(line);
        }
      }
    })();
    (async () => {
      const decoder = new TextDecoder();
      for await (const chunk of proc.stderr as ReadableStream<Uint8Array>) this.stderr += decoder.decode(chunk);
    })();
  }

  private async readLine(): Promise<Message> {
    const buffered = this.lines.shift();
    if (buffered) return JSON.parse(buffered);
    if (this.closed) throw new Error(`fx acp exited: ${this.stderr.slice(-400)}`);
    const line = await new Promise<string>((resolveLine, reject) => {
      const timer = setTimeout(() => reject(new Error(`fx acp read timeout: ${this.stderr.slice(-400)}`)), 60_000);
      this.waiters.push((value) => {
        clearTimeout(timer);
        resolveLine(value);
      });
    });
    if (!line) throw new Error(`fx acp exited: ${this.stderr.slice(-400)}`);
    return JSON.parse(line);
  }

  send(message: object) {
    (this.proc.stdin as any).write(`${JSON.stringify(message)}\n`);
    (this.proc.stdin as any).flush?.();
  }

  /// Sends one request and handles what arrives until its response: updates
  /// go to `onUpdate`, and agent requests go to `onRequest`, which returns the
  /// response to send back.
  async call(
    method: string,
    params: Record<string, unknown>,
    onUpdate: (message: Message) => void,
    onRequest: (message: Message) => object,
  ): Promise<Message> {
    const id = this.nextId++;
    this.send({ jsonrpc: "2.0", id, method, params });
    while (true) {
      const message = await this.readLine();
      if (message.method && message.id !== undefined) {
        this.send({ jsonrpc: "2.0", id: message.id, ...onRequest(message) });
        continue;
      }
      if (message.method) {
        onUpdate(message);
        continue;
      }
      if (message.id === id) return message;
    }
  }

  async close(): Promise<number> {
    if (!this.closed) (this.proc.stdin as any).end();
    const timer = setTimeout(() => this.proc.kill("SIGKILL"), 5_000);
    const code = await this.exited;
    clearTimeout(timer);
    return code;
  }
}

export type AcpRun = { trace: Trace; evidence: Record<string, unknown> };

export async function runAcpCase(name: string, worktree: string): Promise<AcpRun> {
  const spec = ACP_CASES[name];
  if (!spec) throw new Error(`unknown acp case ${name}`);
  const fxBin = join(worktree, "zig-out", "bin", "fx");
  if (!existsSync(fxBin)) throw new Error(`missing ${fxBin}; run zig build first`);
  const helpers = await import(join(worktree, "tests", "e2e", "tmux-helpers.ts"));

  const root = realpathSync(mkdtempSync(join(tmpdir(), "libfx-acp-")));
  const home = join(root, "home");
  const workspace = join(root, "workspace");
  mkdirSync(join(home, ".fx"), { recursive: true, mode: 0o700 });
  mkdirSync(workspace, { recursive: true, mode: 0o700 });
  writeFileSync(join(workspace, "note.txt"), "a note\n");
  const settings: Record<string, unknown> = { session_titles: false };
  if (spec.profile !== "unset") settings.permission_mode = spec.profile;
  writeFileSync(join(home, ".fx", "settings.json"), `${JSON.stringify(settings)}\n`, { mode: 0o600 });

  const callId = `call_${name.replaceAll("-", "_")}`;
  const gateway = helpers.startDynamicFakeGateway((body: string) => {
    if (body.includes(callId)) return helpers.fakeGatewayFinalText("done");
    return helpers.fakeGatewayToolCall(callId, spec.tool, spec.input);
  }, {});

  const env: Record<string, string> = {};
  for (const [key, value] of Object.entries(fxChildEnv({
    NO_COLOR: "1",
    HOME: home,
    AI_GATEWAY_API_KEY: "libfx-sockets-fake-key",
    FX_DISABLE_KEYCHAIN: "1",
    FX_TEST_SKIP_ONBOARDING: "1",
    FX_AUTO_UPGRADE: "0",
    FX_SOUND: "0",
    FX_GATEWAY_BASE_URL: gateway.baseUrl,
    FX_GATEWAY_CHAT_URL: gateway.chatUrl,
    FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
    FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
  }))) {
    if (value === undefined || STRIPPED_ENV.includes(key)) continue;
    env[key] = value;
  }

  const ops: Op[] = [];
  const evidence: Record<string, unknown> = { profile: spec.profile, client: spec.client, tool: spec.tool };
  const client = new AcpClient(Bun.spawn([fxBin, "acp"], { cwd: workspace, env, stdin: "pipe", stdout: "pipe", stderr: "pipe" }));
  try {
    await client.call("initialize", { protocolVersion: 1 }, () => {}, () => ({ error: { code: -32601, message: "Method not found" } }));
    for (const tool of spec.registers) ops.push({ op: "register", name: tool });

    const created = await client.call("session/new", { cwd: workspace, mcpServers: [] }, () => {}, () => ({ error: { code: -32601, message: "Method not found" } }));
    const sessionId = created.result?.sessionId;
    if (typeof sessionId !== "string") throw new Error(`session/new failed: ${JSON.stringify(created)}`);
    const modeOption = (created.result?.configOptions ?? []).find((option: any) => option?.id === "mode");
    const mode = String(modeOption?.currentValue ?? "");
    evidence.mode = mode;
    // fx's own modes are its policy, so every mode but ask is a policy. In ask
    // mode fx asks the client before each tool call and no policy is set.
    if (mode !== "ask") ops.push({ op: "policy" });

    const seen = new Set<string>();
    const onUpdate = (message: Message) => {
      if (message.method !== "session/update") return;
      const update = message.params?.update ?? {};
      if (update.sessionUpdate === "tool_call" && !seen.has(String(update.toolCallId))) {
        seen.add(String(update.toolCallId));
        ops.push({ op: "call", name: spec.tool, id: 1, offered: [] });
      }
      if (update.sessionUpdate === "tool_call_update" && (update.status === "completed" || update.status === "failed")) {
        if (update.status === "completed" && spec.tool === "write_file") {
          ops.push({ op: "run", id: 1, ekind: "file", eby: "hostTool" });
        } else if (update.status === "completed") {
          ops.push({ op: "run", id: 1 });
        } else {
          ops.push({ op: "error", id: 1 });
        }
      }
    };
    const onRequest = (message: Message) => {
      if (message.method !== "session/request_permission") return { error: { code: -32601, message: "Method not found" } };
      // The ask is for the one call this case makes.
      if (!ops.some((op) => op.op === "call")) ops.push({ op: "call", name: spec.tool, id: 1, offered: [] });
      ops.push({ op: "ask", id: 1 });
      const options: any[] = message.params?.options ?? [];
      const allow = options.find((option) => String(option?.kind ?? "").startsWith("allow"));
      const reject = options.find((option) => String(option?.kind ?? "").startsWith("reject"));
      const chosen = spec.client === "allow" ? allow : reject;
      // The answer is what the client sent: an allow option is yes, a reject option is no, and no option is cancelled.
      const sent = chosen === undefined ? "cancelled" : String(chosen.kind ?? "").startsWith("allow") ? "yes" : "no";
      ops.push({ op: "answer", id: 1, ans: sent });
      return chosen
        ? { result: { outcome: { outcome: "selected", optionId: chosen.optionId } } }
        : { result: { outcome: { outcome: "cancelled" } } };
    };

    const turn = await client.call(
      "session/prompt",
      { sessionId, prompt: [{ type: "text", text: "do the task" }] },
      onUpdate,
      onRequest,
    );
    evidence.stopReason = turn.result?.stopReason ?? null;
    evidence.promptError = turn.error ?? null;
  } finally {
    evidence.exit = await client.close();
    evidence.stderrTail = client.stderr.slice(-300);
    gateway.stop();
  }
  ops.push({ op: "poweroff" });

  // A file write that finished left its file behind; a read-only case left none.
  evidence.fileWritten = existsSync(join(workspace, WRITE.path));
  const names = [...new Set([...spec.registers, spec.tool])];
  const trace: Trace = { label: `acp:${name}`, isSdk: false, names, providers: [], ops };
  return { trace, evidence: { ...evidence, workspace } };
}
