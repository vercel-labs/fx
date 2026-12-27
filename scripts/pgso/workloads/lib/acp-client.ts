import type { Subprocess } from "bun";
import { fxChildEnv } from "../../../../tests/evals/eval-helpers";
import { bunSpawnFx } from "../../../../tests/e2e/fx-spawn";
import { recordWorkloadEvent } from "./harness";

type PendingRequest = {
  resolve: (result: any) => void;
  reject: (error: Error) => void;
  timer: ReturnType<typeof setTimeout>;
  method: string;
};

export type PermissionReply = {
  outcome: { outcome: "selected"; optionId: string } | { outcome: "cancelled" };
};

export class AcpClient {
  readonly messages: any[] = [];
  readonly permissionRequests: any[] = [];
  private readonly pending = new Map<number, PendingRequest>();
  private buffer = "";
  private nextId = 1;
  private stderrText = "";
  private closed = false;

  private constructor(
    private readonly proc: Subprocess<"pipe", "pipe", "pipe">,
    private readonly onPermission: (params: any) => PermissionReply,
  ) {}

  static start(opts: {
    bin: string;
    cwd: string;
    env: Record<string, string | undefined>;
    onPermission?: (params: any) => PermissionReply;
  }): AcpClient {
    const proc = bunSpawnFx(["acp"], {
      bin: opts.bin,
      cwd: opts.cwd,
      env: fxChildEnv({ NO_COLOR: "1", ...opts.env }),
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    const client = new AcpClient(
      proc,
      opts.onPermission ?? (() => ({ outcome: { outcome: "selected", optionId: "allow_once" } })),
    );
    void client.pumpStdout();
    void new Response(proc.stderr).text().then((text) => {
      client.stderrText = text;
    });
    return client;
  }

  private async pumpStdout(): Promise<void> {
    const decoder = new TextDecoder();
    try {
      for await (const chunk of this.proc.stdout) {
        this.buffer += decoder.decode(chunk, { stream: true });
        const lines = this.buffer.split("\n");
        this.buffer = lines.pop() ?? "";
        for (const line of lines) {
          if (!line.trim()) continue;
          const message = JSON.parse(line);
          this.messages.push(message);
          if (message.method === "session/request_permission" && message.id !== undefined) {
            this.permissionRequests.push(message.params);
            this.send({
              jsonrpc: "2.0",
              id: message.id,
              result: this.onPermission(message.params),
            });
            continue;
          }
          if (message.method === undefined && typeof message.id === "number") {
            const entry = this.pending.get(message.id);
            if (entry) {
              this.pending.delete(message.id);
              clearTimeout(entry.timer);
              if (message.error) {
                entry.reject(new Error(`ACP ${entry.method} error: ${JSON.stringify(message.error)}`));
              } else {
                entry.resolve(message.result);
              }
            }
          }
        }
      }
    } finally {
      for (const [id, entry] of this.pending.entries()) {
        this.pending.delete(id);
        clearTimeout(entry.timer);
        entry.reject(new Error(`ACP stdout closed before reply to ${entry.method} (stderr: ${this.stderrText})`));
      }
    }
  }

  private send(message: object): void {
    this.proc.stdin.write(JSON.stringify(message) + "\n");
    this.proc.stdin.flush();
  }

  notify(method: string, params: object): void {
    this.send({ jsonrpc: "2.0", method, params });
  }

  request(method: string, params: object, timeoutMs = 30_000): Promise<any> {
    const id = this.nextId++;
    return new Promise((resolve, reject) => {
      const timer = setTimeout(() => {
        this.pending.delete(id);
        reject(new Error(`ACP ${method} timed out after ${timeoutMs}ms (stderr: ${this.stderrText})`));
      }, timeoutMs);
      this.pending.set(id, { resolve, reject, timer, method });
      this.send({ jsonrpc: "2.0", id, method, params });
    });
  }

  updates(from = 0): any[] {
    return this.messages
      .slice(from)
      .filter((message) => message.method === "session/update")
      .map((message) => message.params.update);
  }

  agentText(from = 0): string {
    return this.updates(from)
      .filter((update) => update.sessionUpdate === "agent_message_chunk")
      .map((update) => update.content?.text ?? "")
      .join("");
  }

  get stderr(): string {
    return this.stderrText;
  }

  async close(timeoutMs = 10_000): Promise<number> {
    if (this.closed) return this.proc.exited;
    this.closed = true;
    try {
      this.proc.stdin.end();
    } catch {}
    let timer: ReturnType<typeof setTimeout> | undefined;
    const result = await Promise.race([
      this.proc.exited,
      new Promise<null>((resolve) => {
        timer = setTimeout(() => resolve(null), timeoutMs);
      }),
    ]);
    if (timer) clearTimeout(timer);
    const exitCode = result === null ? (this.proc.kill("SIGKILL"), await this.proc.exited) : result;
    recordWorkloadEvent({
      kind: "acp_session",
      exit_code: exitCode,
      stderr: this.stderrText,
      agent_text: this.agentText(),
      permission_requests: this.permissionRequests.length,
      stop_reasons: this.messages
        .filter((m) => m.method === undefined && m.result && typeof m.result.stopReason === "string")
        .map((m) => m.result.stopReason),
    });
    return exitCode;
  }
}
