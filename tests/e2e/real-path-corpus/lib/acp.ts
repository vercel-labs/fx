// fx as an editor drives it: `fx acp` over stdio, newline-delimited JSON-RPC.
// The client approves each permission request once, and keeps every message.
import type { Subprocess } from "bun";
import { fxChildEnv } from "../../../evals/eval-helpers";
import { bunSpawnFx } from "../../fx-spawn";
import type { Run, Gateway } from "./run";

export class Acp {
  readonly messages: any[] = [];
  private buffer = "";
  private nextId = 1;
  private waiters: Array<() => void> = [];
  private stderrText = "";

  private constructor(private readonly proc: Subprocess<"pipe", "pipe", "pipe">) {}

  static start(run: Run, bin: string, gateway: Gateway): Acp {
    const env = run.env(gateway);
    const own: Record<string, string | undefined> = {};
    for (const [key, value] of Object.entries(env)) if (!key.startsWith("FX_RECORD") && key !== "FX_DEBUG_RECORD_SILENT_BANNER") own[key] = value;
    const proc = bunSpawnFx(["acp"], { bin, cwd: run.workspace, env: fxChildEnv({ ...own, NO_COLOR: "1" }), stdin: "pipe", stdout: "pipe", stderr: "pipe" });
    const client = new Acp(proc);
    void client.pump();
    void new Response(proc.stderr).text().then((text) => (client.stderrText = text));
    return client;
  }

  private async pump(): Promise<void> {
    const decoder = new TextDecoder();
    for await (const chunk of this.proc.stdout) {
      this.buffer += decoder.decode(chunk, { stream: true });
      const lines = this.buffer.split("\n");
      this.buffer = lines.pop() ?? "";
      for (const line of lines) {
        if (!line.trim()) continue;
        const message = JSON.parse(line);
        this.messages.push(message);
        if (message.method === "session/request_permission" && message.id !== undefined) {
          this.send({ jsonrpc: "2.0", id: message.id, result: { outcome: { outcome: "selected", optionId: "allow_once" } } });
        }
      }
      this.waiters.splice(0).forEach((wake) => wake());
    }
  }

  private send(message: object): void {
    this.proc.stdin.write(JSON.stringify(message) + "\n");
    this.proc.stdin.flush();
  }

  async request(method: string, params: object, timeoutMs = 30_000): Promise<any> {
    const id = this.nextId++;
    this.send({ jsonrpc: "2.0", id, method, params });
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const reply = this.messages.find((message) => message.id === id && message.method === undefined);
      if (reply) {
        if (reply.error) throw new Error(`${method} failed: ${JSON.stringify(reply.error)}`);
        return reply.result;
      }
      if (Date.now() > deadline) throw new Error(`${method} got no reply in ${timeoutMs} ms`);
      await new Promise<void>((resolve) => {
        const wake = () => {
          clearTimeout(timer);
          resolve();
        };
        const timer = setTimeout(() => {
          const index = this.waiters.indexOf(wake);
          if (index >= 0) this.waiters.splice(index, 1);
          resolve();
        }, 50);
        this.waiters.push(wake);
      });
    }
  }

  /// The `session/update` notifications from `from` on.
  updates(from = 0): any[] {
    return this.messages.slice(from).filter((message) => message.method === "session/update").map((message) => message.params.update);
  }

  get stderr(): string {
    return this.stderrText;
  }

  async stop(): Promise<void> {
    this.proc.stdin.end();
    let timer: ReturnType<typeof setTimeout> | undefined;
    const exited = await Promise.race([
      this.proc.exited,
      new Promise<null>((resolve) => {
        timer = setTimeout(() => resolve(null), 5_000);
      }),
    ]);
    clearTimeout(timer);
    if (exited === null) this.proc.kill();
    await this.proc.exited;
  }
}

/// The text of every agent message chunk in `updates`, joined.
export function agentText(updates: readonly any[]): string {
  return updates.filter((update) => update.sessionUpdate === "agent_message_chunk").map((update) => update.content?.text ?? "").join("");
}

/// Every text a tool call update in `updates` carries, in order.
export function toolTexts(updates: readonly any[]): string[] {
  const out: string[] = [];
  for (const update of updates) {
    if (update.sessionUpdate !== "tool_call_update" && update.sessionUpdate !== "tool_call") continue;
    for (const item of update.content ?? []) {
      const text = item.content?.text ?? item.text;
      if (typeof text === "string") out.push(text);
    }
  }
  return out;
}
