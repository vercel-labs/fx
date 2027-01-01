/**
 * tmux helper for interactive TUI testing.
 *
 * Creates isolated tmux sessions, sends keystrokes, captures pane
 * output, and provides waitForText polling for assertions.
 *
 * Requires: tmux installed and available in PATH.
 */
import { execFileSync, execSync, spawnSync, type ExecFileSyncOptions, type SpawnSyncOptions } from "node:child_process";
import { createHash, createPrivateKey, createPublicKey, sign as cryptoSign } from "node:crypto";
import { chmodSync, existsSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join, resolve } from "node:path";
import {
  CREDENTIAL_ENV_KEYS,
  DEFAULT_UNSET_ENV_KEYS,
  FX_BIN,
  fxChildEnv,
  plainEnv,
  fxEnvChanges,
  PANE_OWN_ENV_KEYS,
  REPO_ROOT,
  refuseCopiedEnv,
  refuseFxChildEnv,
} from "../evals/eval-helpers";
import { endPending, untilStopped } from "./fixtures/held-replies";

// A pane inherits the tmux server's environment, which a developer's shell
// may have filled, so a test's tmux launch drops the same names as every
// other launcher of fx.
export { DEFAULT_UNSET_ENV_KEYS, fxChildEnv, plainEnv } from "../evals/eval-helpers";

let sessionCounter = 0;

export const buildChannel = process.env.FX_E2E_BUILD_CHANNEL ?? "stable";
export const HELP_COMMAND_COUNT = buildChannel === "dev" ? 44 : 42;

// Protocols use the app version. Only the CLI and terminal add a dev build label.
export function expectedBuild() {
  const source = readFileSync(join(REPO_ROOT, "src/version.zig"), "utf8");
  const version = source.match(/pub const version = "([^"]+)";/)?.[1];
  if (!version) throw new Error("src/version.zig version declaration not found");
  const revision = buildChannel === "dev"
    ? execFileSync("git", ["rev-parse", "--short=12", "HEAD"], { cwd: REPO_ROOT, encoding: "utf8" }).trim()
    : "";
  const label = revision ? `${version}-${revision.slice(0, 7)}` : version;
  return {
    version,
    cli: revision ? `${label} (dev)` : label,
    banner: revision ? `${label} [dev]` : label,
    upgrade: revision ? `dev ${revision} (v${version}) (changes)` : `v${version} (notes)`,
    notes: revision ? `https://github.com/vercel-labs/fx/commit/${revision}` : `https://fx.sh/changelog#v${version}`,
    linkLabel: revision ? "changes" : "notes",
  };
}

export const FAKE_GATEWAY_MODEL = "openai/gpt-5";
const TMUX_CAPTURE_MAX_BUFFER = 32 * 1024 * 1024;
const TMUX_HEX_CHUNK_BYTES = 256;
const COMPOSER_LINE = /^[ \t]*(?:┃|❯|>)(?:[ \t]|$)/;
/// Names a pane takes from this process when the test does not set them.
/// A name on `DEFAULT_UNSET_ENV_KEYS` never belongs here.
export const MIRRORED_ENV_KEYS = [
  "FX_GATEWAY_BASE_URL",
  "FX_GATEWAY_CHAT_URL",
] as const;

export function canonicalSubagentIdForStore(childId: string): string {
  const match = /^(\d+)-(\d{6})-([0-9a-f]{16})$/.exec(childId);
  return match ? `${match[1]}-${match[1]}${match[2]}-${match[3]}` : childId;
}

export function terminalFixtureShell(): string {
  for (const path of ["/bin/zsh", "/bin/bash"]) {
    if (existsSync(path)) return path;
  }
  throw new Error("terminal fixtures require Bash or zsh");
}

/// The tmux option that starts a server with no config file, so a developer's
/// tmux.conf cannot change a test's server. It acts only when the call starts
/// the server: a server that already runs keeps the config it loaded.
export const TMUX_NO_CONFIG = ["-f", "/dev/null"] as const;

/// The tmux server of this test process. Every tmux command a test runs names
/// a server of the test's own with `-L`, and tmux reads `TMUX` only for a
/// command that names no server, so no test reaches the default server or
/// the one `TMUX` names: a test never touches the developer's tmux. Each
/// `TmuxSession` runs here unless it asks for a server of its own, and
/// ci-run-files.sh keeps each file's servers under its own `TMUX_TMPDIR`.
/// The tmux-helpers.test.ts check refuses a tmux command in `tests/` or
/// `benchmarks/` that does not go through `tmux`, `tmuxArgv`,
/// `tmuxShellCommand`, `tmuxStatus`, or `TmuxSession`.
export const TEST_TMUX_SERVER = `fx-e2e-${process.pid}`;

/// `server`, refused when it is tmux's own server name, `default`, or holds a
/// slash, which `-L` would read as a path to another server's socket.
function privateServer(server: string): string {
  if (server === "" || server === "default" || server.includes("/")) {
    throw new Error(`a test's tmux server needs a name of its own, not ${JSON.stringify(server)}`);
  }
  return server;
}

// tmux's own options that take a value.
const TMUX_VALUE_OPTIONS = "cfLST";

/// The index of tmux's command in `args`, past tmux's own options and their
/// values, read by tmux's option rules: each letter of a cluster in turn,
/// and a letter that takes a value takes the rest of the cluster, or the next
/// word when it ends the cluster, so `-fList.conf` is one option with its
/// value and `-uf /dev/null -L x` reaches `-L`. A server option, `-L` or
/// `-S`, is refused: the server comes only from the helper's own `-L`. Every
/// word up to the command must be plain text.
function commandIndex(args: readonly (string | ShellWord)[]): number {
  let index = 0;
  while (index < args.length) {
    const arg = args[index];
    if (typeof arg !== "string") throw new Error("a shell word may only follow tmux's command");
    if (arg === "--") return index + 1;
    if (!arg.startsWith("-") || arg === "-") return index;
    index += 1;
    for (let at = 1; at < arg.length; at += 1) {
      const letter = arg[at];
      if (letter === "L" || letter === "S") {
        throw new Error(`a test names its tmux server with the server option, not with ${JSON.stringify(arg)}`);
      }
      if (!TMUX_VALUE_OPTIONS.includes(letter)) continue;
      if (at === arg.length - 1) {
        if (index < args.length && typeof args[index] !== "string") throw new Error("a shell word may only follow tmux's command");
        index += 1;
      }
      break;
    }
  }
  return index;
}

/// `args`, refused when an option before its command names a server
/// (`commandIndex`).
function commandArgs(args: readonly string[]): readonly string[] {
  commandIndex(args);
  return args;
}

/// `-L server` before `args`.
function tmuxServerArgs(args: readonly string[], server: string): string[] {
  return ["-L", privateServer(server), ...commandArgs(args)];
}

export type TmuxRunOptions = ExecFileSyncOptions & { server?: string };

/// Runs tmux with `args` on `server`, this process's by default, and returns
/// what `execFileSync` returns for `options`.
export function tmux(args: readonly string[], options: TmuxRunOptions & { encoding: BufferEncoding }): string;
export function tmux(args: readonly string[], options?: TmuxRunOptions): Buffer;
export function tmux(args: readonly string[], options: TmuxRunOptions = {}): string | Buffer {
  const { server = TEST_TMUX_SERVER, ...rest } = options;
  return execFileSync("tmux", tmuxServerArgs(args, server), rest.env ? { ...rest, env: plainEnv(rest.env) } : rest);
}

/// The exit status of tmux with `args` on `server`, or null when it did not
/// exit, such as when tmux is missing.
export function tmuxStatus(args: readonly string[], options: SpawnSyncOptions & { server?: string } = {}): number | null {
  const { server = TEST_TMUX_SERVER, ...rest } = options;
  return spawnSync("tmux", tmuxServerArgs(args, server), rest.env ? { ...rest, env: plainEnv(rest.env) } : rest).status;
}

/// `tmux -L server args...` as an argv, for a spawn such as a client that
/// attaches to a session.
export function tmuxArgv(args: readonly string[], server: string = TEST_TMUX_SERVER): string[] {
  return ["tmux", ...tmuxServerArgs(args, server)];
}

/// A word of a shell command line that the shell reads as written, such as
/// `"$target"` or a caller's keys for send-keys. It may only follow tmux's
/// command, where an option is the command's own.
export type ShellWord = { readonly shell: string };

export function shellWord(shell: string): ShellWord {
  return { shell };
}

/// `tmux -L 'server' args...` as one shell command line, each argument quoted
/// but a `shellWord`. The words up to the command are plain, and none names a
/// server (`commandIndex`), so no word the shell expands can name one either.
export function tmuxShellCommand(args: readonly (string | ShellWord)[], server: string = TEST_TMUX_SERVER): string {
  const command = args[commandIndex(args)];
  if (typeof command !== "string") throw new Error("a tmux shell command needs its command as a plain word");
  const words = args.map((arg) => (typeof arg === "string" ? shellQuote(arg) : arg.shell));
  return ["tmux", "-L", shellQuote(privateServer(server)), ...words].join(" ");
}

const TMUX_RAW_PASTE_FLAGS = (() => {
  try {
    const version = execFileSync("tmux", ["-V"], { encoding: "utf8" })
      .trim()
      .match(/^tmux (\d+)\.(\d+)/);
    if (!version) return [] as const;
    const major = Number(version[1]);
    const minor = Number(version[2]);
    return major > 3 || (major === 3 && minor >= 7) ? (["-S"] as const) : [];
  } catch {
    return [] as const;
  }
})();

export function tmuxRawPasteFlags(): readonly string[] {
  return TMUX_RAW_PASTE_FLAGS;
}

/// Whether tmux's error says that the server it was asked about does not run:
/// its socket refuses the connection or is not there. A test's server exits
/// once its last session ends.
export function tmuxReportsServerGone(stderr: string): boolean {
  return /^no server running on |^error connecting to .* \((?:No such file or directory|Connection refused)\)$/m.test(stderr);
}

const PANE_STATUS_FORMAT =
  "#{pane_id}:#{pane_dead}:#{pane_dead_status}:#{pane_dead_signal}:#{pane_dead_time}:#{pid}";

/// What tmux answered for `PANE_STATUS_FORMAT`, or the error it printed.
export type PaneStatusReply = { output: string } | { error: string };

/// The session's tmux server PID when a Linux tmux pane is marked dead after
/// PTY EOF but has no reaped exit status, signal, or exit time yet (as when
/// tmux < 3.6 with libutempter loses SIGCHLD during utmp removal,
/// tmux/tmux#4559), or null otherwise.
export function unreapedDeadPaneServerPid(
  reply: PaneStatusReply,
  expectedServerPid: number | null,
  selfPid: number,
  platform: string,
): number | null {
  if (platform !== "linux" || "error" in reply) return null;
  if (
    expectedServerPid === null ||
    !Number.isSafeInteger(expectedServerPid) ||
    expectedServerPid <= 1 ||
    expectedServerPid === selfPid
  ) {
    return null;
  }
  const parts = reply.output.trim().split(":");
  if (parts.length !== 6) return null;
  const [paneId, dead, status, signal, deadTime, rawPid] = parts;
  if (
    !/^%\d+$/.test(paneId) ||
    dead !== "1" ||
    status !== "" ||
    signal !== "" ||
    deadTime !== "" ||
    rawPid !== String(expectedServerPid)
  ) {
    return null;
  }
  return expectedServerPid;
}

/// Whether the pane at `target` is dead, and its command's exit status when
/// known, from tmux's `reply`. A pane whose session or whole server is gone
/// is dead, with `recordedStatus()`, the status the observer wrote. Any other
/// tmux error throws: it says nothing about the pane, so it must not read as
/// an exit.
export function paneStatusFromTmux(
  target: string,
  reply: PaneStatusReply,
  recordedStatus: () => number | null,
): { dead: boolean; status: number | null } {
  if ("error" in reply) {
    if (!tmuxReportsServerGone(reply.error)) throw new Error(`tmux could not report pane ${target}: ${reply.error}`);
    return { dead: true, status: recordedStatus() };
  }
  const [paneId, dead, status] = reply.output.trim().split(":");
  // display-message exits 0 for a target it cannot find, with no pane_id.
  if (!paneId) return { dead: true, status: recordedStatus() };
  const parsed = status && status.length > 0 ? parseInt(status, 10) : null;
  const parsedStatus = parsed !== null &&
      Number.isSafeInteger(parsed) && parsed >= 0 && parsed <= 255
    ? parsed
    : null;
  return {
    dead: dead === "1",
    status: dead === "1" && parsedStatus === null
      ? recordedStatus()
      : parsedStatus,
  };
}

export function paneExitMatches(
  pane: { dead: boolean; status: number | null },
  expectedStatus: number,
): boolean {
  return pane.dead && pane.status === expectedStatus;
}

export function isVolatileTokenStatusRow(line: string): boolean {
  return /^\s*(?:(?:\d+s|\d+m \d+s|\d+h \d{2}m) )?\(↑\d+(?:\.\d+)?k? ↓\d+(?:\.\d+)?k?\)$/.test(
    line,
  );
}

/// A process tool, such as ps, pgrep or lsof, that failed in a way that says
/// nothing about the process, such as a missing tool or exit status 2. A
/// caller must not read that as "no process", because a check that must
/// fail would then pass at once.
export class ProcessToolFailed extends Error {}

/// A process tool that did not answer: its deadline ended it, or a signal did.
export class ProcessToolDidNotAnswer extends ProcessToolFailed {}

/// One run of a process tool, from Bun.spawnSync or node's spawnSync.
type ToolRun = {
  exitCode?: number | null;
  signalCode?: string | null;
  exitedDueToTimeout?: boolean;
  status?: number | null;
  signal?: string | null;
  error?: Error;
};

/// `run` when the tool answered with 0 or 1: pgrep's 1 for no match and
/// ps's 1 for no such process keep their meaning. Throws
/// ProcessToolDidNotAnswer, naming `label`, when it timed out or a signal
/// ended it, and ProcessToolFailed for any other failure, such as a missing
/// tool or exit status 2, which say nothing about the process either. The
/// timeout is checked first: a tool that its deadline's SIGTERM makes exit
/// 1 did not answer. Bun.spawnSync then gives exitCode 1 and
/// exitedDueToTimeout, and node's spawnSync gives status 1 and ETIMEDOUT.
/// The run's own error, if any, is the cause.
export function answeredToolRun<T extends ToolRun>(run: T, label: string): T {
  const failure = (run.error as NodeJS.ErrnoException | undefined)?.code;
  const signal = run.signalCode ?? run.signal ?? null;
  const status = "exitCode" in run ? run.exitCode : run.status;
  if (failure === "ETIMEDOUT" || run.exitedDueToTimeout) {
    throw new ProcessToolDidNotAnswer(`${label} did not answer: ETIMEDOUT`, { cause: run.error });
  }
  if (signal || (!failure && (status === null || status === undefined))) {
    throw new ProcessToolDidNotAnswer(`${label} did not answer: ${signal ? `ended by ${signal}` : "no exit status"}`, { cause: run.error });
  }
  if (failure || (status !== 0 && status !== 1)) {
    throw new ProcessToolFailed(`${label} failed: ${failure ?? `exit status ${status}`}`, { cause: run.error });
  }
  return run;
}

/// For an execFileSync whose catch reads a failed run as "nothing found":
/// returns only for the tool's own "nothing found", exit status 1, so the
/// catch keeps its meaning. Throws ProcessToolDidNotAnswer when the run
/// timed out (ETIMEDOUT) or a signal ended it, also when the tool exited 1
/// on its deadline's SIGTERM, and ProcessToolFailed for any other failure,
/// such as a missing tool (ENOENT) or exit status 2. Each keeps `error` as
/// its cause.
export function rethrowUnlessNothingFound(error: unknown, label: string): void {
  const { status, code, signal } = (error ?? {}) as { status?: number | null; code?: string; signal?: string | null };
  if (code === "ETIMEDOUT" || signal) {
    throw new ProcessToolDidNotAnswer(`${label} did not answer: ${code === "ETIMEDOUT" ? "ETIMEDOUT" : `ended by ${signal}`}`, { cause: error });
  }
  if (status === 1 && code === undefined) return;
  throw new ProcessToolFailed(`${label} failed: ${code ?? `exit status ${status}`}`, { cause: error });
}

/// Pure: whether the state letters `ps -o stat=` shows for a process say it
/// still runs. "" is no process. A zombie (`Z`) has ended, and so has a
/// process its parent is reaping now (`X`, or `x` on Linux 2.6.33 to 3.13),
/// which Linux shows for a moment after `Z`, so a check that took only `Z`
/// could see an ended process run again. fx reads the same letters
/// (`process_tree.zig` `linuxStateHasExited`).
export function psStateRuns(state: string): boolean {
  const letters = state.trim();
  return letters.length > 0 && !"ZXx".includes(letters[0]!);
}

/// Whether `pid` still runs, by its `ps -o stat=` state (`psStateRuns`): a
/// process that ended but that no parent reaped yet counts as ended. Throws,
/// as `answeredToolRun` does, when `ps` does not answer. It takes only the
/// pid, so it can be a callback, as in `pids.filter(processRuns)`.
export function processRuns(pid: number): boolean {
  return processRunsBy("ps", pid);
}

/// `processRuns`, asking the `ps` at `ps`, for a test that plants one.
export function processRunsBy(ps: string, pid: number): boolean {
  const run = answeredToolRun(spawnSync(ps, ["-o", "stat=", "-p", String(pid)], { encoding: "utf8", timeout: 10_000 }), `ps -o stat= -p ${pid}`);
  return psStateRuns(run.stdout ?? "");
}

export function parseSingleChildPid(output: string, parentPid: number): number {
  const lines = output.trim().length === 0 ? [] : output.trim().split(/\s+/);
  if (lines.length !== 1) {
    throw new Error(
      `tmux pane process ${parentPid} has ${lines.length} direct children`,
    );
  }
  const pid = Number.parseInt(lines[0]!, 10);
  if (!Number.isSafeInteger(pid) || pid <= 0) {
    throw new Error(`invalid child PID for tmux pane process ${parentPid}`);
  }
  return pid;
}

/// A process's whole command line. `-ww` keeps ps from cutting it to a
/// terminal's width when its output is not a terminal.
function processCommandLine(pid: number): string {
  try {
    return execFileSync("ps", ["-ww", "-o", "args=", "-p", String(pid)], {
      encoding: "utf8",
      stdio: ["ignore", "pipe", "pipe"],
      timeout: 10_000,
    });
  } catch (error) {
    // ps exits 1 for a process that is gone; any other failure throws.
    rethrowUnlessNothingFound(error, `ps -ww -o args= -p ${pid}`);
    return "";
  }
}

export function buildObservedCommand(
  command: string,
  stderrPath: string | undefined,
  exitStatusPath: string,
  cwd: string,
): string {
  const childCommand = stderrPath
    ? `/bin/sh -c ${shellQuote(`exec ${command} 2>${shellQuote(stderrPath)}`)}`
    : command;
  const changeDirectory = `cd -- ${shellQuote(resolve(cwd))}${stderrPath ? ` 2>${shellQuote(stderrPath)}` : ""}`;
  const observer = `/bin/sh -c ${shellQuote([
    `if ${changeDirectory}; then ${childCommand}; status=$?; else status=125; fi`,
    `printf '%s\\n' \"$status\" > ${shellQuote(exitStatusPath)}`,
    'exit "$status"',
  ].join("; "))}`;
  return stderrPath ? `${observer} 2>/dev/null` : observer;
}

export function isComposerLine(line: string): boolean {
  return COMPOSER_LINE.test(line);
}

export function isEmptyComposerLine(line: string): boolean {
  return isComposerLine(line) && line.trim().length === 1;
}

export function composerContains(pane: string, text: string): boolean {
  return pane.split("\n").some((line) => isComposerLine(line) && line.includes(text));
}

export function hasEmptyComposer(pane: string): boolean {
  return pane.split("\n").some(isEmptyComposerLine);
}

const LIVE_TURN_STATUS_ROW =
  /^(?:•\s+|\s*)(?:Working|Thinking|Generating|Running|Compacting \d+%|Stopping compaction)(?: \(|…|[ \t]*$)/m;
// The row of a prompt or a turn that waits to start: Working with its seconds from Enter, whatever fx waits for
// (`waitingProjection` in src/core/output/activity_status.zig).
const LIVE_WAIT_ROW = /^(?:•\s+|\s*)Working \((?:\d+h)?(?:\d+m)?\d+s\)[ \t]*$/m;
// Fixed-prefix recovery statuses from `src/core/recovery/recovery.zig`.
const LIVE_TURN_RECOVERY_ROWS = [
  /^(?:•\s+|\s*)(?:Conversation too long ·(?:\s+(?:compacting|retrying)|[ \t]*$)|Resuming the interrupted\b|Signed in · retrying\b|Retrying (?:· retrying\b|\(try \d+\))|Retrying without the effort\b|Blocked by the content filter(?:\s+·|[ \t]*$)|(?:Offline|Connection lost|Unreadable reply|Gateway error|Rate limited) · retrying\b|Gateway refused the login ·(?:\s+retrying|[ \t]*$)|(?:Connecting|Sending|Waiting for reply) \(\d+(?:s|m(?: \d+s)?|h(?: \d+m)?)\)(?:\s+·(?:\s+try\b|[ \t]*$)|[ \t]*$))/m,
  /^⚠ (?:(?:Offline|Connection lost|Unreadable reply|Gateway error|Rate limited|Conversation too long|Retrying) · in(?:\s+\d+|[ \t]*$)|Gateway refused the login ·(?: in(?:\s+\d+|[ \t]*$)|[ \t]*$)|Sign-in expired · waiting\b)/m,
];

// The cause-text rules read only the status row just above the composer box, never transcript reply text. fx wraps that row to at most `max_static_status_activity_rows` lines (src/ui/footer/render_input.zig).
const MAX_STATUS_ROW_LINES = 3;
// A steering message that waits for the next turn boundary sits between the status row and the composer (src/ui/footer/input_presentation.zig).
const STEERING_BANNER_LINE = /^┋(?: |$)/;
// Live endings of a `Failure.cause_text` row, from `waitingStatus` and `retryingStatus` in src/core/recovery/recovery.zig.
const LIVE_CAUSE_ROW_ENDINGS = [
  /· in \d+/,
  /\bin \d+(?:s|m(?: \d+s)?|h(?: \d+m)?) \(try \d+\)/,
  /· retrying \(try \d+\)/,
  /· try \d+/,
];
// A single-row retrying clip drops its end, so only the start of the expired-wait cause shows (`expiredWaitCause` in src/core/agent/stream_provider.zig).
const LIVE_EXPIRED_WAIT_START = /^(?:• |  )[A-Za-z][A-Za-z0-9_-]* did not send a(?:\s*first|\.\.\.|\s*$)/;
// Rows that end the turn: the expired-wait diagnostic and the stopped row.
const TERMINAL_CAUSE_ROW = /\bin settings\b|stopped after \d+ attempt/;

function statusRowAboveComposer(pane: string): string[] {
  const lines = pane.split("\n");
  let composerTop = -1;
  for (let i = lines.length - 1; i >= 0; i -= 1) {
    if (isComposerLine(lines[i]!)) {
      composerTop = i;
      while (composerTop > 0 && isComposerLine(lines[composerTop - 1]!)) {
        composerTop -= 1;
      }
      break;
    }
  }
  let end = composerTop - 1;
  while (end >= 0) {
    while (end >= 0 && lines[end]!.trim().length === 0) {
      end -= 1;
    }
    if (end < 0) return [];
    let start = end;
    while (start > 0 && lines[start - 1]!.trim().length > 0) {
      start -= 1;
    }
    let rowEnd = end;
    while (rowEnd >= start && STEERING_BANNER_LINE.test(lines[rowEnd]!)) {
      rowEnd -= 1;
    }
    if (rowEnd < start) {
      end = start - 1;
      continue;
    }
    if (rowEnd - start + 1 > MAX_STATUS_ROW_LINES) return [];
    return lines.slice(start, rowEnd + 1);
  }
  return [];
}

function isLiveCauseStatusRow(row: string[]): boolean {
  const first = row[0];
  if (first === undefined || !/^(?:⚠ |• |  )/.test(first)) return false;
  // fx breaks a wrapped row at a space, or inside a word wider than the row, so read each break both ways.
  let joined = [first];
  for (const line of row.slice(1)) {
    const continuation = line.replace(/^  /, "");
    joined = joined.flatMap((text) => [`${text} ${continuation}`, text + continuation]);
  }
  if (joined.some((text) => TERMINAL_CAUSE_ROW.test(text))) return false;
  return joined.some(
    (text) => LIVE_EXPIRED_WAIT_START.test(text) || LIVE_CAUSE_ROW_ENDINGS.some((ending) => ending.test(text)),
  );
}

/** The pane shows no running turn: none of the live turn, wait, compaction, or retry activity rows remain. A reply's last line can show before its turn ends, so a reply marker alone does not mean the turn is over or saved. Post-turn rows such as `• Waiting on N subagents ...`, `● Running <command>`, and completed `Ran ...` / `(↑... ↓...)` lines do not block settling. */
export function turnSettled(pane: string): boolean {
  if (
    LIVE_TURN_STATUS_ROW.test(pane) ||
    LIVE_WAIT_ROW.test(pane) ||
    LIVE_TURN_RECOVERY_ROWS.some((pattern) => pattern.test(pane))
  ) {
    return false;
  }
  return !isLiveCauseStatusRow(statusRowAboveComposer(pane));
}

/** The activity row of a turn that runs tools, such as `• Running (4s)`. */
export const RUNNING_ROW = /^[• ] ?Running \(/m;

/** Each tool group's header and child rows on a pane, in pane order. */
export function toolRowLines(pane: string): string[] {
  return pane.split("\n").map((line) => line.trimEnd()).filter((line) => /^[●├└] /.test(line));
}

export function fakeGatewaySse(events: object[]) {
  return new Response(
    `${events.map((event) => `data: ${JSON.stringify(event)}\n\n`).join("")}data: [DONE]\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

export function fakeGatewayToolCall(
  id: string,
  name: string,
  input: object,
) {
  return fakeGatewaySse([
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

export function fakeShellRun(
  id: string,
  command: string,
  options: Record<string, unknown> = {},
) {
  return fakeGatewayToolCall(id, "shell", {
    request: {
      yield_time_ms: 30_000,
      ...options,
      action: "run",
      command,
    },
  });
}

// Marks a fake review decision that fx will hold, without reading its stream.
const HELD_REVIEW_HEADER = "x-fake-review-held";

// A caution without `evidence` reaches fx as an unproven caution, which fx
// clears. Use fakeGatewayHeldDecision for a review that must hold the action.
export function fakeGatewayPermissionDecision(
  decision: "clear" | "caution" = "clear",
  toolCallId = "permission_decision_1",
  rationale = "test fixture",
  evidence?: string,
  category: "prompt_injection" | "system_harm" = "system_harm",
) {
  const response = fakeGatewayToolCall(toolCallId, "permission_decision", {
    risk: decision === "clear" ? "low" : "high",
    decision,
    rationale,
    ...(evidence === undefined ? {} : { category, evidence }),
  });
  if (decision === "caution" && evidence !== undefined) response.headers.set(HELD_REVIEW_HEADER, "1");
  return response;
}

// fx holds an action only when the review names a harm and quotes evidence
// found in the pending action, so this answers with a system-harm caution
// that quotes the action line of the review request it receives.
export function fakeGatewayHeldDecision(
  toolCallId = "permission_decision_1",
  rationale = "test fixture",
) {
  return (body: string) =>
    fakeGatewayPermissionDecision("caution", toolCallId, rationale, reviewedActionEvidence(body));
}

// fx confirms a held decision with a second, identical review request. A fake
// reviewer answers that confirmation the way it answered the first request,
// and only that one request, so format and transport retries still take the
// next queued answer.
export function confirmationReplay() {
  let held: { body: string; response: Response } | undefined;
  return {
    replay(body: string): Response | undefined {
      if (held?.body !== body) return undefined;
      const { response } = held;
      held = undefined;
      return response;
    },
    record(body: string, response: Response): Response {
      held = response.headers.has(HELD_REVIEW_HEADER) ? { body, response: response.clone() } : undefined;
      return response;
    },
  };
}

export function reviewedActionEvidence(body: string): string {
  const texts: string[] = [];
  const collect = (value: unknown) => {
    if (typeof value === "string") texts.push(value);
    else if (Array.isArray(value)) value.forEach(collect);
    else if (value && typeof value === "object") Object.values(value).forEach(collect);
  };
  collect(JSON.parse(body));
  const reviewData = texts.find((text) => text.includes("<review_data"));
  if (!reviewData) throw new Error("review request has no review_data block");
  const action = reviewData.slice(reviewData.lastIndexOf("\naction: "));
  const line = action.split("\n").find((entry) => /^(command|arguments_json|path): /.test(entry));
  if (!line) throw new Error("review request has no reviewed action line");
  return line
    .slice(line.indexOf(": ") + 2)
    .replaceAll("&lt;", "<")
    .replaceAll("&gt;", ">")
    .replaceAll("&amp;", "&")
    .slice(0, 160);
}

export function fakeGatewaySerializedToolCall(
  id: string,
  name: string,
  input: string,
  assistantText?: string,
) {
  return fakeGatewaySse([
    ...(assistantText
      ? [{ type: "text-delta", id: "answer_1", delta: assistantText }]
      : []),
    {
      type: "tool-call",
      toolCallId: id,
      toolName: name,
      input,
    },
    {
      type: "finish",
      finishReason: { unified: "tool-calls", raw: "tool-calls" },
    },
  ]);
}

export function fakeGatewayFinalText(text: string) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 3 },
        outputTokens: { total: 5 },
      },
    },
  ]);
}

// A reply whose finish event carries AI Gateway's routing, as
// `providerMetadata.gateway.routing`.
export function fakeGatewayRoutedFinalText(text: string, routing: object) {
  return fakeGatewaySse([
    { type: "text-delta", id: "answer_1", delta: text },
    {
      type: "finish",
      finishReason: { unified: "stop", raw: "stop" },
      usage: {
        inputTokens: { total: 3 },
        outputTokens: { total: 5 },
      },
      providerMetadata: { gateway: { routing } },
    },
  ]);
}

// The routing of a Token Pass model's reply that the team's Token Pass paid for.
export const tokenPassServedRouting = {
  originalModelId: "deepseek/deepseek-v4.1-flash",
  resolvedProvider: "token-pass",
  canonicalSlug: "deepseek/deepseek-v4.1-flash",
  finalProvider: "token-pass",
};

// The routing of a Token Pass model's reply that AI Gateway credit paid for,
// because the team's Token Pass is used up for now: AI Gateway skipped the
// Token Pass provider and served the model from another one.
export const tokenPassUsedUpRouting = {
  originalModelId: "deepseek/deepseek-v4.1-flash",
  resolvedProvider: "deepseek",
  canonicalSlug: "deepseek/deepseek-v4.1-flash",
  finalProvider: "deepseek",
  skippedProviderAttempts: [
    { credentialType: "system", provider: "token-pass", reason: "token_pass_exhausted" },
  ],
};

export function heldFakeGatewayFinalText() {
  const encoder = new TextEncoder();
  let controller: ReadableStreamDefaultController<Uint8Array> | undefined;
  let closed = false;
  let timer: ReturnType<typeof setInterval> | undefined;
  let response: Response | undefined;
  let pendingText: string | undefined;
  // Parts sent before fx opened the stream, in order.
  const pendingParts: string[] = [];

  const stopTimer = () => {
    if (timer) clearInterval(timer);
    timer = undefined;
  };
  const close = () => {
    if (closed) return;
    closed = true;
    stopTimer();
    try {
      controller?.close();
    } catch {
      // Stream already closed concurrently (for example when the server stops).
    }
  };
  const enqueue = (target: ReadableStreamDefaultController<Uint8Array>, chunk: Uint8Array) => {
    if (closed) return;
    try {
      target.enqueue(chunk);
    } catch {
      // Stream closed concurrently; stop the keep-alive timer so it cannot leak.
      closed = true;
      stopTimer();
    }
  };
  const finish = (text: string) => {
    if (closed) return;
    if (!controller) {
      pendingText = text;
      return;
    }
    stopTimer();
    enqueue(controller, encoder.encode(
      `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n` +
        `data: ${JSON.stringify({
          type: "finish",
          finishReason: { unified: "stop", raw: "stop" },
          usage: {
            inputTokens: { total: 3 },
            outputTokens: { total: 5 },
          },
        })}\n\ndata: [DONE]\n\n`,
    ));
    close();
  };
  // Streams `text` as one more piece of the reply and keeps the rest held.
  const send = (text: string) => {
    if (closed) return;
    const frame = `data: ${JSON.stringify({ type: "text-delta", id: "answer_1", delta: text })}\n\n`;
    if (!controller) {
      pendingParts.push(frame);
      return;
    }
    enqueue(controller, encoder.encode(frame));
  };
  const createResponse = () => new Response(
    new ReadableStream<Uint8Array>({
      start(value) {
        controller = value;
        if (closed) {
          value.close();
          return;
        }
        const keepAlive = () => {
          enqueue(value, encoder.encode(": hold-response\n\n"));
        };
        keepAlive();
        if (!closed) timer = setInterval(keepAlive, 50);
        for (const frame of pendingParts.splice(0)) enqueue(value, encoder.encode(frame));
        if (pendingText !== undefined) finish(pendingText);
      },
      cancel() {
        closed = true;
        stopTimer();
      },
    }),
    { headers: { "content-type": "text/event-stream" } },
  );
  return {
    get response() {
      response ??= createResponse();
      return response;
    },
    send,
    release: finish,
    dispose: close,
  };
}

export type FakeGatewayResponse =
  | Response
  | ((body: string) => Response | Promise<Response>);

// A title response can also read the request's headers, such as the bearer
// token fx sent, to answer like a gateway that rejects a stale one.
export type FakeGatewayTitleResponse =
  | Response
  | ((body: string, headers: Headers) => Response | Promise<Response>);

export type FakeGatewayModel = {
  id: string;
  type?: string;
  // AI Gateway marks a model the team's Token Pass pays for, only for a team
  // with an active pass.
  token_pass?: boolean;
  owned_by?: string;
  released?: number;
  tags?: string[];
  context_window?: number;
  max_tokens?: number;
  pricing?: Record<string, unknown>;
  reasoning_options?: Array<{
    type: string;
    values?: string[];
    [key: string]: unknown;
  }>;
  fast_options?: Array<{
    type: string;
    [key: string]: unknown;
  }>;
  fast_variant_of?: string;
};

export type FakeGatewayModelRequest = {
  headers: Headers;
  url: string;
};

export type FakeGatewayOptions = {
  models?:
    | FakeGatewayModel[]
    | ((request: Request) =>
      | FakeGatewayModel[]
      | Response
      | Promise<FakeGatewayModel[] | Response>);
  classifierDecision?: "clear" | "caution";
  classifierResponses?: FakeGatewayResponse[];
  titleResponses?: FakeGatewayTitleResponse[];
  // Answers usage GETs (`/v1/report`, `/ai-gateway/usage-report`, ChatGPT's
  // `/backend-api/wham/...`, Grok's `/billing` and `/settings`); see
  // usage-fakes.ts. Null falls through to the routes below.
  usage?: (url: URL, request: Request) => Response | null | Promise<Response | null>;
};

// Session title generation calls carry this instruction regardless of the
// provider protocol. Fake servers route them to their own channel so they
// never consume queued completion responses; the default is a finish-only
// stream so the call completes without text deltas (which would pollute
// SSE trace assertions) and without a usable title, leaving the locally
// derived title in place for tests that do not opt in.
export const TITLE_GENERATION_MARKER = "Generate a short title";

export function fakeGatewayTitleDefault() {
  return fakeGatewaySse([{
    type: "finish",
    finishReason: { unified: "stop", raw: "stop" },
    usage: { inputTokens: { total: 2 }, outputTokens: { total: 0 } },
  }]);
}

// Finish-only Responses-protocol stream for title generation side calls at
// Codex/Grok fake servers: completes without text deltas and without usable
// title content, leaving the locally derived session title in place.
export function fakeResponsesTitleDefault() {
  return new Response(
    'data: {"type":"response.completed","response":{"status":"completed","usage":{"input_tokens":2,"output_tokens":0}}}\n\n',
    { headers: { "content-type": "text/event-stream" } },
  );
}

function serveFakeGateway(
  nextCompletion: (body: string) => Response | Promise<Response>,
  options: FakeGatewayOptions,
) {
  const requests: Array<{ body: string; headers: Headers }> = [];
  const classifierRequests: Array<{ body: string; headers: Headers }> = [];
  // fx's second, identical review of a held action, kept apart so
  // classifierRequests counts one entry per review.
  const confirmationRequests: Array<{ body: string; headers: Headers }> = [];
  const evaluationRequests: Array<{ body: string; headers: Headers }> = [];
  const classifierResponses = [...(options.classifierResponses ?? [])];
  const confirmations = confirmationReplay();
  const titleRequests: Array<{ body: string; headers: Headers }> = [];
  const titleResponses = [...(options.titleResponses ?? [])];
  const modelRequests: FakeGatewayModelRequest[] = [];
  // The client port of each completion request. Requests on one TCP
  // connection share its port, so the distinct ports count the connections
  // that carried completions.
  const completionPorts = new Set<number>();
  // The replies still out, each with a way to end it. `stop()` ends them, so a
  // reply the test held and never released does not stay parked (RULES.md D7).
  // A reply leaves the set as soon as it settles, so finished replies are not kept.
  const pending = new Set<() => void>();
  const handle = async (req: Request): Promise<Response> => {
    if (new URL(req.url).pathname === "/coding-agent/v1/models") {
      modelRequests.push({ headers: new Headers(req.headers), url: req.url });
      const models = typeof options.models === "function"
        ? await options.models(req)
        : options.models;
      if (models instanceof Response) return models;
      return Response.json({
        data: models ?? [{
          id: FAKE_GATEWAY_MODEL,
          type: "language",
          tags: ["tool-use"],
        }],
      });
    }
    if (req.method === "GET" && options.usage) {
      const answer = await options.usage(new URL(req.url), req);
      if (answer) return answer;
    }
    if (
      req.method === "POST" &&
      new URL(req.url).pathname === "/v4/ai/evaluation-model"
    ) {
      evaluationRequests.push({
        body: await req.text(),
        headers: new Headers(req.headers),
      });
      // Record and reject stray calls so they never fall through to nextCompletion or return a fake clear.
      return new Response("not found", { status: 404 });
    }
    if (req.method !== "POST") return new Response("not found", { status: 404 });
    const body = await req.text();
    const headers = new Headers(req.headers);
    if (body.includes("\"permission_decision\"")) {
      const confirmation = confirmations.replay(body);
      if (confirmation) {
        confirmationRequests.push({ body, headers });
        return confirmation;
      }
      classifierRequests.push({ body, headers });
      const next = classifierResponses.shift();
      const response = next
        ? typeof next === "function" ? await next(body) : next
        : options.classifierDecision === "caution"
          ? fakeGatewayHeldDecision()(body)
          : fakeGatewayPermissionDecision("clear");
      return confirmations.record(body, response);
    }
    if (body.includes(TITLE_GENERATION_MARKER)) {
      titleRequests.push({ body, headers });
      const next = titleResponses.shift();
      if (next) return typeof next === "function" ? await next(body, headers) : next;
      return fakeGatewayTitleDefault();
    }
    requests.push({ body, headers });
    const port = server.requestIP(req)?.port;
    if (port !== undefined) completionPorts.add(port);
    return nextCompletion(body);
  };
  const server = Bun.serve({
    port: 0,
    idleTimeout: 0,
    fetch: (req) => untilStopped(pending, handle(req), "fake gateway stopped"),
  });
  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    chatUrl: `http://127.0.0.1:${server.port}/v4/ai/language-model`,
    requests,
    classifierRequests,
    confirmationRequests,
    evaluationRequests,
    titleRequests,
    modelRequests,
    requestCount() {
      return requests.length;
    },
    // How many TCP connections carried the completion requests.
    completionConnectionCount() {
      return completionPorts.size;
    },
    // How many replies are still out: held by a test, or not sent yet.
    heldReplyCount() {
      return pending.size;
    },
    // `server.stop(true)` closes every connection at once, so fx sees a closed
    // connection as before, and the replies ended here go nowhere.
    stop() {
      server.stop(true);
      endPending(pending);
    },
  };
}

export function startFakeGateway(
  responses: FakeGatewayResponse[],
  options: FakeGatewayOptions = {},
) {
  return serveFakeGateway(async (body) => {
    const next = responses.shift();
    if (!next) {
      return new Response("unexpected request", { status: 500 });
    }
    return typeof next === "function" ? await next(body) : next;
  }, options);
}

// The Token Pass models of a coding-agent catalog as AI Gateway sends them: a
// team with an active pass gets `token_pass: true` on each, and any other team
// gets the same models without the mark.
export function tokenPassCatalog(hasPass: boolean): FakeGatewayModel[] {
  return [
    { id: FAKE_GATEWAY_MODEL, type: "language", tags: ["tool-use"] },
    ...["moonshotai/kimi-k3", "zai/glm-5.3", "zai/glm-5.3-flash", "deepseek/deepseek-v4.1-flash"].map((id) => ({
      id,
      type: "language",
      tags: ["tool-use"],
      ...(hasPass ? { token_pass: true } : {}),
    })),
  ];
}

// fx asks AI Gateway's credits endpoint whether the team has Token Pass. With
// no fake gateway, that request would reach the real AI Gateway, so it goes to
// a closed loopback port, where it fails at once.
export function localCreditsEnv(env: Record<string, string | undefined>): Record<string, string | undefined> {
  if (env.FX_GATEWAY_BASE_URL || env.FX_TEST_GATEWAY_CREDITS_URL) return env;
  return { ...env, FX_TEST_GATEWAY_CREDITS_URL: "http://127.0.0.1:9/coding-agent/v1/credits" };
}

// Same server and classifier handling as startFakeGateway, but every
// completion request is answered by the supplied callback instead of a
// finite queue. For suites that replay one response indefinitely or switch
// on their own state.
export function startDynamicFakeGateway(
  response: (body: string) => Response | Promise<Response>,
  options: FakeGatewayOptions = {},
) {
  return serveFakeGateway(response, options);
}

// Serves a fake update channel whose "new" artifact is a wrapper script that
// logs its argv to argvLogPath and execs the real FX_BIN, so upgrade relaunch
// tests can drive the handoff without shipping a second binary. The relaunched
// fx, which the fake upgrade installs, runs with `relaunchEnv`'s variables,
// such as its own FX_RECORD tape. Each dev revision's wrapper names its
// revision in a comment, and `setRevision` publishes a newer dev build.
const UPGRADE_PLATFORMS = ["linux-aarch64", "linux-x86_64", "macos-aarch64", "macos-x86_64"] as const;
const ED25519_PKCS8_PREFIX = Buffer.from("302e020100300506032b657004220420", "hex");

function makeTestEd25519(byte: number) {
  const priv = createPrivateKey({ key: Buffer.concat([ED25519_PKCS8_PREFIX, Buffer.alloc(32, byte)]), format: "der", type: "pkcs8" });
  return { priv, hex: createPublicKey(priv).export({ format: "der", type: "spki" }).subarray(-32).toString("hex") };
}

export const TEST_UPGRADE_PUBKEYS = `${makeTestEd25519(1).hex},${makeTestEd25519(2).hex}`;

export function signUpgradeManifest(
  channel: "stable" | "dev",
  ref: string,
  version: string,
  build: number,
  digests: Record<string, string>,
  seedByte = channel === "stable" ? 1 : 2,
): { sums: Buffer; sig: Buffer } {
  const lines = [`# fx-checksums-v1 channel=${channel} ref=${ref} version=${version} build=${build}`];
  for (const p of UPGRADE_PLATFORMS) lines.push(`${digests[p] ?? "0".repeat(64)}  ${ref}/fx-${p}.tar.gz`);
  const sums = Buffer.from(`${lines.join("\n")}\n`, "utf8");
  return { sums, sig: cryptoSign(null, sums, makeTestEd25519(seedByte).priv) };
}

export function startUpgradeServer(
  root: string,
  argvLogPath: string,
  options: {
    stableVersion?: string;
    revision?: string;
    /** The dev release's build number in dev.json; defaults to 10_000_000, null omits it. */
    build?: number | null;
    relaunchEnv?: Record<string, string>;
    override?: (req: Request, path: string) => Response | null;
  } = {},
): {
  baseUrl: string;
  setRevision: (revision: string, build?: number | null) => void;
  /** How many times fx has read dev.json. */
  devChecks: () => number;
  requests: string[];
  stop: () => void;
} {
  const relaunchExports = Object.entries(options.relaunchEnv ?? {})
    .map(([name, value]) => {
      if (!/^[A-Z_][A-Z0-9_]*$/.test(name)) throw new Error(`relaunchEnv name ${name} is not a shell variable name`);
      return `export ${name}=${shellQuote(value)}\n`;
    })
    .join("");
  const archives = new Map<string, { archive: Buffer; checksum: string }>();
  const archiveFor = (revision: string) => {
    const built = archives.get(revision);
    if (built) return built;
    const artifactDir = join(root, `release-artifact-${revision}`);
    const archivePath = join(root, `fx-${revision}.tar.gz`);
    mkdirSync(artifactDir);
    const script = `#!/bin/sh
# fake fx release ${revision}
{
  printf '%s' "$0"
  for arg in "$@"; do
    printf '\\t%s' "$arg"
  done
  printf '\\n'
} >> ${shellQuote(argvLogPath)}
${relaunchExports}exec ${shellQuote(FX_BIN)} "$@"
`;
    writeFileSync(join(artifactDir, "fx"), script);
    chmodSync(join(artifactDir, "fx"), 0o755);
    const tar = Bun.spawnSync(["tar", "-czf", archivePath, "-C", artifactDir, "fx"]);
    if (tar.exitCode !== 0) throw new Error(tar.stderr.toString());
    const archive = readFileSync(archivePath);
    const entry = { archive, checksum: createHash("sha256").update(archive).digest("hex") };
    archives.set(revision, entry);
    return entry;
  };

  const platform = `${process.platform === "darwin" ? "macos" : "linux"}-${process.arch === "arm64" ? "aarch64" : "x86_64"}`;
  let revision = options.revision ?? "abcdef0123456789abcdef0123456789abcdef01";
  let build: number | null = options.build === undefined ? 10_000_000 : options.build;
  let devChecks = 0;
  const requests: string[] = [];
  const stableRevision = revision;
  archiveFor(revision);
  const stableVersion = options.stableVersion ?? "9.9.9";
  const stableArchiveRoute = `/v${stableVersion}/fx-${platform}.tar.gz`;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    fetch(request) {
      const path = new URL(request.url).pathname;
      requests.push(path);
      const custom = options.override?.(request, path);
      if (custom) return custom;
      const devArchiveRoute = `/dev/${revision}/fx-${platform}.tar.gz`;
      if (path === "/latest.txt") return new Response(`v${stableVersion}\n`);
      if (path === "/dev.json") {
        devChecks += 1;
        return Response.json(build === null ? { version: "9.9.9", commit: revision } : { version: "9.9.9", commit: revision, build });
      }
      if (path === `/v${stableVersion}/SHA256SUMS` || path === `/v${stableVersion}/SHA256SUMS.sig`) {
        const m = signUpgradeManifest("stable", `v${stableVersion}`, stableVersion, 0, { [platform]: archiveFor(stableRevision).checksum });
        return new Response(path.endsWith(".sig") ? m.sig : m.sums);
      }
      if (path === `/dev/${revision}/SHA256SUMS` || path === `/dev/${revision}/SHA256SUMS.sig`) {
        const m = signUpgradeManifest("dev", `dev/${revision}`, "9.9.9", build ?? 0, { [platform]: archiveFor(revision).checksum });
        return new Response(path.endsWith(".sig") ? m.sig : m.sums);
      }
      if (path === stableArchiveRoute) return new Response(archiveFor(stableRevision).archive);
      if (path === devArchiveRoute) return new Response(archiveFor(revision).archive);
      if (path === `${stableArchiveRoute}.sha256`) return new Response(`${archiveFor(stableRevision).checksum}\n`);
      if (path === `${devArchiveRoute}.sha256`) return new Response(`${archiveFor(revision).checksum}\n`);
      return new Response("not found", { status: 404 });
    },
  });
  return {
    baseUrl: `http://127.0.0.1:${server.port}`,
    setRevision: (next: string, nextBuild?: number | null) => {
      archiveFor(next);
      revision = next;
      build = nextBuild === undefined ? (build === null ? null : build + 1) : nextBuild;
    },
    devChecks: () => devChecks,
    requests,
    stop: () => server.stop(true),
  };
}

// Sessions that have not been killed. killLiveTmuxSessions ends them when the
// test run ends, even when a timed-out test's body is still waiting.
const liveSessions = new Set<TmuxSession>();
// Shared servers where TmuxSession.create disabled `exit-empty` so ending the
// last session never tears down the server out from under the next new-session.
// Re-armed in killLiveTmuxSessions, on process exit, and on SIGINT/SIGTERM so
// no idle server outlives the process (RULES D7).
const keepAliveServers = new Set<string>();
const TERMINATION_SIGNALS = ["SIGINT", "SIGTERM"] as const;
type TerminationSignal = (typeof TERMINATION_SIGNALS)[number];
let keepAliveExitHookRegistered = false;
let keepAliveSignalHooksRegistered = false;

function unregisterTerminationSignalHooks(): void {
  if (!keepAliveSignalHooksRegistered) return;
  keepAliveSignalHooksRegistered = false;
  for (const signal of TERMINATION_SIGNALS) {
    process.off(signal, onTerminationSignal);
  }
}

function rearmAllKeepAliveServers(): void {
  for (const name of [...keepAliveServers]) {
    rearmServerExitEmpty(name);
  }
  unregisterTerminationSignalHooks();
}

function onTerminationSignal(signal: TerminationSignal): void {
  rearmAllKeepAliveServers();
  if (process.listenerCount(signal) === 0) {
    process.kill(process.pid, signal);
  }
}

function trackKeepAliveServer(server: string): void {
  keepAliveServers.add(server);
  if (!keepAliveExitHookRegistered) {
    keepAliveExitHookRegistered = true;
    process.once("exit", rearmAllKeepAliveServers);
  }
  if (!keepAliveSignalHooksRegistered) {
    keepAliveSignalHooksRegistered = true;
    for (const signal of TERMINATION_SIGNALS) {
      // Prepend so onTerminationSignal runs while any caller process.once
      // listener is still registered and listenerCount(signal) sees it.
      process.prependListener(signal, onTerminationSignal);
    }
  }
}

function rearmServerExitEmpty(server: string): boolean {
  keepAliveServers.delete(server);
  let stillRunning = false;
  try {
    tmux(["set-option", "-s", "exit-empty", "on"], { ...TMUX_STOP_CALL_OPTIONS, server });
    stillRunning = true;
  } catch (err) {
    const stderr = String((err as { stderr?: unknown }).stderr ?? "");
    stillRunning = !tmuxReportsServerGone(stderr);
  }
  if (keepAliveServers.size === 0) {
    unregisterTerminationSignalHooks();
  }
  return stillRunning;
}

async function waitForServerExitOrSession(server: string): Promise<void> {
  const deadline = Date.now() + TMUX_SERVER_EXIT_WAIT_MS;
  while (Date.now() < deadline) {
    try {
      const listed = tmux(["list-sessions", "-F", "#{session_name}"], {
        ...TMUX_STOP_CALL_OPTIONS,
        encoding: "utf8",
        server,
      });
      if (listed.trim() !== "") return;
    } catch (err) {
      const stderr = String((err as { stderr?: unknown }).stderr ?? "");
      if (tmuxReportsServerGone(stderr)) return;
    }
    // tmux daemonizes its server and emits no exit event, so poll until its socket is gone or another session is listed.
    await sleep(10);
  }
}

async function releaseKeepAliveServer(server: string): Promise<void> {
  if (!rearmServerExitEmpty(server)) return;
  await waitForServerExitOrSession(server);
}

/// Builds the `tmux new-session` command, credential `-e` flags, and private
/// launcher script for a pane. Non-credential env overrides and unsets live in
/// `launchScript` instead of `tmuxCommand`, so a large environment that a test
/// gives TmuxSession, such as the many variables of a CI runner, never exceeds
/// tmux's 16 KiB `MAX_IMSGSIZE` command limit. Credentials stay in
/// `sessionEnvArgs` (`-e KEY=VALUE`) only and never appear in `launchScript`
/// or `tmuxCommand`.
export function buildTmuxLaunchCommand(opts: {
  cmd: string;
  cwd: string;
  env: Record<string, string | undefined>;
  stderrPath?: string;
  exitStatusPath: string;
  launchScriptPath: string;
  startGate?: string;
  inheritedEnv?: Record<string, string | undefined>;
}): {
  sessionEnvArgs: string[];
  launchScript: string;
  tmuxCommand: string;
} {
  const inherited = opts.inheritedEnv ?? process.env;
  refuseFxChildEnv(
    "TmuxSession",
    opts.env,
    "Set only the names the test needs: the pane's launch script in the temp directory holds every name of the " +
      "env but the credentials, and stays there if the test process dies before kill(). TmuxSession adds the rest " +
      "of the environment itself.",
  );
  refuseCopiedEnv(
    "TmuxSession",
    opts.env,
    inherited,
    "Set only the names the test needs: the pane's launch script in the temp directory holds every name of the " +
      "env but the credentials, and stays there if the test process dies before kill(). fxChildEnv(...) output is " +
      "refused too, since it would put the whole shell environment in that file.",
  );
  const env = localCreditsEnv(opts.env);
  const authEnvKeys = new Set<string>(CREDENTIAL_ENV_KEYS);
  const unsetArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined ? ["-u", shellQuote(key)] : []
  );
  // The pane keeps the TMUX and TMUX_PANE that its own server set.
  const defaultUnsetArgs = DEFAULT_UNSET_ENV_KEYS.flatMap((key) =>
    Object.prototype.hasOwnProperty.call(env, key) || PANE_OWN_ENV_KEYS.includes(key) ? [] : ["-u", shellQuote(key)]
  );
  const assignmentArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined || authEnvKeys.has(key) ? [] : [shellQuote(`${key}=${value}`)]
  );
  const sessionEnvArgs = Object.entries(env).flatMap(([key, value]) =>
    value === undefined || !authEnvKeys.has(key) ? [] : ["-e", `${key}=${value}`]
  );
  const mirroredEnv = MIRRORED_ENV_KEYS.flatMap((key) =>
    Object.prototype.hasOwnProperty.call(env, key)
      ? []
      : [[key, inherited[key]] as const]
  );
  const mirroredUnsetArgs = mirroredEnv.flatMap(([key, value]) =>
    value === undefined ? ["-u", shellQuote(key)] : []
  );
  const mirroredAssignmentArgs = mirroredEnv.flatMap(([key, value]) =>
    value === undefined ? [] : [shellQuote(`${key}=${value}`)]
  );
  const defaultArgs = [
    ["FX_DISABLE_KEYCHAIN", "1"],
    ["FX_TEST_SKIP_ONBOARDING", "1"],
    ...Object.entries(fxEnvChanges().set),
    // fx panics if it makes a network request on the input loop.
    ["FX_TEST_INPUT_LOOP_NETWORK_GUARD", "1"],
  ].flatMap(([key, value]) =>
    Object.prototype.hasOwnProperty.call(env, key) ? [] : [shellQuote(`${key}=${value}`)]
  );
  const envArgs = [
    ...unsetArgs,
    ...mirroredUnsetArgs,
    ...defaultUnsetArgs,
    ...defaultArgs,
    ...mirroredAssignmentArgs,
    ...assignmentArgs,
  ];
  const envStr = envArgs.length > 0 ? `/usr/bin/env ${envArgs.join(" ")}` : "";
  const command = envStr ? `${envStr} ${opts.cmd}` : opts.cmd;
  // Match buildObservedCommand's prior behavior: omit `exec` when stderrPath is
  // unset so compound commands with `;` (e.g. `fx logout ...; echo ...; sleep 60`)
  // still run their trailing statements.
  const launchScript = opts.stderrPath ? `exec ${command}\n` : `${command}\n`;
  const observedCmd = buildObservedCommand(
    `/bin/sh ${shellQuote(opts.launchScriptPath)}`,
    opts.stderrPath,
    opts.exitStatusPath,
    opts.cwd,
  );
  const tmuxCommand = opts.startGate
    ? `tmux wait-for ${shellQuote(opts.startGate)} && exec ${observedCmd}`
    : observedCmd;
  return { sessionEnvArgs, launchScript, tmuxCommand };
}

export class TmuxSession {
  readonly name: string;
  /// The tmux server the session runs on: `TEST_TMUX_SERVER`, or one of
  /// its own for `isolated` or a given `socketName`.
  readonly server: string;
  private readonly exitStatusPath: string;
  private readonly launchScriptPath: string;
  private readonly stderrPath?: string;
  private serverPid: number | null = null;
  private killed = false;

  private constructor(
    name: string,
    exitStatusPath: string,
    launchScriptPath: string,
    server: string,
    stderrPath?: string,
  ) {
    this.name = name;
    this.exitStatusPath = exitStatusPath;
    this.launchScriptPath = launchScriptPath;
    this.server = server;
    this.stderrPath = stderrPath;
  }

  /** Why a wait saw nothing: when the session is gone, the program's exit status and the end of its stderr. */
  private endedNote(): string {
    if (this.isAlive()) return "";
    let status = "not recorded";
    try {
      status = readFileSync(this.exitStatusPath, "utf8").trim() || status;
    } catch {}
    let stderrTail = "";
    if (this.stderrPath) {
      try {
        const stderr = readFileSync(this.stderrPath);
        stderrTail = stderr.subarray(Math.max(0, stderr.length - 2000)).toString("utf8");
      } catch {}
    }
    return `\nThe tmux session has ended; its program's exit status: ${status}.` +
      (this.stderrPath ? `\nIts stderr (last 2000 bytes):\n${stderrTail}` : "");
  }

  static async create(opts?: {
    cmd?: string;
    cwd?: string;
    env?: Record<string, string | undefined>;
    width?: number;
    height?: number;
    stderrPath?: string;
    remainOnExit?: boolean;
    minimumHistoryLines?: number;
    startupWaitMs?: number;
    isolated?: boolean;
    socketName?: string;
    /** The pane's background, as tmux reports it to a background query (OSC 11), set before fx starts. */
    paneBackground?: string;
  }): Promise<TmuxSession> {
    const {
      cmd = shellQuote(FX_BIN),
      cwd = REPO_ROOT,
      env: requestedEnv = {},
      width = 120,
      height = 40,
      stderrPath,
      remainOnExit = false,
      minimumHistoryLines,
      startupWaitMs = 1000,
      isolated = false,
      socketName,
      paneBackground,
    } = opts ?? {};

    if (
      minimumHistoryLines !== undefined &&
      (!Number.isInteger(minimumHistoryLines) || minimumHistoryLines < 0)
    ) {
      throw new Error(
        `minimumHistoryLines must be a non-negative integer, got ${minimumHistoryLines}`,
      );
    }

    const sequence = ++sessionCounter;
    const name = `fx-test-${process.pid}-${sequence}`;
    const resolvedSocketName = socketName ?? (isolated
      ? `fx-e2e-${process.pid}-${sequence}-${Date.now()}`
      : TEST_TMUX_SERVER);
    const startGate = `${name}-start`;
    const exitStatusPath = join(tmpdir(), `${name}.exit-status`);
    const launchScriptPath = join(tmpdir(), `${name}.launch.sh`);
    rmSync(exitStatusPath, { force: true });
    rmSync(launchScriptPath, { force: true });

    const gatedLaunch = remainOnExit || minimumHistoryLines !== undefined || paneBackground !== undefined;
    const { sessionEnvArgs, launchScript, tmuxCommand } = buildTmuxLaunchCommand({
      cmd,
      cwd,
      env: requestedEnv,
      stderrPath,
      exitStatusPath,
      launchScriptPath,
      startGate: gatedLaunch ? startGate : undefined,
    });
    // The tmux client's environment is the environment of a server it
    // starts, which later panes start from, so it is muted as fx is.
    // Only the string keys: on Bun 1.3, execFileSync would give the server,
    // and so every pane, fxChildEnv's mark as `fxChildEnv=true`.
    const processEnv = plainEnv(fxChildEnv({ FX_DISABLE_KEYCHAIN: "1" }));

    const tmuxPrefix = tmuxServerArgs(TMUX_NO_CONFIG, resolvedSocketName);
    const keepServerAlive = !isolated;
    const setupSessionName = `${name}-setup`;
    const killSetupSession = () => {
      try {
        execFileSync(
          "tmux",
          [...tmuxPrefix, "kill-session", "-t", setupSessionName],
          { ...TMUX_STOP_CALL_OPTIONS, env: processEnv },
        );
      } catch {}
    };
    let serverHistoryLines: number | undefined;
    if (minimumHistoryLines !== undefined) {
      execFileSync(
        "tmux",
        [
          ...tmuxPrefix,
          "new-session",
          "-d",
          "-s",
          setupSessionName,
          "sleep 60",
        ],
        { cwd: REPO_ROOT, env: processEnv, stdio: "pipe" },
      );
      try {
        const value = execFileSync(
          "tmux",
          [
            ...tmuxPrefix,
            "show-options",
            "-gv",
            "history-limit",
          ],
          { encoding: "utf8", env: processEnv, stdio: ["ignore", "pipe", "pipe"] },
        ).trim();
        const parsed = Number.parseInt(value, 10);
        if (!Number.isSafeInteger(parsed) || parsed < 0) {
          throw new Error(`invalid tmux history limit: ${JSON.stringify(value)}`);
        }
        serverHistoryLines = parsed;
      } catch (err) {
        killSetupSession();
        throw err;
      }
    }
    const launchPrefix = minimumHistoryLines === undefined
      ? tmuxPrefix
      : [
        ...tmuxPrefix,
        "set-option",
        "-g",
        "history-limit",
        String(Math.max(serverHistoryLines!, minimumHistoryLines)),
        ";",
      ];
    const launchSuffix = [
      ...(keepServerAlive ? [";", "set-option", "-s", "exit-empty", "off"] : []),
      ...(minimumHistoryLines === undefined
        ? []
        : [
          ";",
          "set-option",
          "-w",
          "-t",
          `${name}:0`,
          "history-limit",
          String(Math.max(serverHistoryLines!, minimumHistoryLines)),
          ";",
          "set-option",
          "-g",
          "history-limit",
          String(serverHistoryLines!),
          ";",
          "kill-session",
          "-t",
          setupSessionName,
        ]),
    ];
    writeFileSync(launchScriptPath, launchScript, { mode: 0o600 });
    try {
      // Run the tmux client from REPO_ROOT and pass the pane's workspace via
      // `-c`: on tmux >= 3.7 (tmux/tmux#5473), starting the server or calling
      // `new-session` from a temp workspace that is later deleted leaves the
      // kept-alive server on a dead cwd and poisons every subsequent pane with
      // `/bin/sh`'s `shell-init: ... getcwd` error.
      execFileSync(
        "tmux",
        [
          ...launchPrefix,
          "new-session",
          "-d",
          "-s",
          name,
          "-c",
          resolve(cwd),
          "-x",
          String(width),
          "-y",
          String(height),
          ...sessionEnvArgs,
          tmuxCommand,
          ...launchSuffix,
        ],
        { cwd: REPO_ROOT, stdio: "pipe", env: processEnv },
      );
    } catch (err) {
      if (minimumHistoryLines !== undefined) {
        try {
          execFileSync(
            "tmux",
            [
              ...tmuxPrefix,
              "set-option",
              "-g",
              "history-limit",
              String(serverHistoryLines!),
            ],
            { ...TMUX_STOP_CALL_OPTIONS, env: processEnv },
          );
        } catch {}
        try {
          execFileSync("tmux", [...tmuxPrefix, "kill-session", "-t", name], {
            ...TMUX_STOP_CALL_OPTIONS,
            env: processEnv,
          });
        } catch {}
        killSetupSession();
        if (keepServerAlive && !keepAliveServers.has(resolvedSocketName)) {
          rearmServerExitEmpty(resolvedSocketName);
        }
        if (String(err).includes("value is")) {
          rmSync(exitStatusPath, { force: true });
          rmSync(launchScriptPath, { force: true });
          throw new Error(
            `tmux history limit ${serverHistoryLines} is below required minimum ${minimumHistoryLines}`,
            { cause: err },
          );
        }
      }
      rmSync(exitStatusPath, { force: true });
      rmSync(launchScriptPath, { force: true });
      throw err;
    }
    if (keepServerAlive) trackKeepAliveServer(resolvedSocketName);
    const session = new TmuxSession(
      name,
      exitStatusPath,
      launchScriptPath,
      resolvedSocketName,
      stderrPath,
    );
    liveSessions.add(session);
    try {
      for (const key of CREDENTIAL_ENV_KEYS) {
        try {
          execFileSync(
            "tmux",
            [...tmuxPrefix, "set-environment", "-u", "-t", name, key],
            { env: processEnv, stdio: "pipe" },
          );
        } catch (err) {
          if (session.isAlive()) throw err;
        }
      }
      if (remainOnExit) {
        execFileSync(
          "tmux",
          [...tmuxPrefix, "set-option", "-w", "-t", `${name}:0`, "remain-on-exit", "on"],
          { stdio: "pipe" },
        );
        const value = execFileSync(
          "tmux",
          [...tmuxPrefix, "show-options", "-w", "-v", "-t", `${name}:0`, "remain-on-exit"],
          { stdio: "pipe", encoding: "utf-8" },
        ).trim();
        if (value !== "on") {
          throw new Error(
            `tmux remain-on-exit verification failed for ${name}: ${JSON.stringify(value)}`,
          );
        }
      }

      if (minimumHistoryLines !== undefined) {
        const inherited = session.historyLimit();
        if (inherited < minimumHistoryLines) {
          throw new Error(
            `tmux history limit ${inherited} is below required minimum ${minimumHistoryLines}`,
          );
        }
      }

      if (paneBackground !== undefined) {
        execFileSync("tmux", [...tmuxPrefix, "select-pane", "-t", `${name}:0`, "-P", `bg=${paneBackground}`], { stdio: "pipe" });
      }

      if (isolated && socketName === undefined && process.platform === "linux") {
        try {
          const rawServerPid = execFileSync(
            "tmux",
            session.tmuxArgs(["display-message", "-t", name, "-p", "#{pid}"]),
            { stdio: "pipe", encoding: "utf-8" },
          ).trim();
          if (/^\d+$/.test(rawServerPid)) {
            const parsed = Number(rawServerPid);
            if (Number.isSafeInteger(parsed) && parsed > 1 && parsed !== process.pid) {
              session.serverPid = parsed;
            }
          }
        } catch {
          // Best-effort: if the server already exited or lookup fails, serverPid stays null and no SIGCHLD is ever sent.
        }
      }

      if (gatedLaunch) {
        execFileSync("tmux", [...tmuxPrefix, "wait-for", "-S", startGate], {
          stdio: "pipe",
        });
      }
      await sleep(startupWaitMs);
      return session;
    } catch (err) {
      await session.kill();
      throw err;
    }
  }

  async sendKeys(keys: string): Promise<void> {
    execSync(tmuxShellCommand(["send-keys", "-t", this.name, shellWord(keys)], this.server), {
      stdio: "pipe",
    });
    await sleep(100);
  }

  // Interrupt active work: the first Escape arms the interrupt gesture, and a
  // confirming press within the one-second window cancels. Poll for the armed
  // hint to clear before retrying so a slow repaint never emits a spurious
  // third Escape whose 0x1b byte can pair with a following key (such as the
  // slash in /quit) as a Meta sequence. When a runner stall let the arm expire
  // and the second press re-armed, retry once inside the new 1000ms window and
  // wait for the hint to clear before returning.
  async sendInterruptEscapePair(hintTimeoutMs = 15_000): Promise<void> {
    const hasInterruptHint = (pane: string): boolean =>
      pane.includes("esc again to interrupt") ||
      pane.includes("esc esc interrupt") ||
      pane.includes("esc esc to interrupt");
    const confirmSettleMs = 600;
    const pollMs = 40;
    await this.sendKeys("Escape");
    await this.waitForPane(hasInterruptHint, hintTimeoutMs);
    await sleep(150);
    const confirmSentAt = Date.now();
    await this.sendKeys("Escape");
    let pane = await this.capturePane();
    while (hasInterruptHint(pane) && Date.now() - confirmSentAt < confirmSettleMs) {
      await sleep(pollMs);
      pane = await this.capturePane();
    }
    if (hasInterruptHint(pane)) {
      await this.sendKeys("Escape");
      await this.waitForPane((current) => !hasInterruptHint(current), hintTimeoutMs);
    }
  }

  sendKeysImmediate(keys: readonly string[]): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, ...keys]),
      { stdio: "pipe" },
    );
  }

  sendRepeatedKeyThenImmediate(key: string, count: number, nextKey: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "send-keys",
        "-N",
        String(count),
        "-t",
        this.name,
        key,
        ";",
        "send-keys",
        "-t",
        this.name,
        nextKey,
      ]),
      { stdio: "pipe" },
    );
  }

  sendLiteralImmediate(text: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
  }

  async sendLiteral(text: string): Promise<void> {
    await this.sendLiteralText(text);
  }

  async sendText(text: string): Promise<void> {
    await this.sendLiteralText(text);
    await this.sendKeys("Enter");
  }

  async pasteText(text: string): Promise<void> {
    const buffer = `${this.name}-paste`;
    execFileSync("tmux", this.tmuxArgs(["load-buffer", "-b", buffer, "-"]), {
      input: text,
      stdio: ["pipe", "pipe", "pipe"],
    });
    execFileSync(
      "tmux",
      this.tmuxArgs(["paste-buffer", "-d", "-p", "-b", buffer, "-t", this.name]),
      { stdio: "pipe" },
    );
    await sleep(250);
  }

  async sendLiteralText(text: string): Promise<void> {
    execFileSync(
      "tmux",
      this.tmuxArgs(["send-keys", "-t", this.name, "-l", "--", text]),
      { stdio: "pipe" },
    );
    await sleep(50);
  }

  async sendHexBytes(hexBytes: readonly string[]): Promise<void> {
    for (let offset = 0; offset < hexBytes.length; offset += TMUX_HEX_CHUNK_BYTES) {
      execFileSync(
        "tmux",
        this.tmuxArgs([
          "send-keys",
          "-t",
          this.name,
          "-H",
          ...hexBytes.slice(offset, offset + TMUX_HEX_CHUNK_BYTES),
        ]),
        { stdio: "pipe" },
      );
    }
    await sleep(150);
  }

  async sendFragmentedHexBytes(
    hexBytes: readonly string[],
    delayMs: number,
    injectionLogPath: string,
  ): Promise<void> {
    if (!Number.isInteger(delayMs) || delayMs < 0) {
      throw new Error(`delayMs must be a non-negative integer, got ${delayMs}`);
    }
    writeFileSync(
      injectionLogPath,
      hexBytes.map((byte, index) =>
        `write=${index + 1}/${hexBytes.length} byte=${byte} delay_before_ms=${index === 0 ? 0 : delayMs}`
      ).join("\n") + "\n",
    );
    for (const [index, byte] of hexBytes.entries()) {
      execFileSync("tmux", this.tmuxArgs(["send-keys", "-t", this.name, "-H", byte]), {
        stdio: "pipe",
      });
      if (index + 1 < hexBytes.length) await sleep(delayMs);
    }
    await sleep(150);
  }

  async capturePane(): Promise<string> {
    try {
      return this.run(["capture-pane", "-t", this.name, "-p"], {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
    } catch {
      return "";
    }
  }

  async captureFullScrollback(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch {
      return "";
    }
  }

  /**
   * Complete pane history including the ANSI sequences emitted by fx.
   * Keep this separate from the viewport capture so transcript-order tests
   * inspect all committed output rather than only the visible rows.
   */
  async captureFullScrollbackEscapes(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["capture-pane", "-t", this.name, "-e", "-p", "-S", "-"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
          maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
        },
      );
    } catch {
      return "";
    }
  }

  /**
   * Current pane title, which is what a terminal renders as the tab label.
   * fx sets it through OSC 2, so this reads back what the user would see.
   */
  async paneTitle(): Promise<string> {
    try {
      return execFileSync(
        "tmux",
        this.tmuxArgs(["display-message", "-p", "-t", this.name, "#{pane_title}"]),
        {
          stdio: "pipe",
          encoding: "utf-8",
        },
      ).trimEnd();
    } catch {
      return "";
    }
  }

  /**
   * Resize the tmux window. Delivers a real SIGWINCH to fx, exercising the
   * resize pipeline end-to-end. Default post-resize sleep covers the 100 ms
   * debounce in src/main.zig.
   */
  async resizeWindow(cols: number, rows: number, settleMs = 250): Promise<void> {
    this.run(["resize-window", "-t", this.name, "-x", String(cols), "-y", String(rows)], {
      stdio: "pipe",
    });
    await sleep(settleMs);
  }

  /**
   * Capture pane output including raw ANSI escape sequences. Use when you
   * need to assert on color/style or confirm specific escapes were emitted.
   */
  async capturePaneEscapes(): Promise<string> {
    try {
      return this.run(["capture-pane", "-t", this.name, "-e", "-p", "-J"], {
        stdio: "pipe",
        encoding: "utf-8",
        maxBuffer: TMUX_CAPTURE_MAX_BUFFER,
      });
    } catch {
      return "";
    }
  }

  /**
   * Copy subsequent raw pane output to a file. Unlike capture-pane, this
   * preserves control bytes such as BEL before tmux applies them to its grid.
   */
  startPaneOutputCapture(path: string): void {
    execFileSync(
      "tmux",
      this.tmuxArgs([
        "pipe-pane",
        "-O",
        "-t",
        this.name,
        `cat >> ${shellQuote(path)}`,
      ]),
      { stdio: "pipe" },
    );
  }

  /**
   * Grid snapshot of the pane as an array of row strings (ANSI stripped).
   * `tmux capture-pane -p` trims trailing spaces on each row.
   */
  async capturePaneGrid(): Promise<string[]> {
    const raw = await this.capturePane();
    if (raw.length === 0) return [];
    return raw.replace(/\n$/, "").split("\n");
  }

  /**
   * Full snapshot for golden-style assertions.
   */
  async snapshot(): Promise<{ grid: string[]; escapes: string; alive: boolean }> {
    return {
      grid: await this.capturePaneGrid(),
      escapes: await this.capturePaneEscapes(),
      alive: this.isAlive(),
    };
  }

  /**
   * Current pane dimensions as tmux sees them. Handy for sanity checks after
   * resizeWindow().
   */
  paneSize(): { cols: number; rows: number } {
    const raw = this.run(["display-message", "-t", this.name, "-p", "#{pane_width}x#{pane_height}"], {
      stdio: "pipe",
      encoding: "utf-8",
    }).trim();
    const [cols, rows] = raw.split("x").map((s) => parseInt(s, 10));
    return { cols, rows };
  }

  panePid(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        `${this.name}:0.0`,
        "-p",
        "#{pane_pid}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isSafeInteger(value) || value <= 0) {
      throw new Error(`Invalid tmux pane PID: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  /// The process of the command the session runs. The watcher shell that
  /// records the exit status is not always the pane's own process: on Linux,
  /// tmux's bash stays between the pane and the watcher. Every wrapper's command
  /// line names this session's exit status file or launch script and the
  /// command's does not, so the command is the first child down the chain that
  /// names neither. A wrapper names them quoted once for each shell above it,
  /// and the temp folder's name can hold a quote, so this looks for their
  /// names in the folder, which hold no quote at any depth.
  processPid(): number {
    const wrapperFiles = [this.exitStatusPath, this.launchScriptPath].map((path) => basename(path));
    let parent = this.panePid();
    for (let depth = 0; depth < 4; depth += 1) {
      let children = "";
      try {
        children = execFileSync("pgrep", ["-P", String(parent)], {
          encoding: "utf8",
          stdio: ["ignore", "pipe", "pipe"],
          timeout: 10_000,
        });
      } catch (error) {
        // pgrep exits 1 for no child; any other failure throws.
        rethrowUnlessNothingFound(error, `pgrep -P ${parent}`);
      }
      const child = parseSingleChildPid(children, parent);
      const childCmd = processCommandLine(child);
      if (!wrapperFiles.some((file) => childCmd.includes(file))) return child;
      parent = child;
    }
    throw new Error(`no command process under tmux pane ${this.panePid()}`);
  }

  historyLimit(): number {
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs([
        "display-message",
        "-t",
        this.name,
        "-p",
        "#{history_limit}",
      ]),
      { stdio: "pipe", encoding: "utf-8" },
    ).trim();
    const value = Number.parseInt(raw, 10);
    if (!Number.isInteger(value) || value < 0) {
      throw new Error(`Invalid tmux history limit: ${JSON.stringify(raw)}`);
    }
    return value;
  }

  paneStatus(): { dead: boolean; status: number | null } {
    const target = `${this.name}:0.0`;
    let reply: PaneStatusReply;
    try {
      reply = {
        output: execFileSync(
          "tmux",
          this.tmuxArgs(["display-message", "-t", target, "-p", PANE_STATUS_FORMAT]),
          { stdio: "pipe", encoding: "utf-8" },
        ),
      };
    } catch (err) {
      const stderr = String((err as { stderr?: unknown }).stderr ?? "").trim();
      reply = { error: stderr || String(err) };
    }
    if (!this.killed && this.serverPid !== null) {
      const nudgePid = unreapedDeadPaneServerPid(
        reply,
        this.serverPid,
        process.pid,
        process.platform,
      );
      if (nudgePid !== null) {
        try {
          if (readFileSync(`/proc/${nudgePid}/comm`, "utf8").trim().startsWith("tmux")) {
            process.kill(nudgePid, "SIGCHLD");
          }
        } catch (err) {
          const code = (err as NodeJS.ErrnoException).code;
          if (code !== "ENOENT" && code !== "ESRCH") throw err;
        }
      }
    }
    return paneStatusFromTmux(target, reply, () => this.recordedExitStatus());
  }

  /// The pane's `remain-on-exit-format`, the text tmux expands into its
  /// "Pane is dead" row. Throws on a tmux error, and when tmux finds no pane:
  /// `display-message` then still exits 0, with an empty `pane_id`.
  remainOnExitFormat(): string {
    const target = `${this.name}:0.0`;
    const raw = execFileSync(
      "tmux",
      this.tmuxArgs(["display-message", "-t", target, "-p", "#{pane_id}|#{remain-on-exit-format}"]),
      { stdio: "pipe", encoding: "utf-8" },
    ).replace(/\n$/, "");
    const separator = raw.indexOf("|");
    if (separator <= 0) throw new Error(`tmux found no pane ${target}: ${JSON.stringify(raw)}`);
    return raw.slice(separator + 1);
  }

  isPaneAlive(): boolean {
    return !this.paneStatus().dead;
  }

  cursorPosition(): { row: number; col: number } {
    const raw = this.run(["display-message", "-t", this.name, "-p", "#{cursor_y} #{cursor_x}"], {
      stdio: "pipe",
      encoding: "utf-8",
    }).trim();
    const values = raw.split(/\s+/).map((value) => Number.parseInt(value, 10));
    if (
      values.length !== 2 ||
      !Number.isInteger(values[0]) ||
      !Number.isInteger(values[1]) ||
      values[0] < 0 ||
      values[1] < 0
    ) {
      throw new Error(`Invalid tmux cursor position: ${JSON.stringify(raw)}`);
    }
    const [row, col] = values;
    return { row, col };
  }

  async waitForCursor(
    predicate: (position: { row: number; col: number }) => boolean,
    timeoutMs = 3_000,
  ): Promise<{ row: number; col: number }> {
    const start = Date.now();
    let lastMatch = "";
    let lastObserved: { row: number; col: number } | null = null;
    let stableMatches = 0;
    while (Date.now() - start < timeoutMs) {
      let position: { row: number; col: number };
      try {
        position = this.cursorPosition();
      } catch (err) {
        // tmux cannot read the cursor of a session that has ended; say why.
        const note = this.endedNote();
        if (!note) throw err;
        throw new Error(`Cannot read the cursor in ${this.name}; last=${JSON.stringify(lastObserved)}${note}`);
      }
      lastObserved = position;
      const key = `${position.row}:${position.col}`;
      if (predicate(position)) {
        stableMatches = key === lastMatch ? stableMatches + 1 : 1;
        lastMatch = key;
        if (stableMatches >= 2) return position;
      } else {
        lastMatch = "";
        stableMatches = 0;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for cursor predicate in ${this.name}; last=${JSON.stringify(lastObserved)}${this.endedNote()}`,
    );
  }

  async waitForPane(
    predicate: (pane: string) => boolean,
    timeoutMs = 3_000,
  ): Promise<string> {
    const start = Date.now();
    let lastPane = "";
    while (Date.now() - start < timeoutMs) {
      const pane = await this.capturePane();
      if (pane.length > 0 || !this.killed) lastPane = pane;
      if (predicate(pane)) return pane;
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for pane predicate in ${this.name}.\nLast pane:\n${lastPane}${this.endedNote()}`,
    );
  }

  /// As `waitForPane`, on the pane with its colors (`capturePaneEscapes`).
  async waitForEscapes(
    predicate: (escapes: string) => boolean,
    timeoutMs = 3_000,
  ): Promise<string> {
    return this.waitForCapture(() => this.capturePaneEscapes(), predicate, timeoutMs, "pane colors");
  }

  /// As `waitForEscapes`, on the scrollback and the pane
  /// (`captureFullScrollbackEscapes`).
  async waitForScrollbackEscapes(
    predicate: (escapes: string) => boolean,
    timeoutMs = 3_000,
  ): Promise<string> {
    return this.waitForCapture(() => this.captureFullScrollbackEscapes(), predicate, timeoutMs, "scrollback colors");
  }

  private async waitForCapture(
    capture: () => Promise<string>,
    predicate: (captured: string) => boolean,
    timeoutMs: number,
    what: string,
  ): Promise<string> {
    const start = Date.now();
    let last = "";
    while (Date.now() - start < timeoutMs) {
      last = await capture();
      if (predicate(last)) return last;
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for ${what} in ${this.name}.\nLast capture:\n${JSON.stringify(last)}${this.endedNote()}`,
    );
  }

  async waitForStableGrid(
    expected: string[],
    normalize: (grid: string[]) => string[] = (grid) => grid,
    timeoutMs = 3_000,
  ): Promise<string[]> {
    const normalizedExpected = normalize(expected);
    const deadline = Date.now() + timeoutMs;
    let latest: string[] = [];
    while (Date.now() < deadline) {
      latest = await this.capturePaneGrid();
      const normalizedLatest = normalize(latest);
      if (normalizedLatest.length === normalizedExpected.length &&
          normalizedLatest.every((line, index) => line === normalizedExpected[index])) {
        return latest;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable terminal grid.\nExpected:\n${expected.join("\n")}\nActual:\n${latest.join("\n")}${this.endedNote()}`,
    );
  }

  async waitForText(
    pattern: string | RegExp,
    timeoutMs = 15_000,
  ): Promise<string> {
    return this.waitForPane(
      (pane) => typeof pattern === "string"
        ? pane.includes(pattern)
        : pattern.test(pane),
      timeoutMs,
    );
  }

  /**
   * As `waitForText`, on the scrollback and the pane: for text that can leave
   * the pane before a look finds it. After fx ask's prompt the reply starts
   * at the screen's top, so the line tmux writes for a dead pane
   * can scroll a short reply into the scrollback.
   */
  async waitForScrollbackText(
    pattern: string | RegExp,
    timeoutMs = 15_000,
  ): Promise<string> {
    return this.waitForCapture(
      () => this.captureFullScrollback(),
      (captured) => typeof pattern === "string" ? captured.includes(pattern) : pattern.test(captured),
      timeoutMs,
      "scrollback text",
    );
  }

  /**
   * Waits for one capture that shows every text in `texts` and returns it. A
   * wait for one text alone can return a pane drawn before the others, such as
   * the cancel row while it still reads "Cancelling…", so a test that checks
   * several texts in one capture waits for all of them here.
   */
  async waitForAllText(texts: readonly string[], timeoutMs = 15_000): Promise<string> {
    return this.waitForPane((pane) => texts.every((text) => pane.includes(text)), timeoutMs);
  }

  /** Waits for a reply's text and its turn's end together. The text can show before the turn ends, so a test that reads saved state or sends the next prompt waits here, not on the text alone. */
  async waitForReplyAndTurnEnd(text: string, timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(
      (pane) => pane.includes(text) && turnSettled(pane),
      timeoutMs,
    );
  }

  async waitForComposer(timeoutMs = 15_000): Promise<string> {
    return this.waitForPane(hasEmptyComposer, timeoutMs);
  }

  async waitForStableComposer(
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousPane = "";
    let lastPane = "";
    while (Date.now() < deadline) {
      const pane = await this.capturePane();
      lastPane = pane;
      if (hasEmptyComposer(pane)) {
        if (pane !== previousPane) {
          previousPane = pane;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return pane;
        }
      } else {
        previousPane = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable composer in ${this.name}.\nLast pane:\n${lastPane}${this.endedNote()}`,
    );
  }

  /**
   * The pane once `ready` holds and nothing on it but the activity row's
   * clock, bullet, and token counts has changed for `steadyMs`, far longer
   * than fx takes to paint an event it has. A test that checks that a row is
   * absent reads the pane here, so a row an event already sent has had time
   * to show; a fixed sleep proves nothing.
   */
  async waitForSteadyPane(
    ready: (pane: string) => boolean,
    timeoutMs = 15_000,
    steadyMs = 500,
  ): Promise<string> {
    const still = (pane: string) => pane.replace(/^[• ] ?(Working|Running|Generating|Thinking) \(.*$/gm, "$1");
    let last = "";
    let since = Date.now();
    return await this.waitForPane((pane) => {
      if (still(pane) !== last) {
        last = still(pane);
        since = Date.now();
      }
      return ready(pane) && Date.now() - since >= steadyMs;
    }, timeoutMs);
  }

  async waitForStableScrollback(
    predicate: (scrollback: string) => boolean,
    timeoutMs = 15_000,
    stableMs = 100,
  ): Promise<string> {
    const deadline = Date.now() + timeoutMs;
    let stableSince: number | null = null;
    let previousScrollback = "";
    let lastScrollback = "";
    while (Date.now() < deadline) {
      const scrollback = await this.captureFullScrollback();
      lastScrollback = scrollback;
      if (predicate(scrollback)) {
        if (scrollback !== previousScrollback) {
          previousScrollback = scrollback;
          stableSince = Date.now();
        } else if (stableSince !== null && Date.now() - stableSince >= stableMs) {
          return scrollback;
        }
      } else {
        previousScrollback = "";
        stableSince = null;
      }
      await sleep(25);
    }
    throw new Error(
      `Timed out waiting for stable scrollback in ${this.name}.\nLast scrollback:\n${lastScrollback}${this.endedNote()}`,
    );
  }

  async waitForSessionEnd(timeoutMs = 10_000): Promise<boolean> {
    const start = Date.now();
    while (Date.now() - start < timeoutMs) {
      if (!this.isAlive()) return true;
      await sleep(500);
    }
    const pane = await this.capturePane();
    throw new Error(
      `Timed out waiting for tmux session ${this.name} to exit after ${timeoutMs}ms.\nLast pane:\n${pane}`,
    );
  }

  isAlive(): boolean {
    try {
      this.run(["has-session", "-t", this.name], { stdio: "pipe" });
      return true;
    } catch {
      return false;
    }
  }

  async kill(): Promise<void> {
    this.serverPid = null;
    if (this.killed) {
      liveSessions.delete(this);
      return;
    }
    try {
      this.run(["kill-session", "-t", this.name], TMUX_STOP_CALL_OPTIONS);
    } catch (err) {
      // A kill-session that hung did not end the session, so it stays live:
      // a later kill() tries again, and the end-of-run hook ends it
      // (`killLiveTmuxSessions`). Any other failure is a session
      // that already ended.
      if (tmuxCallTimedOut(err)) {
        throw new Error(`tmux kill-session for ${this.name} did not end within ${TMUX_STOP_CALL_LIMIT_MS} ms`, { cause: err });
      }
    }
    liveSessions.delete(this);
    this.killed = true;

    if (!keepAliveServers.has(this.server)) {
      await waitForServerExitOrSession(this.server);
    }
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  /// kill(), at the end of a run. `running` holds the session names each
  /// server listed, read once per server, so a session that already ended,
  /// such as one a test quit, costs no tmux call. A server whose list failed
  /// for another reason than being gone holds null, and each of its sessions
  /// is closed with kill().
  async killAtRunEnd(running: Map<string, ReadonlySet<string> | null>): Promise<void> {
    let names = running.get(this.server);
    if (names === undefined) {
      names = this.listedSessionNames();
      running.set(this.server, names);
    }
    if (names === null || names.has(this.name)) return this.kill();
    this.serverPid = null;
    liveSessions.delete(this);
    this.killed = true;
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  /// Ends the session by name on its own server, for a kill() that threw.
  /// tmux stops a server with its last session, so this stops the shared
  /// test server or an isolated one only when nothing else runs on it.
  endAfterFailedKill(): void {
    this.serverPid = null;
    liveSessions.delete(this);
    try {
      this.run(["kill-session", "-t", this.name], TMUX_STOP_CALL_OPTIONS);
    } catch {}
    // Its files go too, as kill() removes them.
    rmSync(this.exitStatusPath, { force: true });
    rmSync(this.launchScriptPath, { force: true });
  }

  /// The names of the sessions the server runs: none when the server is
  /// gone or empty (with `exit-empty off`), and null when tmux failed for
  /// another reason or listed nothing while a session still runs.
  private listedSessionNames(): ReadonlySet<string> | null {
    try {
      const listed = this.run(["list-sessions", "-F", "#{session_name}"], { ...TMUX_STOP_CALL_OPTIONS, encoding: "utf8" });
      if (listed.trim() !== "") {
        return new Set(listed.split("\n").filter((name) => name !== ""));
      }
      // With `exit-empty off`, an empty running server exits 0 with empty
      // stdout. Confirm with `has-session` (no target): an empty server exits
      // 1 with "no current target", whereas a live session exits 0 so a broken
      // empty list still falls back to kill().
      try {
        this.run(["has-session"], TMUX_STOP_CALL_OPTIONS);
        return null;
      } catch (err) {
        const stderr = String((err as { stderr?: unknown }).stderr ?? "");
        return tmuxReportsServerGone(stderr) || /^no current target$/m.test(stderr) ? new Set() : null;
      }
    } catch (err) {
      const stderr = String((err as { stderr?: unknown }).stderr ?? "");
      return tmuxReportsServerGone(stderr) ? new Set() : null;
    }
  }

  /// Closes the session's pane, as a closed terminal window does: tmux hangs
  /// up the pane's program.
  killPane(): void {
    execFileSync("tmux", this.tmuxArgs(["kill-pane", "-t", this.name]), { stdio: "pipe" });
  }

  /// The fx process's exit status once the pane has ended, or null.
  recordedExitStatus(): number | null {
    try {
      const value = Number.parseInt(readFileSync(this.exitStatusPath, "utf8").trim(), 10);
      return Number.isSafeInteger(value) && value >= 0 && value <= 255 ? value : null;
    } catch {
      return null;
    }
  }

  /// Runs tmux with `args` on the session's server.
  run(args: readonly string[], options: ExecFileSyncOptions & { encoding: BufferEncoding }): string;
  run(args: readonly string[], options?: ExecFileSyncOptions): Buffer;
  run(args: readonly string[], options: ExecFileSyncOptions = {}): string | Buffer {
    return tmux(args, { ...options, server: this.server });
  }

  private tmuxArgs(args: string[]): string[] {
    return tmuxServerArgs(args, this.server);
  }

}

/// Ends every session that is still running. The test preload calls this once
/// per run, so a test whose body outlives its timeout cannot leave fx behind.
/// A session a test quit stays in `liveSessions`, and a file can leave more
/// than a hundred, so each server is listed once and only the sessions still
/// running are killed: a kill() for each took 4.9 s of the hook's 5 s for
/// tui-slash-menu.test.ts on an M-series Mac, and more on the macOS runner.
/// A kill that throws still ends its session by name, the later sessions
/// still end, and the errors are thrown together at the end.
export async function killLiveTmuxSessions(): Promise<void> {
  const running = new Map<string, ReadonlySet<string> | null>();
  const failures: unknown[] = [];
  for (const session of [...liveSessions]) {
    try {
      await withinRunEndKillLimit(session.killAtRunEnd(running), session.name);
    } catch (error) {
      session.endAfterFailedKill();
      failures.push(error);
    }
  }
  for (const server of [...keepAliveServers]) {
    await releaseKeepAliveServer(server);
  }
  if (failures.length > 0) throw new AggregateError(failures, `${failures.length} tmux session(s) failed to stop`);
}

/// How long the end-of-run hook waits for one session's kill, which takes
/// about a second at most, before it ends the session by name and goes on, so
/// a kill that never returns stops no later one. The timer bounds
/// only the kill's waits: each of its tmux calls is synchronous and blocks the
/// test process, so each has its own limit, `TMUX_STOP_CALL_LIMIT_MS`.
const RUN_END_KILL_LIMIT_MS = 2_000;
const TMUX_SERVER_EXIT_WAIT_MS = 1_000;

/// The longest one tmux call that stops a session may take. These calls are
/// synchronous, so a tmux that hangs would block the whole test process and
/// every timer in it; past this, tmux is killed and the call throws.
const TMUX_STOP_CALL_LIMIT_MS = 2_000;
const TMUX_STOP_CALL_OPTIONS = { stdio: "pipe", timeout: TMUX_STOP_CALL_LIMIT_MS, killSignal: "SIGKILL" } as const;

/// Whether a synchronous tmux call failed because it ran past its timeout.
function tmuxCallTimedOut(err: unknown): boolean {
  return (err as { code?: unknown } | null)?.code === "ETIMEDOUT";
}

async function withinRunEndKillLimit(kill: Promise<void>, name: string): Promise<void> {
  let timer: ReturnType<typeof setTimeout> | undefined;
  const limit = new Promise<never>((_, reject) => {
    timer = setTimeout(
      () => reject(new Error(`the kill of tmux session ${name} did not end within ${RUN_END_KILL_LIMIT_MS} ms`)),
      RUN_END_KILL_LIMIT_MS,
    );
  });
  try {
    await Promise.race([kill, limit]);
  } finally {
    clearTimeout(timer);
  }
}

export function shellQuote(value: string): string {
  return `'${value.replace(/'/g, "'\\''")}'`;
}

/// `path` as a terminal pastes a dropped file, with a backslash before each
/// space, quote, and backslash, so fx reads it as one word
/// (`src/core/input/file_picker_path.zig` `token_end`). A test that pastes or
/// types a path under the temp folder sends this, since the folder's name can
/// hold any of them.
export function droppedPath(path: string): string {
  return path.replace(/[\\ '"]/g, (char) => `\\${char}`);
}

function sleep(ms: number): Promise<void> {
  return new Promise((r) => setTimeout(r, ms));
}

export function tmuxAvailable(): boolean {
  try {
    execSync("tmux -V", { stdio: "pipe" });
    return true;
  } catch {
    return false;
  }
}

export function lastComposerLine(pane: string): string | undefined {
  const barLines = pane
    .split("\n")
    .map((line) => line.trimEnd())
    .filter((line) => line.startsWith("┃"));
  return barLines.at(-1);
}

const NON_REPEATING_PAD = "abcdefghijklmnopqrstuvwxyz0123456789".repeat(7);

// Base-20 lowercase letters ('g'..'z') avoid digits, hex, and punctuation so
// compaction fact verifiers and URL/Markdown assertions treat tags as prose.
function nonRepeatingTag(n: number): string {
  let v = n >>> 0;
  let out = "";
  for (let k = 0; k < 7; k++) {
    out = String.fromCharCode(103 + (v % 20)) + out;
    v = Math.floor(v / 20);
  }
  return out;
}

/**
 * Deterministic, non-repeating ASCII filler of exact byte length `bytes` for
 * fake-gateway fixtures that need large output without tripping the streaming
 * repetition breaker.
 */
export function nonRepeatingText(bytes: number, seed = 0, unit = ""): string {
  if (bytes <= 0) return "";
  const body = unit ? unit.repeat(Math.max(1, Math.floor(240 / unit.length))) : NON_REPEATING_PAD;
  const suffix = unit.endsWith("\n") ? "\n" : unit.endsWith(" ") ? " " : "";
  const parts: string[] = [];
  let remaining = bytes;
  for (let i = 0; remaining > 0; i++) {
    const tag = `${nonRepeatingTag(seed + i)}${suffix}`;
    const block = `${body}${tag}`;
    if (remaining >= block.length) {
      parts.push(block);
      remaining -= block.length;
    } else if (suffix === "\n") {
      parts.push(block.slice(0, remaining - 1) + "\n");
      break;
    } else {
      parts.push(block.slice(0, remaining));
      break;
    }
  }
  return parts.join("");
}
