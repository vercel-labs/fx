// A Node child process for a test: the lines it prints, a wait for one of
// them that fails as soon as the child is gone, and a stop that always runs.
// A test starts every child it needs here, so a child that crashes, such as
// on a missing module, fails the test at once and not after the wait's limit,
// and no child outlives its test, whatever fails (`RULES.md` R3.9).
//
//   const child = startNodeChild([script, "--child"], { label: "the worker" });
//   try {
//     const { sessionId } = await child.jsonLine((message) => message.sessionId, "its session");
//     ...
//   } finally {
//     await child.stop();
//   }
import { spawn } from "node:child_process";

// The children still running, which the test process kills if it ends
// before their tests stopped them.
const running = new Set();
process.on("exit", () => {
  for (const proc of running) proc.kill("SIGKILL");
});

/**
 * Starts `process.execPath` with `args`. Options: `env` (default the test's
 * own), `stdin` (`"ignore"`, the default, or `"pipe"` to write to
 * `proc.stdin`), `stderr` (`"inherit"`, the default, or `"ignore"`), `label`,
 * the child's name in errors, and `waitMs`, the limit of each `line` wait
 * (default 10 s).
 */
export function startNodeChild(args, { env = process.env, stdin = "ignore", stderr = "inherit", label = "the child", waitMs = 10_000 } = {}) {
  const proc = spawn(process.execPath, args, { stdio: [stdin, "pipe", stderr], env });
  running.add(proc);
  const lines = [];
  const waiters = new Set();
  let partial = "";
  let ended = null;
  const wake = () => {
    for (const waiter of [...waiters]) waiter();
  };
  proc.stdout.setEncoding("utf8");
  proc.stdout.on("data", (chunk) => {
    partial += chunk;
    const parts = partial.split("\n");
    partial = parts.pop();
    lines.push(...parts);
    wake();
  });
  // `close` comes once the child is gone and its output is read, so a line it
  // printed just before it ended is still found.
  const exited = new Promise((resolveExit) => {
    proc.once("close", (code, signal) => {
      running.delete(proc);
      if (partial) lines.push(partial);
      partial = "";
      ended = { code, signal };
      wake();
      resolveExit(ended);
    });
  });
  const how = () => (ended.signal ? `by ${ended.signal}` : `with code ${ended.code}`);

  /**
   * The first line that `ready` takes, or rejects at once when the child
   * ends first, naming its exit code or signal, or after `waitMs`. `ready`
   * is a function of the line's text or a prefix the line starts with.
   */
  function line(ready, what = "the line it waits for") {
    const takes = typeof ready === "string" ? (text) => text.startsWith(ready) : ready;
    return new Promise((resolveLine, rejectLine) => {
      const finish = () => {
        clearTimeout(timer);
        waiters.delete(check);
      };
      const check = () => {
        const found = lines.find((text) => takes(text));
        if (found !== undefined) {
          finish();
          resolveLine(found);
        } else if (ended) {
          finish();
          rejectLine(new Error(`${label} ended ${how()} before it printed ${what}`));
        }
      };
      const timer = setTimeout(() => {
        waiters.delete(check);
        rejectLine(new Error(`timed out after ${waitMs} ms waiting for ${label} to print ${what}`));
      }, waitMs);
      waiters.add(check);
      check();
    });
  }

  /** As `line`, for a child that prints JSON lines: `ready` takes the parsed value, and the value is returned. */
  async function jsonLine(ready, what) {
    const parsed = (text) => {
      try {
        return JSON.parse(text);
      } catch {
        return undefined;
      }
    };
    return parsed(await line((text) => {
      const value = parsed(text);
      return value !== undefined && Boolean(ready(value));
    }, what));
  }

  /** Kills the child with `signal` unless it ended, and waits until it is gone. */
  async function stop(signal = "SIGKILL") {
    if (!ended) proc.kill(signal);
    return exited;
  }

  return { proc, pid: proc.pid, lines, line, jsonLine, exited, stop };
}
