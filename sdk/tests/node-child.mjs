// A Node child process for a test: the lines it prints, a wait for one of
// them that fails as soon as the child's output ends, and a stop that always
// runs. A test starts every child it needs here, so a child that crashes,
// such as on a missing module, fails the test at once and not after the
// wait's limit, and no child outlives its test (`RULES.md` R3.9): the test
// stops it in its `finally`, and the test process kills every child still
// running when it exits or when SIGINT, SIGTERM, or SIGHUP ends it. A test
// process that ends by a signal it cannot catch, such as SIGKILL, or by a
// crash of the runtime itself, still leaves its children running.
//
//   const child = startNodeChild([script, "--child"], { label: "the worker" });
//   try {
//     const { sessionId } = await child.jsonLine((message) => message.sessionId, "its session");
//     ...
//   } finally {
//     await child.stop();
//   }
import { spawn } from "node:child_process";

// The children still running.
const running = new Set();
const endingSignals = ["SIGINT", "SIGTERM", "SIGHUP"];

function killRunning() {
  for (const proc of running) proc.kill("SIGKILL");
}
process.on("exit", killRunning);

// A signal ends a process without its `exit` event. While a child runs, such
// a signal first kills the children, then, unless the test listens for it
// itself, ends the process as it would have.
function onEndingSignal(signal) {
  killRunning();
  stopListening();
  if (process.listenerCount(signal) === 0) process.kill(process.pid, signal);
}
function startListening() {
  for (const signal of endingSignals) process.on(signal, onEndingSignal);
}
function stopListening() {
  for (const signal of endingSignals) process.off(signal, onEndingSignal);
}

const how = ({ code, signal }) => (signal ? `by ${signal}` : `with code ${code}`);

/**
 * Starts `process.execPath` with `args`. Options: `env` (default the test's
 * own), `stdin` (`"ignore"`, the default, or `"pipe"` to write to
 * `proc.stdin`), `stderr` (`"inherit"`, the default, or `"ignore"`), `label`,
 * the child's name in errors, and `waitMs`, the limit of each `line` wait
 * (default 10 s).
 */
export function startNodeChild(args, { env = process.env, stdin = "ignore", stderr = "inherit", label = "the child", waitMs = 10_000 } = {}) {
  const proc = spawn(process.execPath, args, { stdio: [stdin, "pipe", stderr], env });
  if (running.size === 0) startListening();
  running.add(proc);
  const lines = [];
  const waiters = new Set();
  let partial = "";
  // How the child exited, once it did, and whether its output has ended.
  let exit = null;
  let outputEnded = false;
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
  const gone = new Promise((resolveGone) => {
    proc.once("exit", (code, signal) => {
      exit = { code, signal };
      running.delete(proc);
      if (running.size === 0) stopListening();
      resolveGone(exit);
    });
  });
  // `close` comes once the child exited and its output is read to its end,
  // so a line it printed just before it ended is still found.
  const exited = new Promise((resolveExit) => {
    proc.once("close", (code, signal) => {
      if (partial) lines.push(partial);
      partial = "";
      exit ??= { code, signal };
      outputEnded = true;
      wake();
      resolveExit({ code, signal });
    });
  });

  /**
   * The first line that `ready` takes. It rejects at once when the child's
   * output ends first, naming the child's exit code or signal, and otherwise
   * after `waitMs`. The output ends when the child exits, unless a process it
   * started keeps it open; such a wait runs to its limit, and its error says
   * so. `ready` is a function of the line's text or a prefix the line starts
   * with.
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
        } else if (outputEnded) {
          finish();
          rejectLine(new Error(`${label} ended ${how(exit)} before it printed ${what}`));
        }
      };
      const timer = setTimeout(() => {
        waiters.delete(check);
        rejectLine(new Error(exit
          ? `${label} exited ${how(exit)} without printing ${what}, but a process it started kept its output open for ${waitMs} ms`
          : `timed out after ${waitMs} ms waiting for ${label} to print ${what}`));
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

  /** Kills the child with `signal` unless it exited, and waits until it is gone; returns how it exited. */
  async function stop(signal = "SIGKILL") {
    if (!exit) proc.kill(signal);
    return gone;
  }

  return { proc, pid: proc.pid, lines, line, jsonLine, exited, stop };
}
