// Shell commands that wait until the case lets them go. Each writes its pid
// when it starts and waits for a gate file, so checking on it never changes
// what it does. (A FIFO does not work here: opening it to check for a reader
// and closing it ends the reader's read.)
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import { until } from "./tui";

export class Held {
  private readonly pidFile: string;
  private readonly gateFile: string;

  constructor(dir: string, readonly name: string) {
    this.pidFile = join(dir, `${name}.pid`);
    this.gateFile = join(dir, `${name}.go`);
  }

  /// The shell text that runs until `release`, then prints `<name>-done`.
  get command(): string {
    return `echo $$ > ${this.name}.pid; while [ ! -e ${this.name}.go ]; do sleep 0.05; done; echo ${this.name}-done`;
  }

  started(): boolean {
    return existsSync(this.pidFile) && readFileSync(this.pidFile, "utf8").trim() !== "";
  }

  /// Whether the command still runs: its process exists and is no zombie.
  running(): boolean {
    if (!this.started()) return false;
    const pid = readFileSync(this.pidFile, "utf8").trim();
    try {
      return readFileSync(`/proc/${pid}/stat`, "utf8").split(" ")[2] !== "Z";
    } catch {
      return false;
    }
  }

  async waitStarted(): Promise<void> {
    await until(() => this.started(), `${this.name} to start`);
  }

  release(): void {
    writeFileSync(this.gateFile, "");
  }
}

export function shellCall(id: string, command: string): { tool: { id: string; name: string; input: object } } {
  return { tool: { id, name: "shell", input: { request: { action: "run", command, yield_time_ms: 60_000 } } } };
}
