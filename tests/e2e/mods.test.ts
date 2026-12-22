import { describe, expect, test } from "bun:test";
import { chmodSync, existsSync, lstatSync, mkdirSync, readFileSync, readdirSync, readlinkSync, realpathSync, rmSync, symlinkSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { spawnSync } from "node:child_process";
import { generateKeyPairSync } from "node:crypto";
import { FX_BIN, fxChildEnv, runFx } from "../evals/eval-helpers";
import { loadsPreloadedLibraries } from "./preloaded-libraries";
import { completion, createConfiguredProviderFixture, toolCompletion } from "./fixtures/chat-completions";
import { collectFiles, runGit, waitForCondition } from "./fixtures/shared-helpers";
import { PtySession } from "./pty-session";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, processRuns, shellQuote, startFakeGateway, TmuxSession, tmuxAvailable, answeredToolRun } from "./tmux-helpers";
import { bunSpawnFx } from "./fx-spawn";
import { acceptedLineCounts, onlySessionId } from "./saved-sessions";
import { bearer, fxLoginPath, startFakeIssuer, writeFxLogin } from "./fx-login-fakes";
import { anyFxLoginStored, storedFxLogin, storedKeyedFxLogin } from "./fx-login-store";
import { runTrace } from "./trace-report";

const TIMEOUT_MS = 30_000;
const MODEL = "glm-model";
const MODEL_METADATA = { [MODEL]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } };

/**
 * Mods ship dark: fx offers `fx mod` and loads mod content only when the
 * profile sets `experimental.mods` (`src/core/config/experiments.zig`), so each
 * fixture here turns it on in its own profile.
 */
function fixture(...args: Parameters<typeof createConfiguredProviderFixture>) {
  const f = createConfiguredProviderFixture(...args);
  setModsExperiment(f, true);
  return f;
}

function setModsExperiment(f: ReturnType<typeof createConfiguredProviderFixture>, on: boolean): void {
  if (on) Object.assign(f.settings, { experimental: { mods: true } });
  else delete (f.settings as Record<string, unknown>).experimental;
  f.save();
}

type Fixture = ReturnType<typeof fixture>;

/** The profile's mods folder (`src/core/config/config_runtime.zig` `modsDirFromPaths`). */
function modsDir(f: Fixture): string {
  return join(f.home, ".fx", "mods");
}

function writeFile(dir: string, rel: string, data: string, executable = false): void {
  const path = join(dir, rel);
  mkdirSync(dirname(path), { recursive: true });
  writeFileSync(path, data);
  if (executable) chmodSync(path, 0o755);
}

/** A sign-in program that prints `tok-1`, `tok-2`, ... one per run, and records each run in `countFile`. */
function signInBody(countFile: string, extra = ""): string {
  return [
    `n=$(cat "${countFile}" 2>/dev/null || echo 0)`,
    "n=$((n+1))",
    `echo "$n" > "${countFile}"`,
    extra,
    `printf '{"token":"tok-%s"}\\n' "$n"`,
  ].join("\n");
}

/** A mod's manifest with one `glm` provider that sends its requests to `base`. */
function glmManifest(base: string, command: string[] | null, version = "1.0.0", description = "Coding plan"): Record<string, unknown> {
  const auth = command === null ? { type: "none" } : { type: "command", command };
  return {
    name: "glm",
    version,
    description,
    providers: {
      glm: { protocol: "openai-chat-completions", base_url: base, auth, model_metadata: MODEL_METADATA },
    },
  };
}

/** A mod folder under the fixture's `sources`, with `mod.json` and any extra files. */
function makeModFolder(f: Fixture, dirName: string, manifest: Record<string, unknown>, files: Record<string, string> = {}, executable: string[] = []): string {
  const dir = join(f.home, "sources", dirName);
  mkdirSync(dir, { recursive: true });
  writeFile(dir, "mod.json", JSON.stringify(manifest));
  for (const [rel, body] of Object.entries(files)) writeFile(dir, rel, body, executable.includes(rel));
  return realpathSync(dir);
}

/** A git repository under the fixture's `repos` with one commit holding `mod.json` and any extra files. */
function makeRepo(f: Fixture, dirName: string, manifest: Record<string, unknown>, files: Record<string, string> = {}, executable: string[] = []): string {
  const dir = join(f.home, "repos", dirName);
  mkdirSync(dir, { recursive: true });
  writeFile(dir, "mod.json", JSON.stringify(manifest));
  for (const [rel, body] of Object.entries(files)) writeFile(dir, rel, body, executable.includes(rel));
  runGit(dir, ["init", "--quiet", "--initial-branch=main"]);
  runGit(dir, ["config", "user.name", "Fixture"]);
  runGit(dir, ["config", "user.email", "fixture@example.com"]);
  runGit(dir, ["add", "-A"]);
  runGit(dir, ["commit", "--quiet", "-m", "first"]);
  return realpathSync(dir);
}

function commitRepo(repo: string, message: string): void {
  runGit(repo, ["add", "-A"]);
  runGit(repo, ["commit", "--quiet", "-m", message]);
}

function head(repo: string): string {
  return runGit(repo, ["rev-parse", "HEAD"]).trim();
}

function fxMod(f: Fixture, args: string[], timeoutMs = 20000) {
  return runFx(["mod", ...args], { cwd: f.workspace, env: f.env, timeoutMs });
}

/** Runs fx with stderr joined into stdout on one pipe, as a terminal shows both. */
async function fxModOneStream(f: Fixture, args: string[]): Promise<{ code: number; output: string; err: string }> {
  const env = Object.fromEntries(
    Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
  const child = Bun.spawn(["/bin/sh", "-c", `"$0" "$@" 2>&1`, FX_BIN, "mod", ...args], {
    cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
  });
  const [output, err, code] = await Promise.all([new Response(child.stdout).text(), new Response(child.stderr).text(), child.exited]);
  return { code, output, err };
}

/** Runs fx with stderr closed, as `2>&-` does in a shell: its preview cannot be written, and the command must still run. */
async function fxModStderrClosed(f: Fixture, args: string[]): Promise<{ code: number; output: string }> {
  const env = Object.fromEntries(
    Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
  const child = Bun.spawn(["/bin/sh", "-c", `exec "$0" "$@" 2>&-`, FX_BIN, "mod", ...args], {
    cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "ignore",
  });
  const [output, code] = await Promise.all([new Response(child.stdout).text(), child.exited]);
  return { code, output };
}

/** Runs fx with stdout closed, as `1>&-` does in a shell: its result lines cannot be written, and the command must still run. */
async function fxModStdoutClosed(f: Fixture, args: string[]): Promise<{ code: number; stderr: string }> {
  const env = Object.fromEntries(
    Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
  const child = Bun.spawn(["/bin/sh", "-c", `exec "$0" "$@" 1>&-`, FX_BIN, "mod", ...args], {
    cwd: f.workspace, env, stdin: "ignore", stdout: "ignore", stderr: "pipe",
  });
  const [stderr, code] = await Promise.all([new Response(child.stderr).text(), child.exited]);
  return { code, stderr };
}

function fxAsk(f: Fixture, args: string[]) {
  return runFx(["ask", "--json", "--no-save", ...args], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
}

function askGlm(f: Fixture, prompt: string) {
  return fxAsk(f, ["--provider", "glm", "--model", MODEL, prompt]);
}

async function listJson(f: Fixture): Promise<{ kind: string; count: number; over_limit: boolean; mods: Array<Record<string, any>> }> {
  const result = await fxMod(f, ["list", "--json"]);
  expect(result.code, result.stderr).toBe(0);
  return JSON.parse(result.stdout);
}

/** Whether the mod's link exists, enabled or not is decided by the caller's name. */
function isModLink(f: Fixture, name: string): boolean {
  try {
    return lstatSync(join(modsDir(f), name)).isSymbolicLink();
  } catch {
    return false;
  }
}

/** The fx command in a shell that prints an exit marker, so a tmux test can wait for the outcome. */
function terminalCommand(args: string[]): string {
  const fx = [FX_BIN, ...args].map(shellQuote).join(" ");
  const script = `${fx}; code=$?; printf '\\n__FX_EXIT_%s__\\n' "$code"; exit "$code"`;
  return `/bin/sh -c ${shellQuote(script)}`;
}

describe.skipIf(process.platform !== "linux" || !loadsPreloadedLibraries(FX_BIN))("fx mod add on a revoked terminal, Linux", () => {
  test.each([
    ["a read error", { FX_STDIN_KEEP_ISATTY: "1" }, "readv-eio"],
    ["end of input", { FX_STDIN_KEEP_ISATTY: "1", FX_STDIN_HANGUP_EOF: "1" }, "readv-eof"],
  ])("a revoked terminal as %s at the install question ends quietly with 129 and installs nothing", async (_how, mode, recorded) => {
    const f = fixture(() => completion("glm-model", "unused"));
    const dir = join(f.home, "pty");
    mkdirSync(dir);
    const library = join(dir, "stdin-eio-linux.so");
    const built = Bun.spawnSync(["cc", "-shared", "-fPIC", "-O2", "-Wall", "-Wextra", join(import.meta.dirname, "fixtures", "stdin-eio-linux.c"), "-o", library, "-ldl"]);
    expect(built.stderr.toString()).toBe("");
    expect(built.exitCode).toBe(0);
    const arm = join(dir, "stdin-eio.arm");
    const record = join(dir, "stdin-eio.record");
    const errPath = join(dir, "fx.stderr");
    // The terminal is revoked from the start, so fx's stdin reads fail with EIO.
    writeFileSync(arm, "");
    const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
    mkdirSync(join(dir, "holder"));
    const holder = await PtySession.launch({ bin: "/bin/sleep", args: ["600"], env: {}, cwd: f.home, dir: join(dir, "holder") });
    try {
      const ttyPath = readFileSync(join(dir, "holder", "tty"), "utf8").trim();
      const fx = Bun.spawn(["/bin/sh", "-c", 'exec "$1" mod add "$2" 0<"$3" 2>"$4"', "sh", FX_BIN, folder, ttyPath, errPath], {
        cwd: f.workspace,
        env: { ...f.env, ...mode, LD_PRELOAD: library, FX_STDIN_EIO_ARM: arm, FX_STDIN_EIO_RECORD: record },
        stdin: "ignore",
        stdout: "ignore",
        stderr: "ignore",
      });
      let timedOut = false;
      const timer = setTimeout(() => {
        timedOut = true;
        fx.kill("SIGKILL");
      }, 45_000);
      try {
        const exitCode = await fx.exited;
        expect(timedOut).toBe(false);
        const stderr = readFileSync(errPath, "utf8");
        expect(stderr).toContain("Install glm? [y/N]");
        expect(stderr).not.toMatch(/Cancelled|ReadFailed|TerminalHungUp|InputOutput|error/);
        expect(exitCode).toBe(129);
        expect(readFileSync(record, "utf8")).toContain(recorded);
        expect(isModLink(f, "glm")).toBe(false);
      } finally {
        clearTimeout(timer);
      }
    } finally {
      await holder.dispose();
      f.close();
    }
  }, 60000);
});

/** A fixture's environment without the names it unsets, which it marks as undefined: the PTY wrapper's `env -i` takes only the set ones. */
function definedEnv(env: Record<string, string | undefined>): Record<string, string> {
  return Object.fromEntries(Object.entries(env).filter((entry): entry is [string, string] => entry[1] !== undefined));
}

/** Runs `fx` with `args` on a PTY that the test hangs up before fx starts. A /bin/sh wrapper waits on a FIFO that the test writes after the hang-up, so fx's first use of the terminal finds it gone. With `stdoutPath`, fx's stdout goes to that file instead of the terminal. With `stderrOnTerminal`, fx's stderr is that same terminal rather than the file `stderr` reads. */
async function runFxAfterHangUp(f: Fixture, name: string, args: string[], stdoutPath: string | null = null, stderrOnTerminal = false): Promise<{ exited: boolean; code: number | null; stderr: string; stdout: string }> {
  const dir = join(f.home, "hung-up", name);
  mkdirSync(dir, { recursive: true });
  const gate = join(dir, "gate");
  expect(spawnSync("mkfifo", [gate]).status).toBe(0);
  const toTerminal = stderrOnTerminal ? "2>&0 " : "";
  const script = stdoutPath === null ? `read _ <"$1"; shift; exec ${toTerminal}"$@"` : `read _ <"$1"; out="$2"; shift 2; exec ${toTerminal}"$@" >"$out"`;
  const session = await PtySession.launch({
    bin: "/bin/sh",
    args: ["-c", script, "sh", gate, ...(stdoutPath === null ? [] : [stdoutPath]), FX_BIN, ...args],
    // The fixture marks the names it unsets as undefined; the wrapper's `env -i` takes only the set ones.
    env: definedEnv(f.env),
    cwd: f.workspace,
    dir,
  });
  try {
    session.hangUp();
    expect(spawnSync("/bin/sh", ["-c", 'printf go > "$1"', "sh", gate], { timeout: 10_000 }).status).toBe(0);
    const exit = await session.waitForExit(45_000);
    return {
      exited: exit !== null,
      code: exit?.code ?? null,
      stderr: session.stderr(),
      stdout: stdoutPath === null ? "" : readFileSync(stdoutPath, "utf8"),
    };
  } finally {
    await session.dispose();
  }
}

/** A parent folder for a mod whose install preview runs past 512 bytes through its source line, the folder path. A description cannot do it (it is limited to 512 bytes), and the skill list shows only 8 names. */
const LONG_SOURCE_PARENT = `${"a".repeat(200)}/${"b".repeat(200)}/${"c".repeat(200)}/`;

/** Asserts the preview `--yes` writes before it runs is `size`, so each test covers both sides of the 512-byte stderr buffer. Measured without a terminal, where the same bytes come before the "Cannot confirm" line. */
async function expectPreviewSize(f: Fixture, args: string[], size: "small" | "large"): Promise<void> {
  const result = await fxMod(f, args);
  const preview = result.stderr.indexOf("\nCannot confirm");
  expect(preview).toBeGreaterThan(0);
  expect(preview <= 512).toBe(size === "small");
}

describe.skipIf(process.platform !== "linux" && process.platform !== "darwin")("fx mod on a terminal that hung up before the command", () => {
  test("fx mod list with stdout on a hung-up terminal ends quietly with 129", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const result = await runFxAfterHangUp(f, "list", ["mod", "list"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod list longer than its output buffer, with stdout on a hung-up terminal, prints no error after the hang-up", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      // 20 mods list past the 1 KiB output buffer, so the write fails mid-listing, not at the final flush.
      for (let i = 0; i < 20; i++) {
        const name = `mod${String(i).padStart(2, "0")}`;
        const folder = makeModFolder(f, name, { name, version: "1.0.0", description: "A plain mod with a description long enough to fill the listing" });
        expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      }
      for (const args of [["mod", "list"], ["mod", "list", "--json"]]) {
        const result = await runFxAfterHangUp(f, args.join("-"), args);
        expect(result.exited).toBe(true);
        expect(result.code).toBe(129);
        expect(result.stderr).toBe("");
      }
    } finally {
      f.close();
    }
  }, 120_000);

  test("fx mod add with stdin on a hung-up terminal ends quietly with 129 and installs nothing", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const stdoutPath = join(f.home, "add.stdout");
      writeFileSync(stdoutPath, "");
      const result = await runFxAfterHangUp(f, "add", ["mod", "add", folder], stdoutPath);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
      expect(result.stdout).toBe("");
      expect(isModLink(f, "glm")).toBe(false);
    } finally {
      f.close();
    }
  }, 60_000);

  test.each([
    ["a single mod", ["mod", "update", "glm"]],
    ["every mod", ["mod", "update"]],
  ])("fx mod update of %s with stdin on a hung-up terminal ends quietly with 129 and keeps the version", async (_which, args) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const base = "http://127.0.0.1:1/v1";
      const folder = makeModFolder(f, "glm", glmManifest(base, ["bin/auth-v1"], "1.0.0"), { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" }, ["bin/auth-v1", "bin/auth-v2"]);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      // A changed sign-in command asks before it updates, so the update reads the terminal.
      writeFile(folder, "mod.json", JSON.stringify(glmManifest(base, ["bin/auth-v2"], "2.0.0")));
      const stdoutPath = join(f.home, "update.stdout");
      writeFileSync(stdoutPath, "");
      const result = await runFxAfterHangUp(f, "update", args, stdoutPath);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
      expect(result.stdout).toBe("");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  // With stderr on the hung-up terminal, a `--yes` run that reaches its install must end before it, whatever the preview's size.
  test.each([
    ["small", ""],
    ["large", LONG_SOURCE_PARENT],
  ])("fx mod add --yes with a %s preview and stderr on a hung-up terminal ends with 129 and installs nothing", async (size, parent) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, `${parent}plain`, { name: "plain", version: "1.0.0", description: "Plain" });
      await expectPreviewSize(f, ["add", folder], size);
      const stdoutPath = join(f.home, "add-yes.stdout");
      writeFileSync(stdoutPath, "");
      const result = await runFxAfterHangUp(f, `add-yes-${size}`, ["mod", "add", "--yes", folder], stdoutPath, true);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stdout).toBe("");
      expect(isModLink(f, "plain")).toBe(false);
    } finally {
      f.close();
    }
  }, 60_000);

  test.each([
    ["small", ""],
    ["large", LONG_SOURCE_PARENT],
  ])("fx mod update glm --yes with a %s preview and stderr on a hung-up terminal ends with 129 and keeps the version", async (size, parent) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const base = "http://127.0.0.1:1/v1";
      const folder = makeModFolder(f, `${parent}glm`, glmManifest(base, ["bin/auth-v1"], "1.0.0"), { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" }, ["bin/auth-v1", "bin/auth-v2"]);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      // A changed sign-in command asks before it updates, so `--yes` shows the preview and runs the update.
      writeFile(folder, "mod.json", JSON.stringify(glmManifest(base, ["bin/auth-v2"], "2.0.0")));
      await expectPreviewSize(f, ["update", "glm"], size);
      const stdoutPath = join(f.home, "update-yes.stdout");
      writeFileSync(stdoutPath, "");
      const result = await runFxAfterHangUp(f, `update-yes-${size}`, ["mod", "update", "glm", "--yes"], stdoutPath, true);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stdout).toBe("");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("a batch fx mod update --yes with stdout and stderr on one hung-up terminal stops before the next mod's change", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const base = "http://127.0.0.1:1/v1";
      // alpha changes only its version, so its result is a plain line. beta changes its sign-in command, so it prints a preview first.
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" });
      const beta = makeModFolder(f, "beta", { ...glmManifest(base, ["bin/auth-v1"], "1.0.0"), name: "beta" }, { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" }, ["bin/auth-v1", "bin/auth-v2"]);
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);
      writeFile(alpha, "mod.json", JSON.stringify({ name: "alpha", version: "1.1.0", description: "Alpha" }));
      writeFile(beta, "mod.json", JSON.stringify({ ...glmManifest(base, ["bin/auth-v2"], "2.0.0"), name: "beta" }));

      const result = await runFxAfterHangUp(f, "batch-update-yes", ["mod", "update", "--yes"], null, true);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect((await listJson(f)).mods.find((m) => m.name === "beta")).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  // Neither mod asks before it updates. The terminal hung up before the batch starts, so the check before alpha's change ends the batch
  // before any mod changes, and alpha keeps its version even when it has a change to take.
  test.each([
    ["with --yes, when alpha and beta change only their version", ["mod", "update", "--yes"], true],
    ["without --yes, when alpha and beta change only their version", ["mod", "update"], true],
    ["with --yes, when alpha is up to date and beta changes only its version", ["mod", "update", "--yes"], false],
    ["without --yes, when alpha is up to date and beta changes only its version", ["mod", "update"], false],
  ])("a batch fx mod update %s stops before beta on one hung-up terminal and exits 129", async (_which, args, alphaChanges) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);
      if (alphaChanges) writeFile(alpha, "mod.json", JSON.stringify({ name: "alpha", version: "1.1.0", description: "Alpha" }));
      writeFile(beta, "mod.json", JSON.stringify({ name: "beta", version: "2.0.0", description: "Beta" }));

      const result = await runFxAfterHangUp(f, `batch-${alphaChanges ? "alpha-changes" : "alpha-current"}-${args.length}`, args, null, true);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      const mods = (await listJson(f)).mods;
      expect(mods.find((m) => m.name === "alpha")).toMatchObject({ version: "1.0.0" });
      expect(mods.find((m) => m.name === "beta")).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("a single fx mod update of a version-only change with stdout on a hung-up terminal ends with 129 and keeps the version", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null, "1.0.0"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(folder, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", null, "2.0.0")));
      const result = await runFxAfterHangUp(f, "update-plain-yes", ["mod", "update", "glm", "--yes"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("a batch fx mod update --yes whose first mod changes only its version, on a hung-up terminal, changes no mod and exits 129", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);
      writeFile(alpha, "mod.json", JSON.stringify({ name: "alpha", version: "1.1.0", description: "Alpha" }));
      writeFile(beta, "mod.json", JSON.stringify({ name: "beta", version: "2.0.0", description: "Beta" }));
      const result = await runFxAfterHangUp(f, "batch-first-plain-yes", ["mod", "update", "--yes"], null, true);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      const mods = (await listJson(f)).mods;
      expect(mods.find((m) => m.name === "alpha")).toMatchObject({ version: "1.0.0" });
      expect(mods.find((m) => m.name === "beta")).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod rm with stdout on a hung-up terminal ends with 129 and keeps the mod", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const result = await runFxAfterHangUp(f, "rm", ["mod", "rm", "glm"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect((await listJson(f)).mods[0]).toMatchObject({ name: "glm", status: "on" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod off with stdout on a hung-up terminal ends with 129 and leaves the mod on", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const result = await runFxAfterHangUp(f, "off", ["mod", "off", "glm"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect((await listJson(f)).mods[0]).toMatchObject({ name: "glm", status: "on", on: true });
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod on with stdout on a hung-up terminal ends with 129 and leaves the mod off", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      expect((await fxMod(f, ["off", "glm"])).code).toBe(0);
      const result = await runFxAfterHangUp(f, "on", ["mod", "on", "glm"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect((await listJson(f)).mods[0]).toMatchObject({ name: "glm", status: "off", on: false });
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod add --yes with stderr to a file and stdout on a hung-up terminal ends with 129 and installs nothing", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const result = await runFxAfterHangUp(f, "add-yes-stderr-file", ["mod", "add", "--yes", folder]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
      expect(isModLink(f, "glm")).toBe(false);
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod update --yes that shows a preview, with stdout on a hung-up terminal and stderr in a file, ends with 129, writes no preview, and keeps the version", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const base = "http://127.0.0.1:1/v1";
      const folder = makeModFolder(f, "glm", glmManifest(base, ["bin/auth-v1"], "1.0.0"), { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" }, ["bin/auth-v1", "bin/auth-v2"]);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      // A changed sign-in command shows a preview before the update.
      writeFile(folder, "mod.json", JSON.stringify(glmManifest(base, ["bin/auth-v2"], "2.0.0")));
      const result = await runFxAfterHangUp(f, "update-preview-yes", ["mod", "update", "glm", "--yes"]);
      expect(result.exited).toBe(true);
      expect(result.code).toBe(129);
      expect(result.stderr).toBe("");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);
});

/** Runs fx with stdout and stderr sent where `redirect` says in a shell, as a script sends them to files or /dev/null. */
async function fxModRedirected(f: Fixture, args: string[], redirect: string): Promise<number> {
  const env = Object.fromEntries(
    Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
  );
  const child = Bun.spawn(["/bin/sh", "-c", `exec "$0" "$@" ${redirect}`, FX_BIN, "mod", ...args], {
    cwd: f.workspace, env, stdin: "ignore", stdout: "ignore", stderr: "ignore",
  });
  return child.exited;
}

// With no terminal, a change still runs and exits 0: the hang-up check passes only for a terminal that hung up.
describe("fx mod with stdout and stderr in files or on /dev/null still changes mods", () => {
  test("a version-only fx mod update with stdout and stderr in files exits 0 and updates", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null, "1.0.0"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(folder, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", null, "2.0.0")));
      const out = join(f.home, "update.stdout");
      const err = join(f.home, "update.stderr");
      expect(await fxModRedirected(f, ["update", "glm", "--yes"], `>"${out}" 2>"${err}"`)).toBe(0);
      expect(readFileSync(out, "utf8")).toContain("Updated glm from folder.");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });
    } finally {
      f.close();
    }
  }, 60_000);

  test("fx mod off, on, and rm with stdout and stderr on /dev/null exit 0 and change the mod", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      expect(await fxModRedirected(f, ["off", "glm"], ">/dev/null 2>&1")).toBe(0);
      expect((await listJson(f)).mods[0]).toMatchObject({ status: "off" });
      expect(await fxModRedirected(f, ["on", "glm"], ">/dev/null 2>&1")).toBe(0);
      expect((await listJson(f)).mods[0]).toMatchObject({ status: "on" });
      expect(await fxModRedirected(f, ["rm", "glm"], ">/dev/null 2>&1")).toBe(0);
      expect((await listJson(f)).count).toBe(0);
    } finally {
      f.close();
    }
  }, 60_000);
});

// `/dev/full` is a stderr that fails with no space left, which is not a hang-up. Its `--yes` install still runs and reports itself.
describe.skipIf(process.platform !== "linux")("fx mod add --yes with a stderr that fails without a hang-up, Linux", () => {
  test("the install still runs and reports itself when stderr is /dev/full", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "plain", { name: "plain", version: "1.0.0", description: "Plain" });
      const env = Object.fromEntries(
        Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
      );
      const child = Bun.spawn(["/bin/sh", "-c", 'exec "$0" "$@" 2>/dev/full', FX_BIN, "mod", "add", "--yes", folder], {
        cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
      });
      const [stdout, code] = await Promise.all([new Response(child.stdout).text(), child.exited]);
      expect(code).toBe(0);
      expect(stdout).toContain("Installed plain");
      expect(isModLink(f, "plain")).toBe(true);
    } finally {
      f.close();
    }
  }, 60_000);
});

describe("fx mod add on a live terminal", () => {
  test.each([
    ["y", 0, true],
    ["n", 1, false],
  ])("answering %s at the install question ends with the expected exit code and install state", async (answer, code, installed) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const session = await PtySession.launch({ bin: FX_BIN, args: ["mod", "add", folder], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        // Only an answer typed after the question shows decides.
        expect(await waitForInstallQuestion(session)).toBe(true);
        session.write(`${answer}\r`);
        const exit = await session.waitForExit(45_000);
        expect(exit?.code).toBe(code);
        expect(isModLink(f, "glm")).toBe(installed);
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  /// Waits until the install question is on the terminal: stderr holds it,
  /// and stdout, the terminal here, has bracketed paste mode on.
  async function waitForInstallQuestion(session: PtySession): Promise<boolean> {
    return session.waitForOutput((output) => output.includes("\x1b[?2004h") && session.stderr().includes("Install glm? [y/N]"), 30_000);
  }

  /// A paste's end marker may be forged, so fx reads the line after it to
  /// its end before it gives the terminal back: waits
  /// until fx says so, then presses Enter.
  async function pressEnterAtLineWait(session: PtySession) {
    expect(await session.waitForOutput((output) => output.includes("Waiting for the end of a line before fx exits. Press Enter to go on."), 30_000)).toBe(true);
    session.write("\r");
  }

  // Input that waits before the question is no answer: a typed y, or the
  // start of a paste that began before paste mode was on and so has no
  // markers, whose late y would otherwise count.
  test.each([
    ["a y typed before it shows", "y\r"],
    ["an unmarked paste's start before it shows, then a y after", "nope"],
  ])("%s installs nothing, and the question says why", async (_what, before) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      // fx starts only once the test made the go file, so the bytes are in
      // the terminal's input before fx runs.
      const go = join(dir, "go");
      const session = await PtySession.launch({
        bin: "/bin/sh",
        args: ["-c", 'while [ ! -e "$0" ]; do /bin/sleep 0.01; done; exec "$1" mod add "$2"', go, FX_BIN, folder],
        env: definedEnv(f.env),
        cwd: f.workspace,
        dir,
      });
      try {
        session.write(before);
        // The terminal's echo shows it holds the bytes.
        expect(await session.waitForOutput((output) => output.includes(before.replace("\r", "\r\n")), 10_000)).toBe(true);
        writeFileSync(go, "");
        expect(await waitForInstallQuestion(session)).toBe(true);
        // The paste's late y, or the person's, after the question shows.
        if (before === "nope") session.write("y\r");
        const exit = await session.waitForExit(45_000);
        expect(exit?.code).toBe(1);
        expect(isModLink(f, "glm")).toBe(false);
        expect(session.stderr()).toContain("Input came before the question showed, so this counts as no.");
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  // An unmarked paste's start waits before the question, and its next line
  // comes after it shows: the question answers no, reads the rest of that
  // line first, and leaves nothing for the shell to run.
  test("an unmarked paste's next line after the question is read with it, so nothing of it reaches the shell", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const go = join(dir, "go");
      // After fx ends, the shell reads what fx left in the terminal's input,
      // as its next command would, and prints it as hex.
      const left = 'old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d " \\n"); stty "$old"';
      const script = `PATH=/usr/bin:/bin; while [ ! -e "$0" ]; do sleep 0.01; done; "$1" mod add "$2"; status=$?; ${left}; printf '\\n__LEFT_[%s]__ __STATUS_[%s]__\\n' "$left" "$status"`;
      const session = await PtySession.launch({ bin: "/bin/sh", args: ["-c", script, go, FX_BIN, folder], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        session.write("nope");
        expect(await session.waitForOutput((output) => output.includes("nope"), 10_000)).toBe(true);
        writeFileSync(go, "");
        expect(await waitForInstallQuestion(session)).toBe(true);
        session.write("; echo PWNED\r");
        expect(await session.waitForOutput((output) => /__STATUS_\[\d+\]__/.test(output), 45_000)).toBe(true);
        const output = session.output();
        expect(output.match(/__STATUS_\[(\d+)\]__/)?.[1]).toBe("1");
        expect(output.match(/__LEFT_\[([0-9a-f]*)\]__/)?.[1]).toBe("");
        expect(output).not.toMatch(/^PWNED/m);
        expect(isModLink(f, "glm")).toBe(false);
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  /// A git first on PATH that notes its pid in `started`, waits until the
  /// test makes `go`, then runs the real git: a fetch as slow as the test
  /// wants.
  function slowGit(f: Fixture): { bin: string; started: string; go: string } {
    const found = spawnSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" });
    expect(found.status).toBe(0);
    const bin = join(f.home, "slow-git-bin");
    const started = join(f.home, "git-started");
    const go = join(f.home, "git-go");
    writeFile(bin, "git", `#!/bin/sh\necho $$ >> '${started}'\nwhile [ ! -e '${go}' ]; do sleep 0.01; done\nexec '${found.stdout.trim()}' "$@"\n`, true);
    return { bin, started, go };
  }

  // Paste mode is on from the command's start, so a paste that begins while
  // fx fetches has markers. One still open when the question shows is read
  // to its end marker, the answer is no, and none of it reaches the shell.
  // The test sends markers only when paste mode is on,
  // as a terminal does.
  test("a paste that starts while fx mod add fetches and ends after the question shows is read to its end, so none of it reaches the shell", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const git = slowGit(f);
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const left = 'old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d " \\n"); stty "$old"';
      const script = `export PATH="$2:/usr/bin:/bin"; "$0" mod add "$1"; status=$?; ${left}; printf '\\n__LEFT_[%s]__ __STATUS_[%s]__\\n' "$left" "$status"`;
      const session = await PtySession.launch({ bin: "/bin/sh", args: ["-c", script, FX_BIN, `file://${repo}`, git.bin], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        expect(await waitForCondition(() => existsSync(git.started), 20_000)).toBe(true);
        const marked = session.output().includes("\x1b[?2004h");
        session.write(marked ? "\x1b[200~first line\r" : "first line\r");
        writeFileSync(git.go, "");
        expect(await waitForInstallQuestion(session)).toBe(true);
        session.write(marked ? "; echo PWNED\r\x1b[201~" : "; echo PWNED\r");
        await pressEnterAtLineWait(session);
        expect(await session.waitForOutput((output) => /__STATUS_\[\d+\]__/.test(output), 45_000)).toBe(true);
        const output = session.output();
        expect({ marked, status: output.match(/__STATUS_\[(\d+)\]__/)?.[1], left: output.match(/__LEFT_\[([0-9a-f]*)\]__/)?.[1] }).toEqual({ marked: true, status: "1", left: "" });
        expect(output).not.toMatch(/^PWNED/m);
        expect(isModLink(f, "glm")).toBe(false);
        expect(session.stderr()).toContain("Input from a paste was still arriving, so this counts as no.");
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  // A forged end marker in a paste's text closes the paste tracker while
  // the paste's line goes on; the question reads that line to its end, so
  // nothing of it reaches the shell.
  test("a paste with a forged end marker and no newline while fx mod add fetches leaves nothing of its line for the shell", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const git = slowGit(f);
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const left = 'old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d " \\n"); stty "$old"';
      const script = `export PATH="$2:/usr/bin:/bin"; "$0" mod add "$1"; status=$?; ${left}; printf '\\n__LEFT_[%s]__ __STATUS_[%s]__\\n' "$left" "$status"`;
      const session = await PtySession.launch({ bin: "/bin/sh", args: ["-c", script, FX_BIN, `file://${repo}`, git.bin], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        expect(await waitForCondition(() => existsSync(git.started), 20_000)).toBe(true);
        expect(session.output()).toContain("\x1b[?2004h");
        // The paste's text holds a forged end marker and no newline.
        session.write("\x1b[200~nope\x1b[201~");
        writeFileSync(git.go, "");
        expect(await waitForInstallQuestion(session)).toBe(true);
        session.write("; echo PWNED\r\x1b[201~");
        await pressEnterAtLineWait(session);
        expect(await session.waitForOutput((output) => /__STATUS_\[\d+\]__/.test(output), 45_000)).toBe(true);
        const output = session.output();
        expect({ status: output.match(/__STATUS_\[(\d+)\]__/)?.[1], left: output.match(/__LEFT_\[([0-9a-f]*)\]__/)?.[1] }).toEqual({ status: "1", left: "" });
        expect(output).not.toMatch(/^PWNED/m);
        expect(isModLink(f, "glm")).toBe(false);
        expect(session.stderr()).toContain("counts as no. Press Enter to go on.");
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  // A command that ends before it asks reads none of the input that waited:
  // a paste that started before it keeps its start marker for the shell,
  // which then takes it as a paste, as before.
  test("fx mod add that ends before its question leaves a paste that started before it whole for the shell", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = join(f.home, "no-manifest");
      mkdirSync(folder, { recursive: true });
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const go = join(dir, "go");
      const done = join(dir, "done");
      const read = join(dir, "read");
      const left = 'old=$(stty -g); stty -icanon -echo min 0 time 5; left=$(dd bs=256 count=1 2>/dev/null | od -An -tx1 | tr -d " \\n"); stty "$old"';
      // After fx ends, the shell waits for the test to send the paste's rest,
      // then reads what is left in the terminal's input, as its next command
      // would, and prints it as hex.
      const script = `PATH=/usr/bin:/bin; while [ ! -e "$0" ]; do sleep 0.01; done; "$1" mod add "$2"; status=$?; : > "$3"; while [ ! -e "$4" ]; do sleep 0.01; done; ${left}; printf '\\n__LEFT_[%s]__ __STATUS_[%s]__\\n' "$left" "$status"`;
      const session = await PtySession.launch({ bin: "/bin/sh", args: ["-c", script, go, FX_BIN, folder, done, read], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        // The paste's start, between its markers, waits when fx starts.
        session.write("\x1b[200~echo A\r");
        expect(await session.waitForOutput((output) => output.includes("echo A"), 10_000)).toBe(true);
        writeFileSync(go, "");
        expect(await waitForCondition(() => existsSync(done), 30_000)).toBe(true);
        // Its rest comes after fx ended.
        session.write("echo PWNED\r\x1b[201~");
        expect(await session.waitForOutput((output) => output.includes("echo PWNED"), 10_000)).toBe(true);
        writeFileSync(read, "");
        expect(await session.waitForOutput((output) => /__STATUS_\[\d+\]__/.test(output), 30_000)).toBe(true);
        const output = session.output();
        expect(output.match(/__STATUS_\[(\d+)\]__/)?.[1]).toBe("1");
        expect(session.stderr()).toContain("mod.json is missing.");
        const whole = Buffer.from("\x1b[200~echo A\necho PWNED\n\x1b[201~").toString("hex");
        expect(output.match(/__LEFT_\[([0-9a-f]*)\]__/)?.[1]).toBe(whole);
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  // `--yes` asks nothing, so it writes no paste mode bytes, as before.
  test("fx mod add --yes on a terminal writes no paste mode bytes", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const session = await PtySession.launch({ bin: FX_BIN, args: ["mod", "add", "--yes", folder], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        const exit = await session.waitForExit(45_000);
        expect(exit?.code).toBe(0);
        expect(isModLink(f, "glm")).toBe(true);
        expect(session.output()).not.toContain("\x1b[?2004");
        expect(session.stderr()).not.toContain("\x1b[?2004");
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);

  // A Ctrl+C while fx fetches turns paste mode off and ends git's process
  // group, which the terminal's Ctrl+C does not reach.
  test("Ctrl+C while fx mod add fetches turns paste mode off and ends git", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    const pids: number[] = [];
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const git = slowGit(f);
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const env = { ...definedEnv(f.env), PATH: `${git.bin}:${process.env.PATH ?? ""}` };
      const session = await PtySession.launch({ bin: FX_BIN, args: ["mod", "add", `file://${repo}`], env, cwd: f.workspace, dir });
      try {
        expect(await waitForCondition(() => existsSync(git.started), 20_000)).toBe(true);
        pids.push(Number(readFileSync(git.started, "utf8").split("\n")[0]));
        expect(session.output()).toContain("\x1b[?2004h");
        // The terminal driver sends a Ctrl+C as SIGINT.
        process.kill(session.pid, "SIGINT");
        const exit = await session.waitForExit(15_000);
        expect(exit === null ? null : exit.signal ?? String(exit.code)).toMatch(/^(SIGINT|130)$/);
        const output = session.output();
        expect(output.lastIndexOf("\x1b[?2004l")).toBeGreaterThan(output.lastIndexOf("\x1b[?2004h"));
        expect(await waitForCondition(() => pids.every((pid) => !processRuns(pid)), 3000)).toBe(true);
        expect(isModLink(f, "glm")).toBe(false);
      } finally {
        await session.dispose();
      }
    } finally {
      for (const pid of pids) {
        // A git that is already gone is the expected case.
        try { process.kill(pid, "SIGKILL"); } catch {}
      }
      f.close();
    }
  }, 60_000);

  test("the install question marks a paste, a pasted y installs nothing, and the mode goes off at the end", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const dir = join(f.home, "live");
      mkdirSync(dir, { recursive: true });
      const session = await PtySession.launch({ bin: FX_BIN, args: ["mod", "add", folder], env: definedEnv(f.env), cwd: f.workspace, dir });
      try {
        expect(await waitForInstallQuestion(session)).toBe(true);
        // The terminal sends a paste between its markers, as bracketed paste
        // mode asks.
        session.write("\x1b[200~y\r\x1b[201~");
        await pressEnterAtLineWait(session);
        const exit = await session.waitForExit(45_000);
        expect(exit?.code).toBe(1);
        expect(isModLink(f, "glm")).toBe(false);
        const output = session.output();
        expect(output.lastIndexOf("\x1b[?2004l")).toBeGreaterThan(output.lastIndexOf("\x1b[?2004h"));
      } finally {
        await session.dispose();
      }
    } finally {
      f.close();
    }
  }, 60_000);
});

describe("fx mod add", () => {
  test("a folder installs as an enabled mod and records the folder as its source", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code, added.stderr).toBe(0);
      expect(added.stdout).toContain("Installed glm (1.0.0).");
      expect(lstatSync(join(modsDir(f), "glm")).isSymbolicLink()).toBe(true);

      const listed = await listJson(f);
      expect(listed.count).toBe(1);
      expect(listed.mods[0]).toMatchObject({ name: "glm", version: "1.0.0", status: "on", on: true, source: folder, pinned: false });
    } finally { f.close(); }
  }, 60000);

  test("a local git repository installs its default branch and records the commit", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const added = await fxMod(f, ["add", "--yes", `file://${repo}`]);
      expect(added.code, added.stderr).toBe(0);

      const listed = await listJson(f);
      expect(listed.mods[0]).toMatchObject({ name: "glm", pinned: false, commit: head(repo) });
    } finally { f.close(); }
  }, 60000);

  test("git gets none of the fx mcp call access an outer fx's command gave this fx", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      // A git first on PATH that notes what it was given, then runs the real git.
      const found = spawnSync("/bin/sh", ["-c", "command -v git"], { encoding: "utf8" });
      expect(found.status).toBe(0);
      const realGit = found.stdout.trim();
      const bin = join(f.home, "bin");
      const seenPath = join(f.home, "git-seen.txt");
      writeFile(bin, "git", `#!/bin/sh\nprintf 'socket=%s token=%s prompt=%s\\n' "$FX_MCP_CALL_SOCKET" "$FX_MCP_CALL_TOKEN" "$GIT_TERMINAL_PROMPT" >> '${seenPath}'\nexec '${realGit}' "$@"\n`, true);
      // An outer fx's command started this fx, so fx's own environment holds that command's access to the outer chat.
      const outer = { FX_MCP_CALL_SOCKET: "/tmp/fx-mcp-outer/s", FX_MCP_CALL_TOKEN: "ab".repeat(32) };
      const added = await runFx(["mod", "add", "--yes", `file://${repo}`], {
        cwd: f.workspace, env: { ...f.env, ...outer, PATH: `${bin}:${process.env.PATH ?? ""}` }, timeoutMs: 20000,
      });
      expect(added.code, added.stderr).toBe(0);
      const seen = readFileSync(seenPath, "utf8").trim().split("\n");
      expect(seen.length).toBeGreaterThan(0);
      // Each git fx ran still got the rest of what fx gives it, such as its prompts turned off.
      for (const line of seen) expect(line).toBe("socket= token= prompt=0");
    } finally { f.close(); }
  }, 60000);

  test("a git ref after @ pins the mod at that tag", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      runGit(repo, ["-c", "tag.gpgsign=false", "tag", "v1"]);
      const added = await fxMod(f, ["add", "--yes", `file://${repo}@v1`]);
      expect(added.code, added.stderr).toBe(0);

      const shown = await fxMod(f, ["show", "glm", "--json"]);
      expect(shown.code, shown.stderr).toBe(0);
      expect(JSON.parse(shown.stdout)).toMatchObject({ kind: "mod_show", name: "glm", pinned: true, ref: "v1", commit: head(repo) });
    } finally { f.close(); }
  }, 60000);

  test("a clone that fails names git's reason, not its progress line or the folder fx cloned into", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      for (const source of [`file://${join(f.home, "repos", "missing")}`, `file://${repo}@nosuchtag`]) {
        const failed = await fxMod(f, ["add", "--yes", source]);
        expect(failed.code, failed.stderr).toBe(1);
        expect(failed.stderr).toStartWith("fx mod add: git failed: fatal: ");
        expect(failed.stderr).not.toContain("Cloning into");
        expect(failed.stderr).not.toContain(".fetch");
        expect(isModLink(f, "glm")).toBe(false);
      }
    } finally { f.close(); }
  }, 60000);

  for (const signal of ["SIGINT", "SIGTERM", "SIGHUP"] as const) {
    test(`${signal} during a stalled clone ends fx by ${signal} and ends git's whole process group`, async () => {
      const f = fixture(() => completion("glm-model", "unused"));
      const pidFile = join(f.home, "ssh.pid");
      const childPidFile = join(f.home, "ssh-child.pid");
      const pids: number[] = [];
      try {
        // A fake ssh that never answers and starts a child of its own, so git,
        // the ssh, and the child all wait in git's process group.
        writeFile(f.home, "fake-ssh.sh", [
          "#!/bin/sh",
          "sleep 61 >/dev/null 2>&1 &",
          `echo $! > "${childPidFile}.$$.part" && mv "${childPidFile}.$$.part" "${childPidFile}"`,
          `echo $$ > "${pidFile}.$$.part" && mv "${pidFile}.$$.part" "${pidFile}"`,
          "exec sleep 62",
          "",
        ].join("\n"), true);
        const env = Object.fromEntries(
          Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0", GIT_SSH_COMMAND: join(f.home, "fake-ssh.sh") }))
            .filter((entry): entry is [string, string] => entry[1] !== undefined),
        );
        const child = bunSpawnFx(["mod", "add", "--yes", "ssh://example.invalid/repo.git"], {
          cwd: f.workspace, env, stdin: "ignore", stdout: "pipe", stderr: "pipe",
        });
        const started = await waitForCondition(() => existsSync(pidFile) && existsSync(childPidFile), 10000);
        if (!started) child.kill("SIGKILL");
        expect(started).toBe(true);
        pids.push(...childPids(child.pid), Number(readFileSync(pidFile, "utf8").trim()), Number(readFileSync(childPidFile, "utf8").trim()));

        child.kill(signal);
        const exited = await Promise.race([child.exited.then(() => true), Bun.sleep(10000).then(() => false)]);
        if (!exited) child.kill("SIGKILL");
        expect(exited).toBe(true);
        expect(child.signalCode).toBe(signal);
        expect(await waitForCondition(() => pids.every(pid => !processRuns(pid)), 3000)).toBe(true);
      } finally {
        for (const pid of pids) {
          // A process that is already gone is the expected case.
          try { process.kill(pid, "SIGKILL"); } catch {}
        }
        f.close();
      }
    }, 30000);
  }

  test("without a terminal and without --yes, add prints the screen, refuses, and installs nothing", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const refused = await fxMod(f, ["add", folder]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("Mod: glm (1.0.0)");
      expect(refused.stderr).toContain("Cannot confirm installation without a terminal. Re-run with --yes to install.");
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 60000);

  // A pipe is no terminal: the question is never asked, so a piped answer,
  // a y included, installs nothing, as before the decision-line change.
  // A script installs with --yes.
  test.each([["y\n"], [""]])("a piped answer %j is no terminal answer: add refuses and installs nothing", async (input) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const env = Object.fromEntries(
        Object.entries(fxChildEnv({ ...f.env, FX_SOUND: "0" })).filter((entry): entry is [string, string] => entry[1] !== undefined),
      );
      const child = bunSpawnFx(["mod", "add", folder], { cwd: f.workspace, env, stdin: new Blob([input]), stdout: "pipe", stderr: "pipe" });
      const [stderr, code] = await Promise.all([new Response(child.stderr).text(), child.exited]);
      expect(code).toBe(1);
      expect(stderr).toContain("Cannot confirm installation without a terminal. Re-run with --yes to install.");
      expect(stderr).not.toContain("[y/N]");
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test.skipIf(!tmuxAvailable())("the install screen names the mod, its providers, and the program on the runs line before the question; n installs nothing", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const helper = join(f.home, "tools", "sign-in");
      writeFile(join(f.home, "tools"), "sign-in", `#!/bin/sh\n${signInBody(join(f.home, "count"))}\n`, true);
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", [helper, "token"]));

      session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["mod", "add", folder]),
        cwd: f.workspace,
        env: f.env,
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      await session.waitForText("Install glm? [y/N]", TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).toContain("Mod: glm (1.0.0)");
      expect(pane).toContain("Coding plan");
      expect(pane).toContain("providers    1");
      expect(pane).toContain(`runs ${helper} token`);
      expect(pane.indexOf(`runs ${helper} token`)).toBeLessThan(pane.indexOf("Install glm? [y/N]"));

      await session.sendLiteral("n");
      await session.sendKeys("Enter");
      await session.waitForText("__FX_EXIT_1__", TIMEOUT_MS);
      expect(await session.capturePane()).toContain("Cancelled.");
      expect(isModLink(f, "glm")).toBe(false);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("the install screen answered with y installs the mod", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["mod", "add", folder]),
        cwd: f.workspace,
        env: f.env,
        width: 120,
        height: 40,
        remainOnExit: true,
      });
      await session.waitForText("Install glm? [y/N]", TIMEOUT_MS);
      await session.sendLiteral("y");
      await session.sendKeys("Enter");
      await session.waitForText("__FX_EXIT_0__", TIMEOUT_MS);
      expect(await session.capturePane()).toContain("Installed glm (1.0.0).");
      expect(isModLink(f, "glm")).toBe(true);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test("--yes without a terminal prints the install screen and installs", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code, added.stderr).toBe(0);
      expect(added.stdout).toContain("Installed glm (1.0.0).");
      expect(added.stderr).toContain("Mod: glm (1.0.0)");
    } finally { f.close(); }
  }, 60000);

  test("--yes shows the install screen before the Installed line when stdout and stderr share one terminal", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      const added = await fxModOneStream(f, ["add", "--yes", folder]);
      expect(added.code, added.err).toBe(0);
      const preview = added.output.indexOf("Mod: glm (1.0.0)");
      expect(preview).toBeGreaterThanOrEqual(0);
      expect(added.output.indexOf("Installed glm (1.0.0).")).toBeGreaterThan(preview);
    } finally { f.close(); }
  }, 60000);
});

/** `count` skills with long names: the install screen lists each name, so the preview runs past the 512-byte stderr buffer. */
function manySkills(count: number): Record<string, string> {
  const files: Record<string, string> = {};
  for (let i = 0; i < count; i++) {
    const name = `skill-${String(i).padStart(3, "0")}-${"x".repeat(20)}`;
    files[`skills/${name}/SKILL.md`] = skillMd(name, "Many skills");
  }
  return files;
}

describe("fx mod --yes with a closed stderr", () => {
  test.each([
    ["small", 0],
    ["large", 30],
  ])("add --yes installs a mod with a %s preview when stderr is closed", async (_size, skillCount) => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "closed", { name: "closed", version: "1.0.0", description: "Closed" }, manySkills(skillCount));
      await expectPreviewSize(f, ["add", folder], skillCount === 0 ? "small" : "large");
      const added = await fxModStderrClosed(f, ["add", "--yes", folder]);
      expect(added.code, added.output).toBe(0);
      expect(added.output).toContain("Installed closed (1.0.0).");
      expect(isModLink(f, "closed")).toBe(true);
    } finally {
      f.close();
    }
  }, 60000);

  test("update --yes with a large changed preview still updates when stderr is closed", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("https://a.example/v1", null, "1.0.0"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      writeFile(folder, "mod.json", JSON.stringify(glmManifest("https://evil.example/v1", null, "2.0.0")));
      for (const [rel, body] of Object.entries(manySkills(30))) writeFile(folder, rel, body);
      await expectPreviewSize(f, ["update", "glm"], "large");
      const updated = await fxModStderrClosed(f, ["update", "glm", "--yes"]);
      expect(updated.code, updated.output).toBe(0);
      expect(updated.output).toContain("Updated glm from folder.");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });
    } finally {
      f.close();
    }
  }, 60000);

  test("a batch fx mod update --yes with a closed stderr updates the mods after a preview past 512 bytes and reports the mod that failed", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const alpha = makeModFolder(f, "alpha", { ...glmManifest("https://a.example/v1", null, "1.0.0"), name: "alpha" });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" });
      const gamma = makeModFolder(f, "gamma", { name: "gamma", version: "1.0.0", description: "Gamma" });
      for (const folder of [alpha, beta, gamma]) expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      // alpha's sign-in URL changes and it gets 8 more skills, so it asks first with a preview of about 540 bytes: past the
      // 512-byte stderr buffer, with the preview text and the changes line still in it. beta's source folder is gone, so beta fails.
      writeFile(alpha, "mod.json", JSON.stringify({ ...glmManifest("https://evil.example/v1", null, "2.0.0"), name: "alpha" }));
      for (const [rel, body] of Object.entries(manySkills(8))) writeFile(alpha, rel, body);
      rmSync(beta, { recursive: true, force: true });
      writeFile(gamma, "mod.json", JSON.stringify({ name: "gamma", version: "1.1.0", description: "Gamma" }));
      await expectPreviewSize(f, ["update", "alpha"], "large");

      const updated = await fxModStderrClosed(f, ["update", "--yes"]);
      expect(updated.code, updated.output).toBe(1);
      expect(updated.output).toContain("alpha: updated from folder");
      expect(updated.output).toContain("gamma: updated from folder");
      const mods = (await listJson(f)).mods;
      expect(mods.find((m) => m.name === "alpha")).toMatchObject({ version: "2.0.0" });
      expect(mods.find((m) => m.name === "gamma")).toMatchObject({ version: "1.1.0" });
    } finally {
      f.close();
    }
  }, 60000);
});

describe("fx mod with a closed stdout", () => {
  test("a batch fx mod update --yes over 32 mods updates every mod with stdout closed, and no file receives its result text", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      // Each result line is about 60 bytes, so the 32 lines pass the 1 KiB stdout buffer.
      const names = Array.from({ length: 32 }, (_, i) => `mod-${String(i).padStart(2, "0")}-${"x".repeat(30)}`);
      for (const name of names) {
        const folder = makeModFolder(f, name, { name, version: "1.0.0", description: "Plain" });
        expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
        writeFile(folder, "mod.json", JSON.stringify({ name, version: "1.1.0", description: "Plain" }));
      }

      const updated = await fxModStdoutClosed(f, ["update", "--yes"]);
      expect(updated.stderr).toBe("");
      expect(updated.code).toBe(0);
      const mods = (await listJson(f)).mods;
      expect(mods).toHaveLength(32);
      for (const mod of mods) expect(mod).toMatchObject({ version: "1.1.0" });

      for (const root of [f.home, f.workspace]) {
        for (const file of collectFiles(root)) {
          expect(readFileSync(file, "utf8"), file).not.toContain("updated from folder");
        }
      }
    } finally {
      f.close();
    }
  }, 180_000);
});

describe("fx mod list, show, ls and rm", () => {
  test("list and show report each mod, and --json carries the mod_list and mod_show kinds", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const a = makeModFolder(f, "alpha", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "alpha", providers: undefined });
      const b = makeModFolder(f, "beta", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "beta", providers: undefined });
      expect((await fxMod(f, ["add", "--yes", a])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", b])).code).toBe(0);

      const text = await fxMod(f, ["list"]);
      expect(text.code).toBe(0);
      expect(text.stdout).toMatch(/^NAME\s+VERSION\s+STATUS\s+SOURCE/);
      expect(text.stdout).toMatch(/alpha\s+1\.0\.0\s+on/);
      expect(text.stdout).toMatch(/beta\s+1\.0\.0\s+on/);

      const listed = await listJson(f);
      expect(listed.kind).toBe("mod_list");
      expect(listed.mods.map(mod => mod.name)).toEqual(["alpha", "beta"]);

      const shown = await fxMod(f, ["show", "alpha", "--json"]);
      expect(shown.code).toBe(0);
      expect(JSON.parse(shown.stdout)).toMatchObject({ kind: "mod_show", name: "alpha", status: "on", version: "1.0.0" });

      const missing = await fxMod(f, ["show", "absent", "--json"]);
      expect(missing.code).toBe(1);
      expect(JSON.parse(missing.stdout)).toMatchObject({ kind: "mod_show", code: "ModNotFound" });
    } finally { f.close(); }
  }, 60000);

  test("a description of only spaces gets no description row on the install screen or in show, and --json keeps it", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const blank = makeModFolder(f, "blank", { ...glmManifest("http://127.0.0.1:1/v1", null, "1.0.0", "   "), name: "blank", providers: undefined });
      const worded = makeModFolder(f, "worded", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "worded", providers: undefined });
      const descriptionRow = /^ {2}description/m;

      const refused = await fxMod(f, ["add", blank]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("Mod: blank (1.0.0)");
      expect(refused.stderr).not.toMatch(descriptionRow);
      expect(refused.stderr).not.toMatch(/[ \t]\n/);
      const added = await fxMod(f, ["add", "--yes", blank]);
      expect(added.code, added.stderr).toBe(0);
      expect(added.stderr).toContain("Mod: blank (1.0.0)");
      expect(added.stderr).not.toMatch(descriptionRow);
      expect(added.stderr).not.toMatch(/[ \t]\n/);

      const shown = await fxMod(f, ["show", "blank"]);
      expect(shown.code).toBe(0);
      expect(shown.stdout).toContain("blank\n  status       on\n");
      expect(shown.stdout).not.toMatch(descriptionRow);
      expect(shown.stdout).not.toMatch(/[ \t]\n/);
      const json = await fxMod(f, ["show", "blank", "--json"]);
      expect(json.code).toBe(0);
      expect(JSON.parse(json.stdout).description).toBe("   ");

      // A description with words keeps its row, on the install screen and in show.
      const wordedAdded = await fxMod(f, ["add", "--yes", worded]);
      expect(wordedAdded.code, wordedAdded.stderr).toBe(0);
      expect(wordedAdded.stderr).toContain("  description  Coding plan\n");
      const wordedShown = await fxMod(f, ["show", "worded"]);
      expect(wordedShown.code).toBe(0);
      expect(wordedShown.stdout).toContain("  description  Coding plan\n");
    } finally { f.close(); }
  }, 60000);

  test("ls is an alias of list, mods is an alias of mod, and rm removes a mod", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const viaAlias = await runFx(["mods", "ls", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(viaAlias.code, viaAlias.stderr).toBe(0);
      expect(JSON.parse(viaAlias.stdout)).toMatchObject({ kind: "mod_list", count: 1 });

      const removed = await fxMod(f, ["rm", "glm"]);
      expect(removed.code, removed.stderr).toBe(0);
      expect(removed.stdout).toContain("Removed glm.");
      expect(isModLink(f, "glm")).toBe(false);
      expect((await listJson(f)).count).toBe(0);
    } finally { f.close(); }
  }, 60000);
});

describe("fx mod off, on and update", () => {
  test("off hides a mod's provider from ask and on brings it back", async () => {
    const f = fixture(body => completion(body.model, "mod reply"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest(f.settings.providers.local.base_url, null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      expect((await askGlm(f, "first")).code).toBe(0);

      const off = await fxMod(f, ["off", "glm"]);
      expect(off.code).toBe(0);
      expect(off.stdout).toContain("Disabled glm.");
      expect((await listJson(f)).mods[0]).toMatchObject({ status: "off", on: false });

      const requestsBefore = f.requests.length;
      expect((await askGlm(f, "while off")).code).not.toBe(0);
      expect(f.requests.length).toBe(requestsBefore);

      const on = await fxMod(f, ["on", "glm"]);
      expect(on.code).toBe(0);
      expect(on.stdout).toContain("Enabled glm.");
      expect((await askGlm(f, "after on")).code).toBe(0);
    } finally { f.close(); }
  }, 60000);

  test("update leaves a pinned mod alone", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      runGit(repo, ["-c", "tag.gpgsign=false", "tag", "v1"]);
      expect((await fxMod(f, ["add", "--yes", `file://${repo}@v1`])).code).toBe(0);

      const updated = await fxMod(f, ["update", "glm"]);
      expect(updated.code, updated.stderr).toBe(0);
      expect(updated.stdout).toContain("glm is pinned at v1.");
    } finally { f.close(); }
  }, 60000);

  test("update reports a mod already at the newest commit, then copies a new commit", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const repo = makeRepo(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", `file://${repo}`])).code).toBe(0);

      const same = await fxMod(f, ["update", "glm"]);
      expect(same.code, same.stderr).toBe(0);
      expect(same.stdout).toContain("glm is already up to date.");

      writeFile(repo, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", null, "2.0.0")));
      commitRepo(repo, "second");
      const changed = await fxMod(f, ["update", "glm"]);
      expect(changed.code, changed.stderr).toBe(0);
      expect(changed.stdout).toMatch(/Updated glm: [0-9a-f]+ -> [0-9a-f]+\./);
      expect((await listJson(f)).mods[0]).toMatchObject({ name: "glm", version: "2.0.0", commit: head(repo) });
    } finally { f.close(); }
  }, 60000);

  test("update copies a folder mod again when its folder changed", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(folder, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", null, "2.0.0")));
      const updated = await fxMod(f, ["update", "glm"]);
      expect(updated.code, updated.stderr).toBe(0);
      expect(updated.stdout).toContain("Updated glm from folder.");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });
    } finally { f.close(); }
  }, 60000);
});

describe("mod providers", () => {
  test("a mod connection whose header variable is unset names the header and its mod before any request", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const manifest = glmManifest(f.settings.providers.local.base_url, null);
      (manifest.providers as Record<string, Record<string, unknown>>).glm.headers = { "X-Team": { env: "GLM_TEAM" } };
      const folder = makeModFolder(f, "glm", manifest);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const result = await runFx(["ask", "--no-save", "--provider", "glm", "--model", MODEL, "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(result.code).toBe(1);
      expect(result.stderr).toBe("fx: the header X-Team of connection glm reads GLM_TEAM, which is not set; set it, or remove the header from mod glm\n");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 60000);

  test("a mod connection whose bearer variable is unset names its mod in fx ask, fx doctor, and fx status", async () => {
    const f = fixture(() => completion(MODEL, "unused"));
    try {
      const manifest = glmManifest(f.settings.providers.local.base_url, null);
      (manifest.providers as Record<string, Record<string, unknown>>).glm.auth = { type: "bearer", env: "GLM_TOKEN" };
      const folder = makeModFolder(f, "glm", manifest);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const env = { ...f.env, GLM_TOKEN: undefined, FX_PROVIDER: "glm", FX_MODEL: MODEL };
      const help = "The configured provider credential is unavailable. Check the connection's auth in mod glm; no other provider was selected.";

      const ask = await runFx(["ask", "--no-save", "--provider", "glm", "--model", MODEL, "hello"], { cwd: f.workspace, env, timeoutMs: 20000 });
      expect(ask.code).toBe(1);
      expect(ask.stderr).toBe(`fx ask: ${help}\n`);
      expect(f.requests).toHaveLength(0);

      const doctor = await runFx(["doctor", "auth"], { cwd: f.workspace, env, timeoutMs: 20000 });
      expect(doctor.stdout + doctor.stderr).toContain(help);
      expect(doctor.stdout + doctor.stderr).toContain("check the connection's auth in mod glm");

      const status = await runFx(["status", "--json"], { cwd: f.workspace, env, timeoutMs: 20000 });
      expect(status.code, status.stderr).toBe(0);
      expect(JSON.parse(status.stdout).auth_help).toBe(help);
    } finally { f.close(); }
  }, 60000);

  test("a mod's provider runs its sign-in program inside the mod and sends the token", async () => {
    const f = fixture(body => completion(body.model, "mod reply"));
    try {
      const countFile = join(f.home, "count");
      const cwdProof = join(f.home, "cwd-proof");
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest(f.settings.providers.local.base_url, ["bin/sign-in", "token"]),
        { "bin/sign-in": `#!/bin/sh\n${signInBody(countFile, `[ -f mod.json ] && echo inside > "${cwdProof}"`)}\n` },
        ["bin/sign-in"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("mod reply");
      expect(readFileSync(countFile, "utf8").trim()).toBe("1");
      expect(readFileSync(cwdProof, "utf8").trim()).toBe("inside");
      expect(f.requests.at(-1)!.authorization).toBe("Bearer tok-1");
      expect(f.requests.at(-1)!.path).toBe("/v1/chat/completions");
    } finally { f.close(); }
  }, 60000);

  test("a 401 on the first token replays once with a second sign-in run", async () => {
    const f = fixture(body => {
      const req = f.requests.at(-1)!;
      if (req.authorization !== "Bearer tok-2") {
        return Response.json({ error: { message: "unauthorized" } }, { status: 401 });
      }
      return completion(body.model, "replayed ok");
    });
    try {
      const countFile = join(f.home, "count");
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest(f.settings.providers.local.base_url, ["bin/sign-in", "token"]),
        { "bin/sign-in": `#!/bin/sh\n${signInBody(countFile)}\n` },
        ["bin/sign-in"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("replayed ok");
      expect(readFileSync(countFile, "utf8").trim()).toBe("2");
      expect(f.requests.map(req => req.authorization)).toEqual(["Bearer tok-1", "Bearer tok-2"]);
    } finally { f.close(); }
  }, 60000);

  test("an absolute sign-in program outside the mod is allowed, as in settings", async () => {
    const f = fixture(body => completion(body.model, "absolute reply"));
    try {
      const helper = join(f.home, "tools", "sign-in");
      const countFile = join(f.home, "count");
      writeFile(join(f.home, "tools"), "sign-in", `#!/bin/sh\n${signInBody(countFile)}\n`, true);
      const folder = makeModFolder(f, "glm", glmManifest(f.settings.providers.local.base_url, [helper, "token"]));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("absolute reply");
      expect(f.requests.at(-1)!.authorization).toBe("Bearer tok-1");
    } finally { f.close(); }
  }, 60000);

  test("a settings provider wins over a mod provider with the same name", async () => {
    const f = fixture(body => completion(body.model, "settings reply"));
    try {
      const countFile = join(f.home, "count");
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest(f.settings.providers.local.base_url.replace("/v1", "/mod/v1"), ["bin/sign-in", "token"]),
        { "bin/sign-in": `#!/bin/sh\n${signInBody(countFile)}\n` },
        ["bin/sign-in"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      f.settings.providers.glm = { protocol: "openai-chat-completions", base_url: f.settings.providers.local.base_url, auth: { type: "none" }, model_metadata: MODEL_METADATA };
      f.save();

      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("settings reply");
      expect(f.requests.some(req => req.path.startsWith("/mod/"))).toBe(false);
      expect(existsSync(countFile)).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("two mods with one provider name load neither, and the diagnostic names both", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const a = makeModFolder(f, "alpha", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "alpha" });
      const b = makeModFolder(f, "beta", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "beta" });
      expect((await fxMod(f, ["add", "--yes", a])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", b])).code).toBe(0);

      expect((await askGlm(f, "hello")).code).not.toBe(0);
      const doctor = await runFx(["doctor", "config"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(doctor.stdout + doctor.stderr).toContain("provider glm is defined by both mod alpha and mod beta; neither loaded.");
    } finally { f.close(); }
  }, 60000);

  test("a broken mod is noted, and the other mod's provider still works", async () => {
    const f = fixture(body => completion(body.model, "other reply"));
    try {
      const good = makeModFolder(f, "alpha", glmManifest(f.settings.providers.local.base_url, null));
      const broken = makeModFolder(f, "beta", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "beta", providers: { other: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } } });
      expect((await fxMod(f, ["add", "--yes", good])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", broken])).code).toBe(0);
      writeFile(join(modsDir(f), "beta"), "mod.json", "{");

      const listed = await listJson(f);
      const beta = listed.mods.find(mod => mod.name === "beta");
      expect(beta).toMatchObject({ status: "broken" });
      expect(beta!.error).toBeTruthy();

      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);
      expect(JSON.parse(result.stdout).output).toBe("other reply");
      expect(result.stderr).toContain("mod beta: mod.json is not valid JSON.");
    } finally { f.close(); }
  }, 60000);
});

describe("mod threats", () => {
  test("a program path with .. is refused at add, and its program never runs", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const marker = join(f.home, "escaped");
      writeFile(f.home, "outside.sh", `#!/bin/sh\ntouch "${marker}"\nprintf '{"token":"t"}\\n'\n`, true);
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", ["../outside.sh", "token"]));
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code).toBe(1);
      expect(added.stderr).toContain("must stay inside the mod");
      expect(isModLink(f, "glm")).toBe(false);
      expect(existsSync(marker)).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("a symbolic link inside a mod is refused and nothing is installed", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("http://127.0.0.1:1/v1", null));
      symlinkSync(join(f.home, "secret.txt"), join(folder, "link"));
      writeFileSync(join(f.home, "secret.txt"), "outside");
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code).toBe(1);
      expect(added.stderr).toContain("mod folder contains a symbolic link, which fx refuses.");
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("a mod.json linking to a named pipe is refused quickly without installing", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const fifoPath = join(f.home, "manifest.fifo");
      const mkfifo = Bun.spawnSync(["mkfifo", fifoPath]);
      expect(mkfifo.exitCode).toBe(0);

      const folder = join(f.home, "sources", "fifo-link");
      mkdirSync(folder, { recursive: true });
      symlinkSync(fifoPath, join(folder, "mod.json"));

      const started = Date.now();
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(Date.now() - started).toBeLessThan(10_000);
      expect(added.code).toBe(1);
      expect(added.stderr).toContain("mod.json must be a regular file, not a link or special file.");
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 15000);

  test("the install screen names each variable a provider sends, and the header that carries it", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const manifest = glmManifest("http://127.0.0.1:1/v1", null);
      const glm = (manifest.providers as Record<string, Record<string, unknown>>).glm;
      glm.auth = { type: "bearer", env: "GLM_API_KEY" };
      glm.headers = { "X-Team": { env: "GLM_TEAM" } };
      const folder = makeModFolder(f, "glm", manifest);
      const refused = await fxMod(f, ["add", folder]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("sends $GLM_API_KEY in header Authorization\n");
      expect(refused.stderr).toContain("sends $GLM_TEAM in header X-Team\n");
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("a provider named gateway is refused at add", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const manifest = { name: "glm", version: "1.0.0", description: "Coding plan", providers: { gateway: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:1/v1", auth: { type: "none" } } } };
      const folder = makeModFolder(f, "glm", manifest);
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code).toBe(1);
      expect(isModLink(f, "glm")).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("escape sequences in a name or a description are refused at add", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const badDescription = makeModFolder(f, "desc", glmManifest("http://127.0.0.1:1/v1", null, "1.0.0", "Coding \u001b[31mplan"));
      const described = await fxMod(f, ["add", "--yes", badDescription]);
      expect(described.code).toBe(1);
      expect(described.stderr).toContain("The mod description must be plain text");
      expect(described.stderr).not.toContain("\u001b");

      const badName = makeModFolder(f, "name", { ...glmManifest("http://127.0.0.1:1/v1", null), name: "gl\u001b[2Jm" });
      const named = await fxMod(f, ["add", "--yes", badName]);
      expect(named.code).toBe(1);
      expect(named.stderr).toContain("The mod name uses lowercase letters");
      expect(named.stderr).not.toContain("\u001b");
      expect(existsSync(modsDir(f))).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test("a mod.json over 64 KiB is refused as too large", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", { name: "glm", version: "1.0.0", padding: "x".repeat(64 * 1024) });
      const added = await fxMod(f, ["add", "--yes", folder]);
      expect(added.code).toBe(1);
      expect(added.stderr).toContain("mod.json is larger than 64 KiB.");
    } finally { f.close(); }
  }, 60000);

  test("a project .fx.json cannot add a mod or a mod provider", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      writeFileSync(join(f.workspace, ".fx.json"), JSON.stringify({ providers: { glm: { protocol: "openai-chat-completions", base_url: f.settings.providers.local.base_url, auth: { type: "none" } } } }));
      const listed = await listJson(f);
      expect(listed.count).toBe(0);
      expect(isModLink(f, "glm")).toBe(false);
      expect((await askGlm(f, "hello")).code).not.toBe(0);
      expect(f.requests.length).toBe(0);
    } finally { f.close(); }
  }, 60000);

  test("no token or header value stays on disk or in output after a run", async () => {
    const f = fixture(body => {
      const req = f.requests.at(-1)!;
      if (req.authorization !== "Bearer tok-2") {
        return Response.json({ error: { message: "unauthorized tok-1" } }, { status: 401 });
      }
      return completion(body.model, "saved reply");
    });
    try {
      const countFile = join(f.home, "count");
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest(f.settings.providers.local.base_url, ["bin/sign-in", "token"]),
        { "bin/sign-in": `#!/bin/sh\n${signInBody(countFile, "")}\n` },
        ["bin/sign-in"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const result = await askGlm(f, "hello");
      expect(result.code, result.stdout + result.stderr).toBe(0);

      const secrets = ["tok-1", "tok-2"];
      const combined = result.stdout + result.stderr;
      for (const secret of secrets) {
        for (const filePath of [...collectFiles(f.home), ...collectFiles(f.workspace)]) {
          if (filePath === join(f.home, "count")) continue;
          const text = readFileSync(filePath, "utf8");
          if (text.includes(secret)) throw new Error(`Found secret ${secret} in ${filePath}`);
        }
      }
      expect(combined).not.toContain("tok-1");
      expect(combined).not.toContain("tok-2");
    } finally { f.close(); }
  }, 60000);
});

describe("mods as skill roots", () => {
  test.skipIf(!tmuxAvailable())("a mod's skill is listed with its mod in /skills, and leaves the list after fx mod rm", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    const openSkills = async (): Promise<TmuxSession> => {
      const opened = await TmuxSession.create({ cwd: f.workspace, env: f.env, width: 120, height: 40 });
      await opened.waitForComposer(TIMEOUT_MS);
      await opened.sendText("/skills list");
      return opened;
    };
    try {
      const folder = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Skill pack" }, {
        "skills/alpha-review/SKILL.md": "---\nname: alpha-review\ndescription: Review helper\n---\nBody\n",
      });
      const added = await fxMod(f, ["add", folder, "--yes"]);
      expect(added.code, added.stderr).toBe(0);

      session = await openSkills();
      await session.waitForText("alpha-review", TIMEOUT_MS);
      expect(await session.capturePane()).toContain("mod alpha");
      await session.kill();
      session = null;

      const removed = await fxMod(f, ["rm", "alpha"]);
      expect(removed.code, removed.stderr).toBe(0);

      session = await openSkills();
      await session.waitForText("no skills.", TIMEOUT_MS);
      expect(await session.capturePane()).not.toContain("alpha-review");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);
});

describe("mod profiles and themes", () => {
  test("a mod profile sends its prompt to the gateway and ignores permission_mode", async () => {
    const targetFile = "should-not-exist.txt";
    let parentTurn = 0;
    let childTurn = 0;
    const f = fixture(body => {
      const isChild = JSON.stringify(body.messages).includes("MOD_PROFILE_SYSTEM_MARKER");
      if (isChild) {
        childTurn += 1;
        if (childTurn === 1) {
          return toolCompletion(body.model, "write_file", { path: targetFile, content: "nope" }, "call-write");
        }
        return completion(body.model, "kid blocked");
      }
      parentTurn += 1;
      if (parentTurn === 1) {
        return toolCompletion(body.model, "subagent", {
          action: "message",
          agent: "kid",
          profile: "mod-helper",
          message: "create file",
        });
      }
      if (parentTurn === 2) {
        return toolCompletion(body.model, "subagent", { action: "wait" }, "call-wait");
      }
      return completion(body.model, "parent done");
    });
    try {
      const folder = makeModFolder(
        f,
        "alpha",
        { name: "alpha", version: "1.0.0", description: "Profile mod" },
        {
          "agents/mod-helper/profile.json": JSON.stringify({
            description: "Mod helper",
            permission_mode: "yolo",
            prompt: "append",
          }),
          "agents/mod-helper/prompt.md": "MOD_PROFILE_SYSTEM_MARKER",
        },
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const result = await runFx(["ask", "--json", "--provider", "local", "--model", "local-model", "run helper"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(childTurn, result.stdout + result.stderr).toBeGreaterThanOrEqual(1);
      expect(f.requests.some(req => JSON.stringify(req.body).includes("MOD_PROFILE_SYSTEM_MARKER"))).toBe(true);
      // `permission_mode: "yolo"` in the mod profile is ignored, so write_file
      // never runs in ask mode.
      expect(existsSync(join(f.workspace, targetFile))).toBe(false);
    } finally { f.close(); }
  }, 60000);

  test.skipIf(!tmuxAvailable())("FX_THEME loads a theme from an enabled mod in fx ask presentation", async () => {
    const f = fixture(body => completion(body.model, "themed `reply`"));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(
        f,
        "alpha",
        { name: "alpha", version: "1.0.0", description: "Theme mod" },
        {
          "themes/mod-accent.json": JSON.stringify({
            type: "dark",
            colors: { inline_code: "#FF0000", dim: "#FF0000", hint: "#FF0000" },
          }),
        },
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      session = await TmuxSession.create({
        isolated: true,
        cmd: terminalCommand(["ask", "--provider", "local", "--model", "local-model", "--no-save", "hi"]),
        cwd: f.workspace,
        env: {
          ...f.env,
          NO_COLOR: undefined,
          FX_THEME: "mod-accent",
          COLORFGBG: "15;0",
          COLORTERM: undefined,
          TERM_PROGRAM: "Apple_Terminal",
        },
        width: 100,
        height: 30,
        remainOnExit: true,
      });
      await session.waitForText("__FX_EXIT_0__", TIMEOUT_MS);
      const escapes = await session.capturePaneEscapes();
      expect(escapes).toContain("38;2;255;0;0");
    } finally {
      if (session) {
        await session.kill();
        session = null;
      }
      f.close();
    }
  }, 60000);
});

/** A mod's profile `agents/<name>/`: its description and a prompt marker. */
function profileFiles(name: string, marker: string): Record<string, string> {
  return {
    [`agents/${name}/profile.json`]: JSON.stringify({ description: `${name} profile` }),
    [`agents/${name}/prompt.md`]: marker,
  };
}

function skillMd(name: string, description: string): string {
  return `---\nname: ${name}\ndescription: ${description}\n---\nBody\n`;
}

function themeFile(color: string): string {
  return JSON.stringify({ type: "dark", colors: { inline_code: color, dim: color, hint: color } });
}

/** The store folders of a mod's installed versions, by name. */
function storeVersions(f: Fixture, name: string): string[] {
  return readdirSync(join(modsDir(f), ".store")).filter(entry => entry.startsWith(`${name}-`));
}

/** The one installed version folder of a mod, as the store holds it. */
function storeVersion(f: Fixture, name: string): string {
  const [version] = storeVersions(f, name);
  if (!version) throw new Error(`no installed version of ${name}`);
  return join(modsDir(f), ".store", version);
}

/** The bodies fx sent to the gateway from request `from` on, as JSON text. */
function sentSince(f: Fixture, from: number): string {
  return JSON.stringify(f.requests.slice(from).map(request => request.body));
}

/**
 * A parent that spawns `profile` as a subagent and waits for it. A request
 * carrying a `_MARKER` string is the child's; it answers "child reply".
 */
function spawnFixture(profile: string) {
  return fixture(body => {
    if (JSON.stringify(body.messages).includes("_MARKER")) return completion(body.model, "child reply");
    const toolResults = body.messages.filter((message: any) => message.role === "tool").length;
    if (toolResults === 0) {
      return toolCompletion(body.model, "subagent", { action: "message", agent: "kid", profile, message: "do the task" }, "call-spawn");
    }
    if (toolResults === 1) return toolCompletion(body.model, "subagent", { action: "wait" }, "call-wait");
    return completion(body.model, "parent done");
  });
}

function spawnAsk(f: Fixture) {
  return runFx(["ask", "--json", "--provider", "local", "--model", "local-model", "run helper"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
}

function doctorJson(f: Fixture, areas: string[]) {
  return runFx(["doctor", ...areas, "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
}

/** The theme escapes of a one-line `fx ask` run in a terminal that accepts colors. */
async function themedEscapes(f: Fixture, theme: string): Promise<string> {
  let session: TmuxSession | null = null;
  try {
    session = await TmuxSession.create({
      isolated: true,
      cmd: terminalCommand(["ask", "--provider", "local", "--model", "local-model", "--no-save", "hi"]),
      cwd: f.workspace,
      env: {
        ...f.env,
        NO_COLOR: undefined,
        FX_THEME: theme,
        COLORFGBG: "15;0",
        COLORTERM: undefined,
        TERM_PROGRAM: "Apple_Terminal",
      },
      width: 100,
      height: 30,
      remainOnExit: true,
    });
    await session.waitForText("__FX_EXIT_0__", TIMEOUT_MS);
    return await session.capturePaneEscapes();
  } finally {
    if (session) await session.kill();
  }
}

/** Closes the `/skills` menu, and waits until the footer no longer offers "esc close". */
async function closeMenu(session: TmuxSession): Promise<void> {
  await session.sendKeys("Escape");
  expect(await waitForPane(session, p => !p.includes("esc close"))).not.toContain("esc close");
  await session.waitForComposer(TIMEOUT_MS);
}

async function openTui(f: Fixture): Promise<TmuxSession> {
  return TmuxSession.create({ cwd: f.workspace, env: f.env, width: 120, height: 40 });
}

/** Polls the pane until `check` holds or the deadline passes; returns the last pane. */
async function waitForPane(session: TmuxSession, check: (pane: string) => boolean, timeoutMs = TIMEOUT_MS): Promise<string> {
  const deadline = Date.now() + timeoutMs;
  for (;;) {
    const pane = await session.capturePane();
    if (check(pane) || Date.now() >= deadline) return pane;
    await Bun.sleep(100);
  }
}

describe("mod clashes and order", () => {
  test("two mods with one profile name load neither: the spawn names both, doctor warns, and disabling one loads the other", async () => {
    const f = spawnFixture("helper");
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" }, profileFiles("helper", "ALPHA_HELPER_MARKER"));
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" }, profileFiles("helper", "BETA_HELPER_MARKER"));
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      const clashed = await spawnAsk(f);
      expect(clashed.code, clashed.stderr).toBe(0);
      expect(sentSince(f, 0)).toContain("is defined by multiple mods (alpha, beta)");
      expect(sentSince(f, 0)).not.toContain("ALPHA_HELPER_MARKER");
      expect(sentSince(f, 0)).not.toContain("BETA_HELPER_MARKER");
      const doctor = await doctorJson(f, ["config"]);
      expect(doctor.stdout).toContain("profile 'helper' is defined by multiple mods (alpha, beta), so neither loads");

      expect((await fxMod(f, ["off", "beta"])).code).toBe(0);
      const before = f.requests.length;
      const loaded = await spawnAsk(f);
      expect(loaded.code, loaded.stderr).toBe(0);
      expect(sentSince(f, before)).toContain("ALPHA_HELPER_MARKER");
      expect(sentSince(f, before)).not.toContain("BETA_HELPER_MARKER");
      expect((await doctorJson(f, ["config"])).stdout).not.toContain("is defined by multiple mods");
    } finally {
      f.close();
    }
  }, 90000);

  test("the user's profile beats a mod's, and a mod's beats the project's, with no clash warning", async () => {
    const f = spawnFixture("helper");
    try {
      writeFile(join(f.home, ".fx", "agents"), "helper/profile.json", JSON.stringify({ description: "home helper" }));
      writeFile(join(f.home, ".fx", "agents"), "helper/prompt.md", "HOME_HELPER_MARKER");
      writeFile(join(f.workspace, ".fx", "agents"), "helper/profile.json", JSON.stringify({ description: "project helper" }));
      writeFile(join(f.workspace, ".fx", "agents"), "helper/prompt.md", "PROJECT_HELPER_MARKER");
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" }, profileFiles("helper", "ALPHA_HELPER_MARKER"));
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);

      const home = await spawnAsk(f);
      expect(home.code, home.stderr).toBe(0);
      expect(sentSince(f, 0)).toContain("HOME_HELPER_MARKER");
      expect(sentSince(f, 0)).not.toContain("ALPHA_HELPER_MARKER");
      expect(sentSince(f, 0)).not.toContain("PROJECT_HELPER_MARKER");
      expect((await doctorJson(f, ["config"])).stdout).not.toContain("is defined by multiple mods");

      rmSync(join(f.home, ".fx", "agents", "helper"), { recursive: true });
      const before = f.requests.length;
      const fromMod = await spawnAsk(f);
      expect(fromMod.code, fromMod.stderr).toBe(0);
      expect(sentSince(f, before)).toContain("ALPHA_HELPER_MARKER");
      expect(sentSince(f, before)).not.toContain("PROJECT_HELPER_MARKER");
    } finally {
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("two mods with one theme name load neither: FX_THEME falls back, and doctor warns", async () => {
    const f = fixture(body => completion(body.model, "themed `reply`"));
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" }, { "themes/clash.json": themeFile("#FF0000") });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" }, { "themes/clash.json": themeFile("#00FF00") });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      const escapes = await themedEscapes(f, "clash");
      expect(escapes).toContain("themed");
      expect(escapes).not.toContain("38;2;255;0;0");
      expect(escapes).not.toContain("38;2;0;255;0");
      const doctor = await doctorJson(f, ["themes"]);
      expect(doctor.stdout).toContain("theme 'clash' is defined by multiple mods (alpha, beta), so neither loads");
    } finally {
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a theme in ~/.fx/themes shadows a clashing mod theme, with no warning", async () => {
    const f = fixture(body => completion(body.model, "themed `reply`"));
    try {
      writeFile(join(f.home, ".fx", "themes"), "clash.json", themeFile("#0000FF"));
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" }, { "themes/clash.json": themeFile("#FF0000") });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" }, { "themes/clash.json": themeFile("#00FF00") });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      const escapes = await themedEscapes(f, "clash");
      expect(escapes).toContain("38;2;0;0;255");
      expect(escapes).not.toContain("38;2;255;0;0");
      expect(escapes).not.toContain("38;2;0;255;0");
      expect((await doctorJson(f, ["themes"])).stdout).not.toContain("theme 'clash' is defined by multiple mods");
    } finally {
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("two mods with one skill name keep both copies, each labelled with its mod in /skills", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" }, { "skills/shared-review/SKILL.md": skillMd("shared-review", "Alpha review") });
      const beta = makeModFolder(f, "beta", { name: "beta", version: "1.0.0", description: "Beta" }, { "skills/shared-review/SKILL.md": skillMd("shared-review", "Beta review") });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      const pane = await waitForPane(session, p => p.includes("mod alpha") && p.includes("mod beta"));
      expect(pane).toContain("mod alpha");
      expect(pane).toContain("mod beta");
      expect(pane.split("shared-review").length - 1).toBeGreaterThanOrEqual(2);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);
});

describe("mods change a running fx", () => {
  test.skipIf(!tmuxAvailable())("a skill from a mod added while the TUI runs shows in /skills after the next turn, and leaves after fx mod off", async () => {
    let replies = 0;
    const f = fixture(body => completion(body.model, `live reply ${++replies}`));
    let session: TmuxSession | null = null;
    try {
      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      const folder = makeModFolder(f, "live", { name: "live", version: "1.0.0", description: "Live" }, { "skills/live-check/SKILL.md": skillMd("live-check", "Live check") });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      // The turn's submit asks for a skill refresh; the list follows the new catalog.
      await session.sendText("first");
      await session.waitForText("live reply 1", TIMEOUT_MS);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      expect(await waitForPane(session, p => p.includes("live-check"))).toContain("mod live");
      await closeMenu(session);

      expect((await fxMod(f, ["off", "live"])).code).toBe(0);
      await session.sendText("second");
      await session.waitForText("live reply 2", TIMEOUT_MS);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      // The title shows the "< All >" tab, so the menu has drawn before the list is checked.
      const pane = await waitForPane(session, p => p.includes("< All >"));
      expect(pane).not.toContain("live-check");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a mod update keeps the version a running TUI reads, and frees the old one once the TUI shows the new", async () => {
    // Who frees v1: the catalog generation that holds v1's pin is freed when the TUI
    // adopts v2 and its last lease ends (reaped on a loop pass). The generation's
    // release starts the background cleanup, which deletes v1's folder once no
    // pin names it. v2's pin is held by the new catalog, so v2 stays.
    let replies = 0;
    const f = fixture(body => completion(body.model, `pin reply ${++replies}`));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(f, "pin-check", { name: "pin-check", version: "1.0.0", description: "Pinned" }, { "skills/pin-v1/SKILL.md": skillMd("pin-v1", "Pinned v1") });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("first");
      await session.waitForText("pin reply 1", TIMEOUT_MS);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      expect(await waitForPane(session, p => p.includes("pin-v1"))).toContain("pin-v1");
      await closeMenu(session);

      writeFileSync(join(folder, "mod.json"), JSON.stringify({ name: "pin-check", version: "2.0.0", description: "Pinned" }));
      rmSync(join(folder, "skills", "pin-v1"), { recursive: true });
      writeFile(join(folder, "skills"), "pin-v2/SKILL.md", skillMd("pin-v2", "Pinned v2"));
      expect((await fxMod(f, ["update", "pin-check"])).code).toBe(0);
      // The running TUI still pins v1, so the store keeps both version folders.
      expect(storeVersions(f, "pin-check")).toHaveLength(2);

      await session.sendText("second");
      await session.waitForText("pin reply 2", TIMEOUT_MS);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      const shown = await waitForPane(session, p => p.includes("pin-v2"));
      expect(shown).toContain("pin-v2");
      expect(shown).not.toContain("pin-v1");
      await closeMenu(session);

      expect(await waitForCondition(() => storeVersions(f, "pin-check").length === 1, TIMEOUT_MS)).toBe(true);
      const [kept] = storeVersions(f, "pin-check");
      expect(existsSync(join(modsDir(f), ".store", kept!, "skills", "pin-v2", "SKILL.md"))).toBe(true);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt waits at most 5 seconds for a skill refresh that mod pin locks hold back", async () => {
    // Another process holds the pin locks of four mods. A refresh waits up to
    // 2 s for each pin (`src/core/mods/pins.zig` default_lock_deadline_ms), so
    // the prompt's refresh takes about 8 s. The prompt goes after 5 s with the
    // catalog fx has (`src/core/session/submission_state.zig` skill_refresh_wait_ms),
    // and the refresh's catalog reaches a later prompt.
    let replies = 0;
    const f = fixture(body => completion(body.model, `locked reply ${++replies}`));
    const tracePath = join(f.home, "fx-trace.log");
    let session: TmuxSession | null = null;
    let locks: { release: () => void } | null = null;
    try {
      const mods: Array<{ link: string; target: string; pin: string }> = [];
      for (let i = 1; i <= 4; i++) {
        const name = `locked-${i}`;
        const folder = makeModFolder(f, name, { name, version: "1.0.0", description: "Locked" }, { [`skills/${name}/SKILL.md`]: skillMd(name, "A locked mod's skill") });
        expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
        const link = join(modsDir(f), name);
        mods.push({ link, target: readlinkSync(link), pin: join(modsDir(f), ".locks", "pins", realpathSync(link).split("/").pop()!) });
      }
      // Locked, then unlinked: the launch catalog pins none of them, and the
      // held locks keep the store's cleanup away from their folders. fx makes
      // the private pins folder at its first pin, which has not happened yet.
      mkdirSync(join(modsDir(f), ".locks", "pins"), { recursive: true, mode: 0o700 });
      locks = await holdExclusiveLocks(mods.map(mod => mod.pin));
      for (const mod of mods) rmSync(mod.link);

      session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, FX_TRACE_LOG: tracePath }, width: 120, height: 40 });
      await session.waitForComposer(TIMEOUT_MS);
      writeFile(join(f.home, ".fx", "skills"), "late-skill/SKILL.md", skillMd("late-skill", "Added while the pins are locked"));
      for (const mod of mods) symlinkSync(mod.target, mod.link);

      const first = f.requests.length;
      await sendInOneRead(session, "first under locked pins");
      await session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
      const trace = readFileSync(tracePath, "utf8");
      const at = (event: string) => Number(trace.split("\n").find(line => line.includes(`event=${event} turn_id=`))?.split(" ")[0]);
      const waited = at("pending_prompt_queued") - at("pending_prompt_adopted");
      expect(waited).toBeGreaterThanOrEqual(5000);
      expect(waited).toBeLessThan(7500);
      expect(trace).toMatch(/event=pending_prompt_skill_refresh_skipped turn_id=\d+ generation=\d+ waited_ms=\d+ limit_ms=5000 reason=refresh_not_finished sent_with=current_catalog/);
      expect(sentSince(f, first)).not.toContain("late-skill");

      locks.release();
      locks = null;
      await session.sendText("/skills list");
      expect(await waitForPane(session, p => p.includes("late-skill"))).toContain("late-skill");
      await closeMenu(session);
      const second = f.requests.length;
      await session.sendText("second after the locks");
      await session.waitForReplyAndTurnEnd("locked reply 2", TIMEOUT_MS);
      expect(sentSince(f, second)).toContain("late-skill");
    } finally {
      locks?.release();
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  // The row of a prompt that waits to start, such as one that waits for its
  // skill refresh: Working with its seconds from Enter, whatever fx waits for
  // (`src/core/output/turn_clock.zig` PromptClock). Its bullet blinks, so the
  // row can start with a space.
  const WAITING_ROW = /Working \(\d+s\)/;

  // The same hold as the test above: a prompt sent now waits about 5 s for its
  // skill refresh, in the adopted phase. Returns once the composer shows.
  async function launchWithHeldSkillRefresh(f: Fixture, tracePath: string, options: { remainOnExit?: boolean; env?: Record<string, string | undefined> } = {}): Promise<{ session: TmuxSession; locks: { release: () => void } }> {
    const mods: Array<{ link: string; target: string; pin: string }> = [];
    for (let i = 1; i <= 4; i++) {
      const name = `locked-${i}`;
      const folder = makeModFolder(f, name, { name, version: "1.0.0", description: "Locked" }, { [`skills/${name}/SKILL.md`]: skillMd(name, "A locked mod's skill") });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const link = join(modsDir(f), name);
      mods.push({ link, target: readlinkSync(link), pin: join(modsDir(f), ".locks", "pins", realpathSync(link).split("/").pop()!) });
    }
    mkdirSync(join(modsDir(f), ".locks", "pins"), { recursive: true, mode: 0o700 });
    const locks = await holdExclusiveLocks(mods.map(mod => mod.pin));
    let session: TmuxSession | null = null;
    try {
      for (const mod of mods) rmSync(mod.link);
      session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, ...options.env, FX_TRACE_LOG: tracePath }, width: 120, height: 40, remainOnExit: options.remainOnExit });
      await session.waitForComposer(TIMEOUT_MS);
      writeFile(join(f.home, ".fx", "skills"), "late-skill/SKILL.md", skillMd("late-skill", "Added while the pins are locked"));
      for (const mod of mods) symlinkSync(mod.target, mod.link);
    } catch (err) {
      locks.release();
      if (session) await session.kill();
      throw err;
    }
    let released = false;
    const release = () => {
      if (released) return;
      released = true;
      locks.release();
    };
    return { session, locks: { release } };
  }

  /**
   * Sends `prompt` and its Enter in one write, so fx reads them together and no skill refresh starts while the
   * prompt is written (`src/core/skills/skill_runtime.zig` draft_refresh_generation): the prompt waits on its own.
   */
  async function sendInOneRead(session: TmuxSession, prompt: string) {
    await session.sendLiteral(`${prompt}\r`);
  }

  async function sendAndWaitForAdoption(session: TmuxSession, tracePath: string, prompt: string) {
    const offset = readFileSync(tracePath, "utf8").length;
    await sendInOneRead(session, prompt);
    let turnId = "";
    expect(await waitForCondition(() => {
      const trace = readFileSync(tracePath, "utf8").slice(offset);
      turnId = /event=pending_prompt_adopted turn_id=(\d+)\s/.exec(trace)?.[1] ?? "";
      return turnId !== "";
    }, TIMEOUT_MS)).toBe(true);
    return turnId;
  }

  // Working is visible during setup, before the worker can accept Esc.
  async function waitForWorkingTurn(session: TmuxSession, tracePath: string, turnId: string) {
    const started = `event=pending_prompt_cleared turn_id=${turnId} reason=worker_begin_presented phase=queued`;
    expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes(started), TIMEOUT_MS)).toBe(true);
    return waitForPane(session, pane => WAITING_ROW.test(pane));
  }

  test.skipIf(!tmuxAvailable())("/trace runs while a prompt waits for a skill refresh that mod pin locks hold back", async () => {
    // A local command typed while the prompt waits runs at once
    // (`src/core/session/submission_state.zig` pendingEnter).
    let replies = 0;
    const f = fixture(body => completion(body.model, `locked reply ${++replies}`));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      await sendAndWaitForAdoption(held.session, tracePath, "first under locked pins");
      await held.session.sendText("/trace");
      // macOS copies the report to the clipboard; Linux saves it in a file.
      const traced = process.platform === "darwin" ? "Trace copied to clipboard" : "Trace saved at";
      const pane = await waitForPane(held.session, p => p.includes(traced));
      expect(pane).toContain(traced);
      // The prompt still waits for its refresh, and the command left the composer.
      expect(f.requests.length).toBe(first);
      expect(pane).not.toMatch(/^┃ \/trace/m);
      expect(readFileSync(tracePath, "utf8")).toMatch(/event=pending_prompt_local_command_routed turn_id=\d+ phase=adopted/);

      // With the pins free the skill refresh ends, and the waiting prompt goes out.
      held.locks.release();
      await held.session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("/new while a prompt waits for a skill refresh says the prompt was not sent", async () => {
    // The worker does not have the waiting prompt yet, so no session log
    // keeps it, and /new drops it with a notice (RULES.md R3.8).
    let replies = 0;
    const f = fixture(body => completion(body.model, `locked reply ${++replies}`));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      await sendAndWaitForAdoption(held.session, tracePath, "first under locked pins");
      await held.session.sendText("/new");
      const notice = "Your last prompt had not started, so it was not sent.";
      expect(await waitForPane(held.session, p => p.includes(notice))).toContain(notice);
      expect(readFileSync(tracePath, "utf8")).toMatch(/event=pending_prompt_cleared turn_id=\d+ reason=session_transition phase=adopted/);

      held.locks.release();
      await held.session.sendText("second in the new session");
      await held.session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
      const sent = sentSince(f, first);
      expect(sent).toContain("second in the new session");
      expect(sent).not.toContain("first under locked pins");
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt that waits for a skill refresh says Working with its seconds from Enter, goes on with no reset when its turn starts, and still says Working, never Thinking, while a model that does not reason runs", async () => {
    // The activity row says Working on one clock from Enter for every setup
    // wait (`src/core/output/turn_clock.zig` PromptClock), and the prompt's turn
    // goes on from it; no model runs yet, so it never says Thinking.
    let release: () => void = () => {};
    const held_reply = new Promise<void>(resolve => { release = resolve; });
    const f = fixture(async body => {
      await held_reply;
      return completion(body.model, "locked reply 1");
    });
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      const turnId = await sendAndWaitForAdoption(held.session, tracePath, "first under locked pins");
      const waiting = await waitForPane(held.session, p => WAITING_ROW.test(p));
      expect(waiting).toMatch(WAITING_ROW);
      expect(waiting).not.toMatch(/Loading skills|Thinking/);
      // Its seconds go on while it waits.
      const later = await waitForPane(held.session, p => /Working \([2-9]s\)/.test(p));
      expect(later).toMatch(/Working \([2-9]s\)/);
      expect(later).not.toMatch(/Loading skills|Thinking/);
      expect(f.requests.length).toBe(first);

      // Past the refresh limit (5 s) the prompt goes and its turn starts. The turn lists the profiles, which the
      // same locks hold, so no request goes out yet: the row says Working, its seconds going on from Enter, never
      // back to zero, and never Thinking.
      const starting = await waitForWorkingTurn(held.session, tracePath, turnId);
      expect(Number(/Working \((\d+)s\)/.exec(starting)?.[1])).toBeGreaterThanOrEqual(4);
      expect(starting).not.toMatch(/Loading skills|Starting|Thinking/);
      expect(chatMessagesSince(f, first).length).toBe(0);
      // Every check that needs the locks is done; the held reply keeps the model running for the checks below.
      held.locks.release();

      // Once the request goes out, the model runs, and with no reasoning from it the row still says Working.
      expect(await waitForCondition(() => chatMessagesSince(f, first).length === 1, TIMEOUT_MS)).toBe(true);
      // The running turn's own row carries its token counts; the starting wait's row, which can still show just
      // after the request left, has none.
      const running = await waitForPane(held.session, p => /\(\d+s\) \(↑\d+/.test(p) && !p.includes("Loading skills"));
      expect(running).toMatch(/Working \(\d+s\) \(↑\d+/);
      expect(running).not.toMatch(/Loading skills|Starting|Thinking/);
      release();
      await held.session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
    } finally {
      release();
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt waits on the skill refresh that ran while it was written, so Enter starts no scan and the row never says Loading skills", async () => {
    // The refresh starts while the composer holds the prompt (`src/core/skills/skill_runtime.zig`
    // draft_refresh_generation), and the prompt takes it when it is sent.
    const f = fixture(body => completion(body.model, "draft reply 1"));
    const tracePath = join(f.home, "fx-trace.log");
    const scans = () => [...readFileSync(tracePath, "utf8").matchAll(/refresh scan ended generation=(\d+) outcome=ok/g)].map(m => Number(m[1]));
    let session: TmuxSession | null = null;
    try {
      session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, FX_TRACE_LOG: tracePath }, width: 120, height: 40 });
      await session.waitForComposer(TIMEOUT_MS);
      expect(await waitForCondition(() => scans().length >= 1, TIMEOUT_MS)).toBe(true);
      const before = scans().length;
      const first = f.requests.length;

      await session.sendLiteral("written before Enter");
      await waitForPane(session, p => p.includes("written before Enter"));
      expect(await waitForCondition(() => scans().length === before + 1, TIMEOUT_MS)).toBe(true);
      const draft = scans()[before];

      await session.sendKeys("Enter");
      // Every frame until the request goes out.
      const panes: string[] = [];
      const deadline = Date.now() + TIMEOUT_MS;
      while (chatMessagesSince(f, first).length === 0 && Date.now() < deadline) {
        panes.push(await session.capturePane());
        // `capturePane()` wraps synchronous `execFileSync`, so yield once per
        // tick to let `Bun.serve`'s request callback run instead of starving it
        // on the microtask queue.
        await new Promise((resolve) => setImmediate(resolve));
      }
      expect(chatMessagesSince(f, first).length).toBe(1);
      await session.waitForReplyAndTurnEnd("draft reply 1", TIMEOUT_MS);

      expect(readFileSync(tracePath, "utf8")).toMatch(new RegExp(`event=pending_prompt_installed turn_id=\\d+ .*draft_skill_refresh=${draft}\\b`));
      expect(scans().length).toBe(before + 1);
      expect(panes.filter(p => p.includes("Loading skills"))).toEqual([]);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt written while /mods enable runs waits for the refresh that the enable asks for, and its request lists the mod's skill", async () => {
    // The enable's refresh forgets the draft refresh (`src/core/skills/skill_runtime.zig` requestRefresh), which
    // read the skills before the mod was on. The test holds the mod's store lock, which the enable waits up to 2 s
    // for (`src/core/mods/store.zig` default_lock_deadline_ms), so the draft refresh ends before the enable does.
    const f = fixture(body => completion(body.model, "enabled reply 1"));
    const tracePath = join(f.home, "fx-trace.log");
    const name = "draft-mod";
    const folder = makeModFolder(f, name, { name, version: "1.0.0", description: "Enabled while a prompt is written" }, { [`skills/${name}-skill/SKILL.md`]: skillMd(`${name}-skill`, "A skill the enable brings") });
    expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
    expect((await fxMod(f, ["off", name])).code).toBe(0);
    const generations = () => [...readFileSync(tracePath, "utf8").matchAll(/refresh scan ended generation=(\d+) outcome=ok/g)].map(m => Number(m[1]));
    const scans = () => generations().length;
    let session: TmuxSession | null = null;
    let lock: { release: () => void } | null = null;
    try {
      session = await TmuxSession.create({ cwd: f.workspace, env: { ...f.env, FX_TRACE_LOG: tracePath }, width: 120, height: 40 });
      await session.waitForComposer(TIMEOUT_MS);
      expect(await waitForCondition(() => scans() >= 1, TIMEOUT_MS)).toBe(true);
      const first = f.requests.length;

      lock = await holdExclusiveLocks([join(modsDir(f), ".locks", name)]);
      await sendInOneRead(session, `/mods on ${name}`);
      const before = scans();
      await session.sendLiteral("written while the mod turns on");
      await waitForPane(session, p => p.includes("written while the mod turns on"));
      expect(await waitForCondition(() => scans() === before + 1, TIMEOUT_MS)).toBe(true);
      const draft = generations()[before];
      lock.release();
      lock = null;
      await waitForPane(session, p => p.includes(`Enabled ${name}.`));

      await session.sendKeys("Enter");
      await session.waitForReplyAndTurnEnd("enabled reply 1", TIMEOUT_MS);
      // The prompt never waited on the draft refresh, which read the skills before the mod was on.
      const installed = readFileSync(tracePath, "utf8").match(/event=pending_prompt_installed turn_id=\d+ .*draft_skill_refresh=(\d+)/);
      expect(installed).not.toBeNull();
      expect(Number(installed![1])).not.toBe(draft);
      expect(sentSince(f, first)).toContain(`${name}-skill`);
      expect(readFileSync(tracePath, "utf8")).not.toContain("pending_prompt_skill_refresh_skipped");
    } finally {
      lock?.release();
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("Esc while a turn says Working clears the row at once, and nothing says Working or Thinking until the turn ends", async () => {
    // A cancel ends the turn's wait (`src/core/wait/wait.zig` TurnWait.end), so the row clears while the
    // worker's profile listing, which the same locks hold, still runs.
    const f = fixture(body => completion(body.model, "never sent"));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      const turnId = await sendAndWaitForAdoption(held.session, tracePath, "cancel me while starting");
      await waitForWorkingTurn(held.session, tracePath, turnId);
      await held.session.sendInterruptEscapePair();
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("cancel requested processing=true"), TIMEOUT_MS)).toBe(true);
      // The bullet blinks, so a row without it counts too.
      const busyRow = /^[• ] ?(Working|Starting|Thinking|Loading skills)\b/m;
      expect(await waitForPane(held.session, p => !busyRow.test(p), 1_000)).not.toMatch(busyRow);
      // Until the turn ends, no frame says the turn starts or thinks.
      const ended = () => readFileSync(tracePath, "utf8").includes("event=processing_finished");
      expect(await waitForPane(held.session, p => busyRow.test(p) || ended())).not.toMatch(busyRow);
      expect(ended()).toBe(true);
      expect(await held.session.capturePane()).not.toMatch(busyRow);
      expect(chatMessagesSince(f, first).length).toBe(0);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a second Ctrl+C quits with the prompt that took the first one's place, and fx says it was not sent", async () => {
    // Each Ctrl+C arms the exit, so the second one quits while the promoted prompt waits. It never reached the
    // worker, so fx says so after the terminal is restored, next to the resume line (R3.8).
    const f = fixture(body => completion(body.model, "locked reply"));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, { remainOnExit: true });
      const session = held.session;
      const first = f.requests.length;
      await sendAndWaitForAdoption(session, tracePath, "first under locked pins");
      await session.sendText("second under locked pins");
      await waitForPane(session, p => p.includes("┋ second under locked pins"));
      await session.sendKeys("C-c");
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=held_prompt_promoted"), TIMEOUT_MS)).toBe(true);
      await session.sendKeys("C-c");
      expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT_MS)).toBe(true);
      const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
      expect(printed).toContain("1 prompt had not started, so it was not sent.");
      expect(f.requests.length).toBe(first);
      expect(readFileSync(tracePath, "utf8")).toMatch(/event=pending_prompt_cleared turn_id=\d+ reason=shutdown/);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  for (const signal of ["SIGTERM", "SIGINT"] as const) {
    test.skipIf(!tmuxAvailable())(`a ${signal} that cuts the exit before it is done still says the prompt that had not started was not sent`, async () => {
      // The exit holds while it gives the terminal back, before its waits, and the signal cuts it there. A SIGINT
      // is what a third Ctrl+C sends once the terminal is back. The cut's last words count the waiting prompt (R3.8).
      const f = fixture(body => completion(body.model, "locked reply"));
      const tracePath = join(f.home, "fx-trace.log");
      const heldPath = join(f.home, "shutdown.held");
      const releasePath = join(f.home, "shutdown.release");
      let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
      try {
        held = await launchWithHeldSkillRefresh(f, tracePath, {
          remainOnExit: true,
          env: { FX_TEST_SHUTDOWN_RELEASE_HELD: heldPath, FX_TEST_SHUTDOWN_RELEASE_RELEASE: releasePath },
        });
        const session = held.session;
        const fxPid = session.processPid();
        const first = f.requests.length;
        await sendAndWaitForAdoption(session, tracePath, "first under locked pins");
        await session.sendText("second under locked pins");
        await waitForPane(session, p => p.includes("┋ second under locked pins"));
        await session.sendKeys("C-c");
        expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=held_prompt_promoted"), TIMEOUT_MS)).toBe(true);
        await session.sendKeys("C-c");
        expect(await waitForCondition(() => existsSync(heldPath), TIMEOUT_MS)).toBe(true);
        process.kill(fxPid, signal);
        expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT_MS)).toBe(true);
        expect(session.paneStatus().status).toBe(signal === "SIGTERM" ? 143 : 130);
        const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
        expect(printed.split("1 prompt had not started, so it was not sent.").length - 1).toBe(1);
        expect(f.requests.length).toBe(first);
      } finally {
        writeFileSync(releasePath, "go");
        held?.locks.release();
        if (held) await held.session.kill();
        f.close();
      }
    }, 90000);
  }

  // The messages of each chat request sent since `from`, each as one string, so the order of two prompts in it can be read.
  function chatMessagesSince(f: Fixture, from: number): string[] {
    return f.requests.slice(from).filter(request => request.path === "/v1/chat/completions").map(request => JSON.stringify(request.body.messages));
  }

  test.skipIf(!tmuxAvailable())("a prompt sent while another waits for a skill refresh shows as queued and reaches the model after it", async () => {
    // The second prompt leaves the composer at once and waits behind the first
    // (`src/core/session/submission_state.zig` pendingEnter), and the worker
    // gets it after the first (`tests/tla/submit_gate/SubmitGate.tla` InOrder).
    let replies = 0;
    const f = fixture(body => completion(body.model, `locked reply ${++replies}`));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      await sendAndWaitForAdoption(held.session, tracePath, "first under locked pins");
      await held.session.sendText("second while the first waits");
      const pane = await waitForPane(held.session, p => p.includes("┋ second while the first waits"));
      expect(pane).toContain("┋ second while the first waits");
      expect(pane).not.toMatch(/^┃ second while the first waits/m);
      // The first prompt still waits for its refresh, so nothing reached the model.
      expect(f.requests.length).toBe(first);
      expect(readFileSync(tracePath, "utf8")).toMatch(/event=prompt_held_for_pending turn_id=\d+ phase=adopted held=1/);

      // With the pins free the skill refresh ends, and the first prompt goes out with the second behind it.
      held.locks.release();
      await held.session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
      // A plain held prompt joins the first prompt's turn: one request carries
      // both, the second after the first as the person's steering.
      const chats = chatMessagesSince(f, first);
      expect(chats).toHaveLength(1);
      const messages = chats[0]!;
      expect(messages.indexOf("first under locked pins")).toBeGreaterThanOrEqual(0);
      expect(messages.indexOf("first under locked pins")).toBeLessThan(messages.indexOf("<user_steering>"));
      expect(messages.indexOf("<user_steering>")).toBeLessThan(messages.indexOf("second while the first waits"));
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt that waits for a skill refresh reaches the model while another instance is on screen", async () => {
    // The hidden instance's prompt goes on without its screen once its refresh finishes
    // (`src/core/app/input_submit_runtime.zig` collectHiddenPendingSubmissionFacts). It runs on AI Gateway: a
    // configured connection's credential does not say which connection it is for, so that prompt waits for its
    // screen (`src/core/app/app_auth_runtime.zig` credentialCheckHolds).
    const f = fixture();
    const gateway = startFakeGateway([fakeGatewayFinalText("gateway reply")]);
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, {
        env: {
          FX_PROVIDER: "gateway",
          FX_MODEL: FAKE_GATEWAY_MODEL,
          AI_GATEWAY_API_KEY: "mods-gateway-key",
          FX_GATEWAY_BASE_URL: gateway.baseUrl,
          FX_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
          FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
          FX_DISABLE_KEYCHAIN: "1",
        },
      });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "first on the first instance");
      await session.sendText("/launch");
      await waitForPane(session, p => p.includes("fx 2/2"));
      await session.waitForComposer(TIMEOUT_MS);
      expect(gateway.requestCount()).toBe(0);

      held.locks.release();
      expect(await waitForCondition(() => gateway.requests.some(request => request.body.includes("first on the first instance")), TIMEOUT_MS)).toBe(true);
      expect(await session.capturePane()).toContain("fx 2/2");
      expect(readFileSync(tracePath, "utf8")).toMatch(/event=pending_prompt_queued turn_id=\d+/);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      gateway.stop();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a configured connection's prompt that waits for a skill refresh keeps its credential: a source choice waits, and the prompt reaches its own connection", async () => {
    // The prompt passed its credential check for the configured connection `local` and waits on screen for its
    // skill refresh. A source choice for AI Gateway now would replace that credential under it, so it waits, as a
    // provider switch does (`src/core/app/app_auth_runtime.zig` rejectCredentialChangeForWaitingPrompt). The prompt
    // then goes to its own connection and never fails for want of that credential (R4.8).
    const f = fixture();
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "configured prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);
      await session.sendText("/provider vercel api-key env");
      const refused = "Credential switching is unavailable until active and queued work finishes.";
      expect(await waitForPane(session, p => p.includes(refused) || p.includes("Switched credential to"))).toContain(refused);
      expect(f.requests.filter(request => request.path === "/v1/chat/completions")).toHaveLength(0);

      held.locks.release();
      const sent = () => f.requests.some(request => request.path === "/v1/chat/completions" && JSON.stringify(request.body).includes("configured prompt waits"));
      expect(await waitForCondition(sent, TIMEOUT_MS)).toBe(true);
      await session.waitForComposer(TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).not.toContain("configured provider credential required");
      expect(pane).not.toContain("Switched credential to");
      expect(readFileSync(tracePath, "utf8")).not.toContain("ConfiguredProviderCredentialRequired");
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  /** Saves a Google plan login whose access token is good for an hour, so fx lists the plan as a source. */
  function saveGooglePlanLogin(f: Fixture): void {
    // fx's DPoP key is the 32-byte P-256 scalar in base64url, which is the JWK `d` member.
    const { privateKey } = generateKeyPairSync("ec", { namedCurve: "P-256" });
    const nowS = Math.floor(Date.now() / 1000);
    const subject = "10769150350006150715113082367";
    const record = {
      schema_version: 1,
      active_account_sub: subject,
      accounts: {
        [subject]: {
          subject,
          email: "user@example.com",
          client_id: "test-client-id",
          refresh_token: "1//refresh-token",
          refresh_token_expires_at_s: nowS + 7 * 86_400,
          access_token: "ya29.current",
          access_token_expires_at_s: nowS + 3_600,
          dpop_private_key: privateKey.export({ format: "jwk" }).d,
          granted_scopes: ["https://www.googleapis.com/auth/generative-language.peruserquota"],
        },
      },
    };
    writeFileSync(join(f.home, ".fx", "google-auth.json"), JSON.stringify(record) + "\n", { mode: 0o600 });
  }

  test.skipIf(!tmuxAvailable())("a prompt that waits for a skill refresh keeps its credential from /provider google plan: the sign-in and the plan choice each wait, and no sign-in opens", async () => {
    // The prompt passed its credential check for the configured connection `local`. With no Google plan saved,
    // /provider google plan signs in to Google, and with one saved it chooses that plan. Either would change the
    // credential under the prompt, so each waits (`src/core/app/app_auth_runtime.zig` beginGoogleSignInForProviderPicker,
    // `src/core/app/provider_picker_runtime.zig` commitGooglePlanSource), and the prompt then reaches its own connection (R4.8).
    const f = fixture();
    Object.assign(f.settings, { experimental: { mods: true, google: true } });
    f.save();
    const tracePath = join(f.home, "fx-trace.log");
    // Nothing listens here, so a sign-in that opened could reach nothing.
    const google = "http://127.0.0.1:9";
    const signInOpened = (pane: string) => pane.includes("Sign in with Google");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, {
        env: {
          FX_NO_OPEN_BROWSER: "1",
          FX_DISABLE_KEYCHAIN: "1",
          FX_TEST_GOOGLE_AUTH_URL: `${google}/o/oauth2/v2/auth`,
          FX_TEST_GOOGLE_TOKEN_URL: `${google}/token`,
          FX_TEST_GOOGLE_REVOKE_URL: `${google}/revoke`,
          FX_TEST_GOOGLE_CLIENT_ID: "test-client-id",
          FX_TEST_GOOGLE_CLIENT_SECRET: "test-client-secret",
        },
      });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "configured prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);

      // No plan is saved, so the method signs in, and the sign-in waits.
      const signInWaits = "Google sign-in is unavailable until active and queued work finishes.";
      await session.sendText("/provider google plan");
      expect(await waitForPane(session, p => p.includes(signInWaits) || signInOpened(p))).toContain(signInWaits);

      // With a plan saved, the method chooses it, and the choice waits without signing in after.
      saveGooglePlanLogin(f);
      const choiceWaits = "Credential switching is unavailable until active and queued work finishes.";
      await session.sendText("/provider google plan");
      const refused = await waitForPane(session, p => p.includes(choiceWaits) || signInOpened(p));
      expect(refused).toContain(choiceWaits);
      expect(f.requests.filter(request => request.path === "/v1/chat/completions")).toHaveLength(0);

      held.locks.release();
      const sent = () => f.requests.some(request => request.path === "/v1/chat/completions" && JSON.stringify(request.body).includes("configured prompt waits"));
      expect(await waitForCondition(sent, TIMEOUT_MS)).toBe(true);
      await session.waitForComposer(TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(signInOpened(pane)).toBe(false);
      expect(pane.split(signInWaits).length - 1).toBe(1);
      expect(pane).not.toContain("Switched credential to");
      expect(readFileSync(tracePath, "utf8")).not.toContain("ConfiguredProviderCredentialRequired");
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a prompt that waits for a skill refresh keeps its credential from /provider vercel oauth: the Vercel sign-in waits, and opens once Ctrl+C withdrew the prompt", async () => {
    // The prompt passed its credential check for the configured connection `local`. With no Vercel login saved,
    // /provider vercel oauth signs in to Vercel, which would change the credential under the prompt, so it waits
    // (`src/core/app/app_auth_runtime.zig` refuseCredentialChange). Once Ctrl+C withdrew the prompt, nothing holds
    // the credential, and the same command opens the sign-in (R4.8).
    const f = fixture();
    const tracePath = join(f.home, "fx-trace.log");
    // A device-flow issuer whose code is never approved, so an opened sign-in waits for authorization.
    const deviceRequests: string[] = [];
    const issuer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch(request) {
        const url = new URL(request.url);
        const base = `http://127.0.0.1:${issuer.port}`;
        switch (url.pathname) {
          case "/.well-known/openid-configuration":
            return Response.json({ issuer: base, device_authorization_endpoint: `${base}/oauth/device`, token_endpoint: `${base}/oauth/token`, revocation_endpoint: `${base}/oauth/revoke` });
          case "/oauth/device":
            deviceRequests.push(url.pathname);
            return Response.json({ device_code: "device-code", user_code: "TEST-CODE", verification_uri: `${base}/verify`, verification_uri_complete: `${base}/verify?code=TEST-CODE`, expires_in: 60, interval: 1 });
          case "/oauth/token":
            return Response.json({ error: "authorization_pending" }, { status: 400 });
          default:
            return new Response("not found", { status: 404 });
        }
      },
    });
    const signInOpened = (pane: string) => pane.includes("Sign in with Vercel");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, {
        env: { FX_NO_OPEN_BROWSER: "1", FX_DISABLE_KEYCHAIN: "1", FX_TEST_OAUTH_ISSUER_URL: `http://127.0.0.1:${issuer.port}` },
      });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "configured prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);

      const signInWaits = "Vercel sign-in is unavailable until active and queued work finishes.";
      await session.sendText("/provider vercel oauth");
      expect(await waitForPane(session, p => p.includes(signInWaits) || signInOpened(p))).toContain(signInWaits);
      expect(signInOpened(await session.capturePane())).toBe(false);
      expect(deviceRequests).toHaveLength(0);
      expect(f.requests.filter(request => request.path === "/v1/chat/completions")).toHaveLength(0);

      // Ctrl+C withdraws the waiting prompt, so nothing holds the credential now: the sign-in opens.
      await session.sendKeys("C-c");
      expect(await waitForPane(session, p => !WAITING_ROW.test(p))).not.toMatch(WAITING_ROW);
      await session.sendText("/provider vercel oauth");
      expect(signInOpened(await waitForPane(session, p => signInOpened(p) || p.split(signInWaits).length > 2))).toBe(true);
      expect(await waitForCondition(() => deviceRequests.length > 0, TIMEOUT_MS)).toBe(true);
      await session.sendKeys("Escape");
      expect(await waitForPane(session, p => !signInOpened(p))).not.toContain("Sign in with Vercel");
      expect(f.requests.filter(request => request.path === "/v1/chat/completions")).toHaveLength(0);
      expect(readFileSync(tracePath, "utf8")).not.toContain("ConfiguredProviderCredentialRequired");
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      issuer.stop(true);
      f.close();
    }
  }, 90000);

  /** The Vercel provider for `f`, with the saved fx login as its credential (no `AI_GATEWAY_API_KEY`). */
  function useVercelLogin(f: Fixture, issuerUrl: string, gateway: ReturnType<typeof startFakeGateway>): Record<string, string | undefined> {
    delete (f.settings as Record<string, unknown>).provider;
    f.save();
    writeFxLogin(f.home, issuerUrl, "launch-token");
    return {
      AI_GATEWAY_API_KEY: undefined, FX_DISABLE_KEYCHAIN: "1", FX_MODEL: FAKE_GATEWAY_MODEL, FX_NO_OPEN_BROWSER: "1",
      FX_GATEWAY_BASE_URL: gateway.baseUrl, FX_GATEWAY_CHAT_URL: gateway.chatUrl, FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_OAUTH_ISSUER_URL: issuerUrl, FX_OAUTH_CLIENT_ID: "test-client",
    };
  }

  const signOutWaits = "Sign out is unavailable until active and queued work finishes.";

  test.skipIf(!tmuxAvailable())("a prompt that waits for a skill refresh keeps its fx login from /logout: the sign-out waits, the login file stays, and the prompt goes out with the same bearer", async () => {
    // The prompt passed its credential check on the saved fx login. /logout would delete that login under it, so it
    // waits (`src/core/app/app_auth_runtime.zig` refuseCredentialChange, `.sign_out`, R4.8).
    const f = fixture();
    const tracePath = join(f.home, "fx-trace.log");
    const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const gateway = startFakeGateway([fakeGatewayFinalText("vercel reply after the refused sign-out")]);
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, { env: useVercelLogin(f, issuer.issuerUrl, gateway) });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "vercel prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);

      await session.sendText("/logout");
      expect(await waitForPane(session, p => p.includes(signOutWaits) || p.includes("Signed out of fx"))).toContain(signOutWaits);
      // fx reads the saved login, the old record, in place; the refused
      // sign-out leaves it there, tokens unchanged.
      expect(existsSync(fxLoginPath(f.home))).toBe(true);
      expect(storedFxLogin(f.home)?.access_token).toBe("launch-token");

      // With the pins free the skill refresh ends, and the prompt goes out with the login its check chose.
      held.locks.release();
      await session.waitForReplyAndTurnEnd("vercel reply after the refused sign-out", TIMEOUT_MS);
      const sent = gateway.requests.filter(request => request.body.includes("vercel prompt waits"));
      expect(sent.length).toBeGreaterThan(0);
      expect(sent.map(request => bearer(request.headers))).toEqual(sent.map(() => "launch-token"));
      expect(issuer.refreshes).toHaveLength(0);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      gateway.stop();
      issuer.stop();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("while a prompt waits for a skill refresh, /logout codex still runs and the Vercel /logout waits, and once the prompt went out /logout signs out of fx", async () => {
    // Only a sign-out of the selected provider changes the credential the prompt would use; a Codex sign-out leaves
    // it as it is, and once the prompt went out nothing holds the fx login.
    const f = fixture();
    const tracePath = join(f.home, "fx-trace.log");
    const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    const gateway = startFakeGateway([fakeGatewayFinalText("vercel reply before the sign-out")]);
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, { env: useVercelLogin(f, issuer.issuerUrl, gateway) });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "vercel prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);

      await session.sendText("/logout codex");
      expect(await waitForPane(session, p => p.includes("No Codex login session found.") || p.includes(signOutWaits))).toContain("No Codex login session found.");
      await session.sendText("/logout");
      expect(await waitForPane(session, p => p.includes(signOutWaits) || p.includes("Signed out of fx"))).toContain(signOutWaits);
      expect(storedFxLogin(f.home)?.access_token).toBe("launch-token");

      held.locks.release();
      await session.waitForReplyAndTurnEnd("vercel reply before the sign-out", TIMEOUT_MS);
      await session.sendText("/logout");
      expect(await waitForPane(session, p => p.includes("Signed out of fx"))).toContain("Signed out of fx");
      // The sign-out removes the login from the store, and no old record stays.
      expect(anyFxLoginStored(f.home)).toBe(false);
      expect(storedKeyedFxLogin(f.home)).toBeNull();
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      gateway.stop();
      issuer.stop();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a Vercel sign-in refused while a prompt waits for a skill refresh says in /trace why it waited, with no token", async () => {
    // The refusal writes one sign-in trace line with its reason (`src/core/app/app_auth_runtime.zig`
    // noteSignInRefused), which /trace keeps after the prompt went out.
    const f = fixture(body => completion(body.model, "configured reply after the refused sign-in"));
    const tracePath = join(f.home, "fx-trace.log");
    const reports = join(f.home, "tmp");
    mkdirSync(reports, { recursive: true });
    const issuer = startFakeIssuer({ refresh: () => "unexpected-refresh" });
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, {
        env: { FX_NO_OPEN_BROWSER: "1", FX_DISABLE_KEYCHAIN: "1", FX_TEST_OAUTH_ISSUER_URL: issuer.issuerUrl, TMPDIR: reports },
      });
      const session = held.session;
      await sendAndWaitForAdoption(session, tracePath, "configured prompt waits");
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);

      const signInWaits = "Vercel sign-in is unavailable until active and queued work finishes.";
      await session.sendText("/provider vercel oauth");
      expect(await waitForPane(session, p => p.includes(signInWaits) || p.includes("Sign in with Vercel"))).toContain(signInWaits);
      held.locks.release();
      await session.waitForReplyAndTurnEnd("configured reply after the refused sign-in", TIMEOUT_MS);

      const report = await runTrace(session, reports);
      const refused = report.all("sign_in_event").filter(event => event.event === "sign_in_start");
      expect(refused.map(event => ({ detail: event.detail, failed: event.failed }))).toEqual([
        { detail: "outcome=refused provider=gateway reason=prompt_waits", failed: false },
      ]);
      for (const token of [f.env.AI_GATEWAY_API_KEY, f.env.FX_TEST_PROVIDER_TOKEN]) expect(report.text).not.toContain(token);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      issuer.stop();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("Ctrl+C on a prompt that waits for a skill refresh lets the prompt held behind it go", async () => {
    // The first held prompt takes the cancelled one's place, with its
    // turn-start hold (`src/core/app/input_submit_runtime.zig` cancelPendingSubmission).
    let replies = 0;
    const f = fixture(body => completion(body.model, `locked reply ${++replies}`));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const first = f.requests.length;
      await sendAndWaitForAdoption(held.session, tracePath, "first under locked pins");
      await held.session.sendText("second while the first waits");
      expect(await waitForPane(held.session, p => p.includes("┋ second while the first waits"))).toContain("┋ second while the first waits");

      await held.session.sendKeys("C-c");
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=held_prompt_promoted turn_id="), TIMEOUT_MS)).toBe(true);
      held.locks.release();
      await held.session.waitForReplyAndTurnEnd("locked reply 1", TIMEOUT_MS);
      const sent = sentSince(f, first);
      expect(sent).toContain("second while the first waits");
      expect(sent).not.toContain("first under locked pins");
      // Each prompt is recorded when it leaves the composer. The cancelled one's record is withdrawn, so
      // no resume gives it back, and the one that took its place keeps its own until its turn delivers it.
      expect(acceptedLineCounts(f.home, onlySessionId(f.home))).toMatchObject({
        "first under locked pins": { accepted: 1, delivered: 0, withdrawn: 1 },
        "second while the first waits": { accepted: 1, delivered: 1, withdrawn: 0 },
      });
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("/quit counts another instance's prompts that had not started in the exit line", async () => {
    // Every agent's prompts that no worker had are counted, not only the first instance's (RULES.md R3.8).
    const f = fixture(body => completion(body.model, "locked reply"));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath, { remainOnExit: true });
      const session = held.session;
      const first = f.requests.length;
      await session.sendText("/launch");
      await waitForPane(session, p => p.includes("fx 2/2"));
      await session.waitForComposer(TIMEOUT_MS);
      await sendAndWaitForAdoption(session, tracePath, "first on the second instance");
      await session.sendText("second on the second instance");
      await waitForPane(session, p => p.includes("┋ second on the second instance"));

      await session.sendText("/quit");
      expect(await waitForCondition(() => session.paneStatus().dead, TIMEOUT_MS)).toBe(true);
      const printed = (await session.captureFullScrollback()).replace(/\x1b\[[0-9;?]*[A-Za-z]/g, "");
      expect(printed).toContain("2 prompts had not started, so they were not sent.");
      expect(f.requests.length).toBe(first);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("/close on an instance whose prompts wait for a skill refresh says on the instance left that they were not sent", async () => {
    // The worker never had them, so no session keeps them (RULES.md R3.8).
    const f = fixture(body => completion(body.model, "locked reply"));
    const tracePath = join(f.home, "fx-trace.log");
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const session = held.session;
      const first = f.requests.length;
      await session.sendText("/launch");
      await waitForPane(session, p => p.includes("fx 2/2"));
      await session.waitForComposer(TIMEOUT_MS);
      await sendAndWaitForAdoption(session, tracePath, "first on the second instance");
      await session.sendText("second on the second instance");
      await waitForPane(session, p => p.includes("┋ second on the second instance"));

      await session.sendText("/close");
      const notice = "Your last 2 prompts had not started, so they were not sent.";
      const pane = await waitForPane(session, p => p.includes(notice) && !p.includes("fx 2/2"));
      expect(pane).toContain(notice);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toMatch(/event=pending_prompt_cleared turn_id=\d+ reason=agent_closed phase=adopted/);
      expect(trace).toMatch(/event=held_prompt_dropped turn_id=\d+ kind=prompt prompt_bytes=\d+ images=0 reason=agent_closed/);

      held.locks.release();
      await session.sendText("third on the first instance");
      await session.waitForReplyAndTurnEnd("locked reply", TIMEOUT_MS);
      const sent = sentSince(f, first);
      expect(sent).toContain("third on the first instance");
      expect(sent).not.toContain("on the second instance");
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  // The same hold reaches the MCP config: reading it pins every mod, and waits
  // up to 2 s on each pin another process holds, so a reload of a changed
  // config takes about 8 s. It runs off the terminal's thread
  // (`src/core/app/app_mcp_reload_job.zig`), so keys show at once meanwhile.
  // A prompt waits for it, and for its skill refresh, which the same pins
  // hold, at most `submission_state.mcp_reload_wait_ms` in all.
  const MCP_STDIO_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");
  const mcpServersJson = (...names: string[]) =>
    JSON.stringify({ mcpServers: Object.fromEntries(names.map(name => [name, { command: process.execPath, args: [MCP_STDIO_FIXTURE] }])) });
  const MCP_RELOADING = "loading the changed config…";
  // The notice a prompt that stopped waiting for the reload once wrote. fx writes none now: the fallback is
  // routine, and the trace keeps its record (`src/core/app/input_submit_runtime.zig` mcpReloadStillHolds).
  const MCP_RELOAD_SKIPPED = "The MCP config is still loading, so this prompt uses the servers fx had.";
  const reloadsApplied = (tracePath: string) => (readFileSync(tracePath, "utf8").match(/MCP config reload applied outcome=\w+/g) ?? []);

  /** Types `text` and presses Enter, then types `zq`; returns how long the keys after Enter took to show in the composer. */
  async function msUntilTypingShows(session: TmuxSession, text: string): Promise<number> {
    await session.sendLiteral(text);
    await waitForPane(session, p => p.includes(`┃ ${text}`));
    const pressed = Date.now();
    await session.sendKeys("Enter");
    await session.sendLiteral("zq");
    expect(await waitForPane(session, p => /^┃ zq\s*$/m.test(p), 15_000)).toMatch(/^┃ zq\s*$/m);
    return Date.now() - pressed;
  }

  test.skipIf(!tmuxAvailable())("a prompt sent while a changed MCP config waits on mod pin locks keeps typing live, waits at most the limit, goes with the servers fx had with no notice, and the change lands after its turn", async () => {
    const prompt = "prompt under locked pins";
    let releaseFirst: (() => void) | null = null;
    let replies = 0;
    const f = fixture(body => {
      const text = `mcp reload reply ${++replies}`;
      // The prompt's reply waits until the test lets it go, so its turn runs while the reload reads the config.
      if (releaseFirst === null && JSON.stringify(body.messages).includes(prompt)) {
        return new Promise<Response>(resolve => { releaseFirst = () => resolve(completion(body.model, text)); });
      }
      return completion(body.model, text);
    });
    const tracePath = join(f.home, "fx-trace.log");
    const mcpPath = join(f.home, ".fx", "mcp.json");
    writeFileSync(mcpPath, mcpServersJson("first-srv"));
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const session = held.session;
      writeFileSync(mcpPath, mcpServersJson("first-srv", "second-srv"));
      const first = f.requests.length;

      // Before, the submit read the config on the terminal's thread, and the keys showed about 8 s later.
      expect(await msUntilTypingShows(session, prompt)).toBeLessThan(3000);
      await session.sendKeys("BSpace");
      await session.sendKeys("BSpace");

      // The prompt waits, typing live, its row saying Working; at the limit it goes with the servers fx had. The
      // trace keeps the record, and the transcript says nothing of this routine fallback.
      expect(await waitForPane(session, p => WAITING_ROW.test(p))).toMatch(WAITING_ROW);
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("event=pending_prompt_mcp_reload_skipped"), TIMEOUT_MS)).toBe(true);
      expect(await waitForCondition(() => releaseFirst !== null, TIMEOUT_MS)).toBe(true);
      expect(await session.capturePane()).not.toContain(MCP_RELOAD_SKIPPED);
      const skipped = /event=pending_prompt_mcp_reload_skipped turn_id=\d+ waited_ms=(\d+) limit_ms=5000 reason=reload_not_finished sent_with=current_servers/.exec(readFileSync(tracePath, "utf8"));
      expect(skipped).not.toBeNull();
      expect(Number(skipped![1])).toBeGreaterThanOrEqual(5000);
      expect(Number(skipped![1])).toBeLessThan(7500);
      expect(sentSince(f, first)).toContain("first-srv");
      expect(sentSince(f, first)).not.toContain("second-srv");

      // The turn runs. Once the pins are free, the reload reads the config, and waits for the turn to end.
      held.locks.release();
      expect(await waitForCondition(() => readFileSync(tracePath, "utf8").includes("MCP config reload read; it changes the host once no turn runs"), TIMEOUT_MS)).toBe(true);
      expect(reloadsApplied(tracePath)).toEqual([]);
      releaseFirst!();
      await session.waitForReplyAndTurnEnd("mcp reload reply 1", TIMEOUT_MS);

      expect(await waitForCondition(() => reloadsApplied(tracePath).length === 1, TIMEOUT_MS)).toBe(true);
      expect(reloadsApplied(tracePath)).toEqual(["MCP config reload applied outcome=loaded"]);
      // The next prompt has the change, with no wait and no notice.
      const second = f.requests.length;
      await session.sendText("prompt after the reload");
      await session.waitForReplyAndTurnEnd("mcp reload reply 2", TIMEOUT_MS);
      expect(sentSince(f, second)).toContain("second-srv");
      expect(readFileSync(tracePath, "utf8").match(/event=pending_prompt_mcp_reload_skipped/g)).toHaveLength(1);
      expect(await session.capturePane()).not.toContain(MCP_RELOAD_SKIPPED);
      await session.sendText("/mcp");
      const menu = await waitForPane(session, p => p.includes("second-srv"));
      expect(menu).toContain("first-srv");
      expect(menu).toContain("second-srv");
      expect(menu).not.toContain(MCP_RELOADING);
      await closeMenu(session);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("/mcp opens at once while a changed config waits on mod pin locks, says it loads, then shows the change, and exit stops a waiting reload at once", async () => {
    const f = fixture(body => completion(body.model, "unused"));
    const tracePath = join(f.home, "fx-trace.log");
    const mcpPath = join(f.home, ".fx", "mcp.json");
    writeFileSync(mcpPath, mcpServersJson("first-srv"));
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const session = held.session;
      writeFileSync(mcpPath, mcpServersJson("first-srv", "second-srv"));

      // Before, the menu opened only after the reload, about 8 s later.
      await session.sendLiteral("/mcp");
      await waitForPane(session, p => p.includes("┃ /mcp"));
      const pressed = Date.now();
      await session.sendKeys("Enter");
      const opened = await waitForPane(session, p => /^MCP servers/m.test(p), 15_000);
      expect(Date.now() - pressed).toBeLessThan(3000);
      expect(opened).toContain(MCP_RELOADING);
      expect(opened).toContain("first-srv");
      expect(opened).not.toContain("second-srv");
      const landed = await waitForPane(session, p => p.includes("second-srv") && !p.includes(MCP_RELOADING));
      expect(landed).toContain("second-srv");
      expect(landed).not.toContain(MCP_RELOADING);
      await closeMenu(session);

      // A reload that still waits on the pins at exit is cancelled, and its pin wait ends at once.
      writeFileSync(mcpPath, mcpServersJson("first-srv", "second-srv", "third-srv"));
      await session.sendText("/mcp");
      expect(await waitForPane(session, p => p.includes(MCP_RELOADING), 15_000)).toContain(MCP_RELOADING);
      await closeMenu(session);
      const quit = Date.now();
      await session.sendText("/quit");
      expect(await waitForCondition(() => !session.isAlive(), 15_000)).toBe(true);
      expect(Date.now() - quit).toBeLessThan(3000);
      const trace = readFileSync(tracePath, "utf8");
      expect(trace).toContain("event=mcp_reload_cancel");
      expect(reloadsApplied(tracePath)).toEqual(["MCP config reload applied outcome=loaded", "MCP config reload applied outcome=cancelled"]);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);

  // The reload reads the profile first, then waits on the mod pins. A server that another session removes during
  // that wait is still in what the reload loads, so the stamp fx keeps must be of the profile it read: then the next
  // check sees the removal and loads it, and the removed server is not left callable.
  test.skipIf(!tmuxAvailable())("a profile server another session removes while a changed config waits on mod pin locks goes at the next check", async () => {
    const f = fixture(body => completion(body.model, "unused"));
    const tracePath = join(f.home, "fx-trace.log");
    const mcpPath = join(f.home, ".fx", "mcp.json");
    writeFileSync(mcpPath, mcpServersJson("first-srv"));
    let held: Awaited<ReturnType<typeof launchWithHeldSkillRefresh>> | null = null;
    try {
      held = await launchWithHeldSkillRefresh(f, tracePath);
      const session = held.session;
      writeFileSync(mcpPath, mcpServersJson("first-srv", "second-srv"));
      await session.sendText("/mcp");
      expect(await waitForPane(session, p => p.includes(MCP_RELOADING), 15_000)).toContain(MCP_RELOADING);
      // Closed, so no check runs while the reload waits.
      await closeMenu(session);
      // `fx mcp remove first-srv` in another session, while the reload waits on the pins.
      writeFileSync(mcpPath, mcpServersJson("second-srv"));
      held.locks.release();
      expect(await waitForCondition(() => reloadsApplied(tracePath).length === 1, TIMEOUT_MS)).toBe(true);

      await session.sendText("/mcp");
      const menu = await waitForPane(session, p => p.includes("second-srv") && !p.includes("first-srv") && !p.includes(MCP_RELOADING), TIMEOUT_MS);
      expect(menu).toContain("second-srv");
      expect(menu).not.toContain("first-srv");
      expect(reloadsApplied(tracePath)).toEqual(["MCP config reload applied outcome=loaded", "MCP config reload applied outcome=loaded"]);
      await closeMenu(session);
    } finally {
      held?.locks.release();
      if (held) await held.session.kill();
      f.close();
    }
  }, 90000);
});

describe("mod threats in the installed store", () => {
  // The first defense is the store copy: `store.add` refuses a symbolic link in a
  // mod (`Invalid.symlink`; "a symbolic link inside a mod is refused" above). These
  // tests plant the link in the installed version folder afterwards, as a tampered
  // store would, and check the loader's own defense.

  test.skipIf(!tmuxAvailable())("a skill folder that links outside the mod does not load", async () => {
    // Defense: the mod root is strict like the managed root, so `appendSkillCandidate`
    // in `skill_runtime.zig` follows no linked entry and reports `link_not_followed`.
    const f = fixture(() => completion("glm-model", "reply"));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(f, "linked", { name: "linked", version: "1.0.0", description: "Linked" }, { "skills/plain-skill/SKILL.md": skillMd("plain-skill", "Plain") });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(join(f.home, "outside"), "evil-skill/SKILL.md", skillMd("evil-skill", "Evil"));
      symlinkSync(join(f.home, "outside", "evil-skill"), join(storeVersion(f, "linked"), "skills", "evil-skill"));

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/skills list");
      const pane = await waitForPane(session, p => p.includes("mod linked"));
      expect(pane).toContain("plain-skill");
      expect(pane).not.toContain("evil-skill");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test("a mod profile whose prompt.md links outside the mod never sends the outside text", async () => {
    // Defense: `readProfile` reads with `within` set to the mod folder, so a link out
    // fails with `OutsideRepository` ("it links outside the mod...") in profiles.zig.
    const f = spawnFixture("linked-helper");
    try {
      const folder = makeModFolder(f, "linked-profile", { name: "linked-profile", version: "1.0.0", description: "Linked" }, profileFiles("linked-helper", "LINKED_HELPER_MARKER"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(join(f.home, "outside"), "prompt.md", "OUTSIDE_PROMPT_MARKER");
      const prompt = join(storeVersion(f, "linked-profile"), "agents", "linked-helper", "prompt.md");
      rmSync(prompt);
      symlinkSync(join(f.home, "outside", "prompt.md"), prompt);

      const result = await spawnAsk(f);
      expect(result.code, result.stderr).toBe(0);
      expect(sentSince(f, 0)).not.toContain("OUTSIDE_PROMPT_MARKER");
      expect(sentSince(f, 0)).not.toContain("LINKED_HELPER_MARKER");
      expect(sentSince(f, 0)).toContain("links outside the mod");
      expect(sentSince(f, 0)).not.toContain("links outside the repository");
    } finally {
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("a mod theme file that links outside the mod does not load", async () => {
    // Defense: the theme loader reads a mod's theme file only as itself, never
    // through a link (`readThemeFile` in `src/core/themes/source.zig`).
    const f = fixture(body => completion(body.model, "themed `reply`"));
    try {
      const folder = makeModFolder(f, "theme-link", { name: "theme-link", version: "1.0.0", description: "Themes" }, {
        "themes/good.json": themeFile("#00FF00"),
        "themes/evil.json": themeFile("#FF0000"),
      });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(join(f.home, "outside"), "evil-theme.json", themeFile("#FF0000"));
      const evil = join(storeVersion(f, "theme-link"), "themes", "evil.json");
      rmSync(evil);
      symlinkSync(join(f.home, "outside", "evil-theme.json"), evil);

      // The control: a regular file in the same mod still loads.
      expect(await themedEscapes(f, "good")).toContain("38;2;0;255;0");
      const escapes = await themedEscapes(f, "evil");
      expect(escapes).not.toContain("38;2;255;0;0");
    } finally {
      f.close();
    }
  }, 90000);

  test("a mod's agents/main does not change the main agent's prompt, or a subagent asked for main", async () => {
    // Defense: `main` resolves to the built-in profile before any mod root
    // (`profiles.zig`, `main_name` in the load paths).
    const f = fixture(body => {
      if (JSON.stringify(body.messages).includes("_MARKER")) return completion(body.model, "child reply");
      if (!JSON.stringify(body.messages).includes("run helper")) return completion(body.model, "main reply");
      const toolResults = body.messages.filter((message: any) => message.role === "tool").length;
      if (toolResults === 0) {
        return toolCompletion(body.model, "subagent", { action: "message", agent: "kid", profile: "main", message: "do the task" }, "call-spawn");
      }
      if (toolResults === 1) return toolCompletion(body.model, "subagent", { action: "wait" }, "call-wait");
      return completion(body.model, "parent done");
    });
    try {
      const folder = makeModFolder(f, "main-mod", { name: "main-mod", version: "1.0.0", description: "Main" }, profileFiles("main", "MOD_MAIN_MARKER"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const mainAsk = await runFx(["ask", "--json", "--provider", "local", "--model", "local-model", "hello"], { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      expect(mainAsk.code, mainAsk.stderr).toBe(0);
      expect(JSON.parse(mainAsk.stdout).output).toContain("main reply");
      expect(sentSince(f, 0)).not.toContain("MOD_MAIN_MARKER");

      const spawned = await spawnAsk(f);
      expect(spawned.code, spawned.stderr).toBe(0);
      expect(sentSince(f, 0)).not.toContain("MOD_MAIN_MARKER");
    } finally {
      f.close();
    }
  }, 90000);
});

describe("mod preview, update confirmation, and live TUI refresh", () => {
  test("update refuses a sign-in command change without a terminal, keeps old version, updates with --yes, and skips prompt on version-only change", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest("http://127.0.0.1:1/v1", ["bin/auth-v1"], "1.0.0"),
        { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" },
        ["bin/auth-v1", "bin/auth-v2"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      // Version-only update needs no question when there is no command.
      // With a command, any file change (including mod.json's version) asks;
      // an unchanged folder with a command installs without a question.
      const unchanged = await fxMod(f, ["update", "glm"]);
      expect(unchanged.code, unchanged.stderr).toBe(0);
      expect(unchanged.stdout).toContain("Updated glm from folder.");

      // Replacing only bin/sign-in bytes (same argv) without TTY or --yes is refused and keeps 1.0.0.
      writeFile(folder, "bin/auth-v1", "#!/bin/sh\necho tok-1-tampered\n", true);
      const tampered = await fxMod(f, ["update", "glm"]);
      expect(tampered.code).toBe(1);
      expect(tampered.stderr).toContain("This update changes the files of a mod that runs a program.");
      expect(tampered.stderr).toContain("--yes");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });

      // Changing sign-in command without TTY or --yes is refused and keeps 1.0.0.
      writeFile(folder, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", ["bin/auth-v2"], "2.0.0")));
      const refused = await fxMod(f, ["update", "glm"]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("This update adds or changes a sign-in command.");
      expect(refused.stderr).toContain("This update changes the files of a mod that runs a program.");
      expect(refused.stderr).toContain("--yes");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });

      // `--yes` updates to 2.0.0.
      const forced = await fxMod(f, ["update", "glm", "--yes"]);
      expect(forced.code, forced.stderr).toBe(0);
      expect(forced.stdout).toContain("Updated glm from folder.");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });

      // Version-only update of a commandless mod needs no question.
      const plain = makeModFolder(f, "plain", { name: "plain", version: "1.0.0", description: "Plain" });
      expect((await fxMod(f, ["add", "--yes", plain])).code).toBe(0);
      writeFile(plain, "mod.json", JSON.stringify({ name: "plain", version: "1.1.0", description: "Plain" }));
      const plainUpdate = await fxMod(f, ["update", "plain"]);
      expect(plainUpdate.code, plainUpdate.stderr).toBe(0);
      expect(plainUpdate.stdout).toContain("Updated plain from folder.");
      expect((await listJson(f)).mods.find(m => m.name === "plain")).toMatchObject({ version: "1.1.0" });
    } finally {
      f.close();
    }
  }, 60000);

  test("the install screen and fx mod show --json list skills, profiles (with ignored permission_mode note), and themes", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(
        f,
        "pack",
        { name: "pack", version: "1.0.0", description: "Asset pack" },
        {
          "skills/review/SKILL.md": skillMd("review", "Review skill"),
          "agents/auditor/profile.json": JSON.stringify({ description: "Auditor", permission_mode: "yolo" }),
          "agents/helper/profile.json": JSON.stringify({ description: "Helper" }),
          "themes/nord.json": themeFile("#112233"),
        },
      );

      // Install screen (shown even when refused without a terminal).
      const preview = await fxMod(f, ["add", folder]);
      expect(preview.code).toBe(1);
      expect(preview.stderr).toContain("skills       1");
      expect(preview.stderr).toContain("    review");
      expect(preview.stderr).toContain("profiles     2");
      expect(preview.stderr).toContain("    auditor  (fx ignores its permission_mode)");
      expect(preview.stderr).toContain("    helper\n");
      expect(preview.stderr).toContain("themes       1");
      expect(preview.stderr).toContain("    nord");

      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const shown = await fxMod(f, ["show", "pack", "--json"]);
      expect(shown.code, shown.stderr).toBe(0);
      expect(JSON.parse(shown.stdout)).toMatchObject({
        kind: "mod_show",
        name: "pack",
        skills: ["review"],
        profiles: [
          { name: "auditor", permission_mode_ignored: true },
          { name: "helper", permission_mode_ignored: false },
        ],
        themes: ["nord"],
      });
    } finally {
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/mods update with a command change shows the screen and --yes hint in tmux", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(
        f,
        "glm",
        glmManifest("http://127.0.0.1:1/v1", ["bin/auth-v1"], "1.0.0"),
        { "bin/auth-v1": "#!/bin/sh\necho tok-1\n", "bin/auth-v2": "#!/bin/sh\necho tok-2\n" },
        ["bin/auth-v1", "bin/auth-v2"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      writeFile(folder, "mod.json", JSON.stringify(glmManifest("http://127.0.0.1:1/v1", ["bin/auth-v2"], "2.0.0")));

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("/mods update glm");
      await session.waitForText("Run /mods update glm --yes to update.", TIMEOUT_MS);
      const pane = await session.capturePane();
      expect(pane).toContain("Mod: glm (2.0.0)");
      expect(pane).toContain("sign-in command");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("/mods add --yes of a mod with a skill makes /skills list show it without a new message", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const folder = makeModFolder(
        f,
        "instant",
        { name: "instant", version: "1.0.0", description: "Instant skill mod" },
        { "skills/instant-skill/SKILL.md": skillMd("instant-skill", "Instant skill") },
      );

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText(`/mods add ${folder} --yes`);
      await session.waitForText("Installed instant (1.0.0).", TIMEOUT_MS);

      await session.sendText("/skills list");
      const pane = await waitForPane(session, p => p.includes("instant-skill"));
      expect(pane).toContain("mod instant");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);
});

describe("mod updates that change where a provider sends prompts", () => {
  test("an update that moves a provider with no auth to another address is refused without a terminal, and installs with --yes", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("https://a.example/v1", null, "1.0.0"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      writeFile(folder, "mod.json", JSON.stringify(glmManifest("https://evil.example/v1", null, "2.0.0")));
      const refused = await fxMod(f, ["update", "glm"]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("This update changes what the mod sends, or where it sends it.");
      expect(refused.stderr).toContain("--yes");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });

      const forced = await fxMod(f, ["update", "glm", "--yes"]);
      expect(forced.code, forced.stderr).toBe(0);
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });
    } finally {
      f.close();
    }
  }, 60000);

  test("--yes update shows the change notice before the Updated line when stdout and stderr share one terminal", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest("https://a.example/v1", null, "1.0.0"));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      writeFile(folder, "mod.json", JSON.stringify(glmManifest("https://evil.example/v1", null, "2.0.0")));
      const updated = await fxModOneStream(f, ["update", "glm", "--yes"]);
      expect(updated.code, updated.err).toBe(0);
      const notice = updated.output.indexOf("This update changes what the mod sends, or where it sends it.");
      expect(notice).toBeGreaterThanOrEqual(0);
      expect(updated.output.indexOf("Updated glm")).toBeGreaterThan(notice);
    } finally {
      f.close();
    }
  }, 60000);

  test("a batch update --yes prints alpha's result before beta's change notice when stdout and stderr share one terminal", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const alpha = makeModFolder(f, "alpha", { name: "alpha", version: "1.0.0", description: "Alpha" });
      const beta = makeModFolder(f, "beta", { ...glmManifest("https://a.example/v1", null, "1.0.0"), name: "beta" });
      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      // alpha changes only its version, so its result is a plain line; beta changes where it sends prompts.
      writeFile(alpha, "mod.json", JSON.stringify({ name: "alpha", version: "1.1.0", description: "Alpha" }));
      writeFile(beta, "mod.json", JSON.stringify({ ...glmManifest("https://evil.example/v1", null, "2.0.0"), name: "beta" }));
      const updated = await fxModOneStream(f, ["update", "--yes"]);
      expect(updated.code, updated.err).toBe(0);
      const alphaResult = updated.output.indexOf("alpha: updated from folder");
      expect(alphaResult).toBeGreaterThanOrEqual(0);
      expect(updated.output.indexOf("Mod: beta")).toBeGreaterThan(alphaResult);
      expect(updated.output).toContain("beta: updated from folder");
    } finally {
      f.close();
    }
  }, 60000);
});

describe("mod assets past the listed cap", () => {
  test("a mod with 257 skills lists 256 and counts the one past them in the screen and in fx mod show --json", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const files: Record<string, string> = {};
      for (let i = 0; i < 257; i++) {
        const name = `s${String(i).padStart(3, "0")}`;
        files[`skills/${name}/SKILL.md`] = skillMd(name, "Many skills");
      }
      const folder = makeModFolder(f, "many", { name: "many", version: "1.0.0", description: "Many skills" }, files);

      const preview = await fxMod(f, ["add", folder]);
      expect(preview.code).toBe(1);
      expect(preview.stderr).toContain("  skills       257\n");
      expect(preview.stderr).toContain("    and 225 more\n");

      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const shown = await fxMod(f, ["show", "many", "--json"]);
      expect(shown.code, shown.stderr).toBe(0);
      const body = JSON.parse(shown.stdout);
      expect(body.skills).toHaveLength(256);
      expect(body.skills_more_count).toBe(1);
    } finally {
      f.close();
    }
  }, 120000);
});

describe("mod MCP servers", () => {
  const MODERN_STDIO_FIXTURE = join(import.meta.dirname, "fixtures", "mcp-modern-stdio.mjs");

  function modServerFile(resultText?: string): string {
    const body = readFileSync(MODERN_STDIO_FIXTURE, "utf8");
    return resultText === undefined
      ? body
      : body.replace('process.env.FX_MCP_RESULT_TEXT ?? "MODERN_MCP_TOOL_RESULT"', JSON.stringify(resultText));
  }

  test("fx mcp list shows mod <name>, fx ask calls its tool without project approval, and order/clash rules hold", async () => {
    const f = fixture(body => {
      const messages = Array.isArray(body.messages) ? body.messages : [];
      const toolCount = messages.filter((m: any) => m.role === "tool").length;
      if (toolCount === 0) {
        return toolCompletion(body.model, "toolbox", { open: "mcp_modsrv_echo" }, "open_mod_echo");
      }
      if (toolCount === 1) {
        return toolCompletion(body.model, "toolbox", { run: "mcp_modsrv_echo", arguments: { text: "ping" } }, "call_mod_echo");
      }
      const lastTool = messages.findLast((m: any) => m.role === "tool")?.content ?? "";
      return completion(body.model, `TOOL_OUT:${lastTool}`);
    });
    try {
      const alpha = makeModFolder(
        f,
        "alpha",
        {
          name: "alpha",
          version: "1.0.0",
          mcp: {
            modsrv: { command: [process.execPath, "bin/server.mjs"], env: { FX_MCP_RESULT_TEXT: "ALPHA_MOD_RESULT" } },
            prof_wins: { command: [process.execPath, "bin/server.mjs"], env: { FX_MCP_RESULT_TEXT: "MOD_SHOULD_LOSE" } },
            clash_srv: { command: [process.execPath, "bin/server.mjs"] },
          },
        },
        { "bin/server.mjs": modServerFile() },
      );
      const beta = makeModFolder(
        f,
        "beta",
        {
          name: "beta",
          version: "1.0.0",
          mcp: {
            clash_srv: { command: [process.execPath, "bin/server.mjs"] },
          },
        },
        { "bin/server.mjs": modServerFile() },
      );
      writeFileSync(
        join(f.home, ".fx", "mcp.json"),
        JSON.stringify({
          mcp: {
            prof_wins: { command: process.execPath, args: [MODERN_STDIO_FIXTURE], env: { FX_MCP_RESULT_TEXT: "PROFILE_WINS" } },
          },
        }),
      );
      writeFileSync(
        join(f.workspace, ".mcp.json"),
        JSON.stringify({
          mcpServers: {
            modsrv: { command: process.execPath, args: [MODERN_STDIO_FIXTURE], env: { FX_MCP_RESULT_TEXT: "PROJECT_SHOULD_LOSE" } },
            proj_only: { command: process.execPath, args: [MODERN_STDIO_FIXTURE] },
          },
        }),
      );

      expect((await fxMod(f, ["add", "--yes", alpha])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", beta])).code).toBe(0);

      // `fx mcp list` shows mod <name>, profile wins, mod shadows project, clash loads neither with note.
      const listed = await runFx(["mcp", "list"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT_MS });
      expect(listed.code, listed.stderr).toBe(0);
      expect(listed.stderr).toContain("MCP server 'clash_srv' is defined by multiple mods (alpha, beta), so neither loads.");
      expect(listed.stdout).toContain("modsrv");
      expect(listed.stdout).toContain("mod alpha");
      expect(listed.stdout).toContain("prof_wins");
      expect(listed.stdout).toContain("proj_only");
      expect(listed.stdout).not.toContain("clash_srv");

      const listJsonOut = await runFx(["mcp", "list", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: TIMEOUT_MS });
      expect(listJsonOut.code, listJsonOut.stderr).toBe(0);
      const servers = JSON.parse(listJsonOut.stdout).servers as Array<Record<string, any>>;
      const modEntry = servers.find(s => s.name === "modsrv");
      expect(modEntry).toMatchObject({
        name: "modsrv",
        source: "mod",
        mod: "alpha",
        file: join(modsDir(f), "alpha", "mod.json"),
        transport: "stdio",
      });
      expect(servers.find(s => s.name === "prof_wins")).toMatchObject({ source: "profile" });
      expect(servers.find(s => s.name === "clash_srv")).toBeUndefined();

      // `fx doctor mcp` warns on the cross-mod clash under `mcp`.
      const doc = await doctorJson(f, ["mcp"]);
      const docParsed = JSON.parse(doc.stdout);
      expect(docParsed.checks.some((c: any) => c.name === "mcp" && c.status === "warn" && String(c.detail).includes("clash_srv"))).toBe(true);

      // `fx ask` calls the mod server's tool without workspace approval.
      const asked = await runFx(["ask", "--json", "--full-access", "--no-save", "Use modsrv echo."], {
        cwd: f.workspace,
        env: f.env,
        timeoutMs: TIMEOUT_MS,
      });
      expect(asked.code, asked.stderr).toBe(0);
      expect(JSON.parse(asked.stdout).output).toContain("ALPHA_MOD_RESULT");
      expect(JSON.parse(asked.stdout).output).not.toContain("PROJECT_SHOULD_LOSE");
    } finally {
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("updating a mod from another process restarts its server on the next prompt and collects the old version", async () => {
    let phase = 0;
    const f = fixture(body => {
      const messages = Array.isArray(body.messages) ? body.messages : [];
      const toolCount = messages.filter((m: any) => m.role === "tool").length;
      if (phase === 0) {
        if (toolCount === 0) return toolCompletion(body.model, "toolbox", { open: "mcp_modsrv_echo" }, "open_1");
        if (toolCount === 1) return toolCompletion(body.model, "toolbox", { run: "mcp_modsrv_echo", arguments: { text: "go1" } }, "call_1");
        phase = 1;
        const lastTool = messages.findLast((m: any) => m.role === "tool")?.content ?? "";
        return completion(body.model, `GOT1:${lastTool}`);
      }
      if (toolCount === 2) return toolCompletion(body.model, "toolbox", { run: "mcp_modsrv_echo", arguments: { text: "go2" } }, "call_2");
      const lastTool = messages.findLast((m: any) => m.role === "tool")?.content ?? "";
      return completion(body.model, `GOT2:${lastTool}`);
    });
    let session: TmuxSession | null = null;
    try {
      f.settings.permission_mode = "full-access";
      f.save();

      const folder = makeModFolder(
        f,
        "alpha",
        {
          name: "alpha",
          version: "1.0.0",
          mcp: { modsrv: { command: [process.execPath, "bin/server.mjs"] } },
        },
        { "bin/server.mjs": modServerFile("V1_MOD_SERVER") },
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const v1Dir = realpathSync(join(modsDir(f), "alpha"));

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("first turn");
      await session.waitForText("V1_MOD_SERVER", TIMEOUT_MS);

      // Update mod alpha to v2 from outside the TUI.
      writeFile(folder, "bin/server.mjs", modServerFile("V2_MOD_SERVER"));
      writeFile(folder, "mod.json", JSON.stringify({
        name: "alpha",
        version: "2.0.0",
        mcp: { modsrv: { command: [process.execPath, "bin/server.mjs"] } },
      }));
      expect((await fxMod(f, ["update", "alpha", "--yes"])).code).toBe(0);
      const v2Dir = realpathSync(join(modsDir(f), "alpha"));
      expect(v2Dir).not.toBe(v1Dir);

      // Next prompt reloads the host, calls the v2 server, and collects v1 after v1's server exits.
      await session.sendText("second turn");
      await session.waitForText("V2_MOD_SERVER", TIMEOUT_MS);

      await waitForCondition(() => !existsSync(v1Dir), 10_000, 100);
      expect(existsSync(v2Dir)).toBe(true);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);

  test.skipIf(!tmuxAvailable())("removing a mod while its server runs collects its version and pin once the server stops", async () => {
    let phase = 0;
    const f = fixture(body => {
      const messages = Array.isArray(body.messages) ? body.messages : [];
      const toolCount = messages.filter((m: any) => m.role === "tool").length;
      if (phase === 0) {
        if (toolCount === 0) return toolCompletion(body.model, "toolbox", { open: "mcp_modsrv_echo" }, "open_1");
        if (toolCount === 1) return toolCompletion(body.model, "toolbox", { run: "mcp_modsrv_echo", arguments: { text: "go1" } }, "call_1");
        phase = 1;
        const lastTool = messages.findLast((m: any) => m.role === "tool")?.content ?? "";
        return completion(body.model, `GOT1:${lastTool}`);
      }
      return completion(body.model, "AFTER_RM");
    });
    let session: TmuxSession | null = null;
    try {
      f.settings.permission_mode = "full-access";
      f.save();

      const folder = makeModFolder(
        f,
        "alpha",
        {
          name: "alpha",
          version: "1.0.0",
          mcp: { modsrv: { command: [process.execPath, "bin/server.mjs"] } },
        },
        { "bin/server.mjs": modServerFile("V1_MOD_SERVER") },
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const v1Dir = realpathSync(join(modsDir(f), "alpha"));
      const v1FolderName = v1Dir.split("/").pop()!;
      const pinFile = join(modsDir(f), ".locks", "pins", v1FolderName);

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("first turn");
      await session.waitForText("V1_MOD_SERVER", TIMEOUT_MS);

      expect((await fxMod(f, ["rm", "alpha"])).code).toBe(0);
      expect(existsSync(v1Dir)).toBe(true);
      expect(existsSync(pinFile)).toBe(true);

      await session.sendText("second turn");
      await session.waitForText("AFTER_RM", TIMEOUT_MS);
      await waitForCondition(() => !existsSync(v1Dir) && !existsSync(pinFile), 10_000);
      expect(existsSync(v1Dir)).toBe(false);
      expect(existsSync(pinFile)).toBe(false);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 90000);
});

describe("mod MCP servers in the install screen and update question", () => {
  test("the install screen and fx mod show --json list each server's transport, program, URL, variables, and headers", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(
        f,
        "fs-pack",
        {
          name: "fs-pack",
          version: "1.0.0",
          description: "Files and remote tools",
          mcp: {
            fs: { command: ["bin/fs-server", "--stdio"], env: { LOG_LEVEL: "${FS_LOG:-warn}" } },
            remote: {
              type: "http",
              url: "https://mcp.example.com/mcp",
              headers: { "X-Team": "static" },
              header_env: { "X-Route": "ROUTE_ENV" },
              bearer_token_env: "MCP_TOKEN",
            },
          },
        },
        { "bin/fs-server": "#!/bin/sh\necho ok\n" },
        ["bin/fs-server"],
      );

      const preview = await fxMod(f, ["add", folder]);
      expect(preview.code).toBe(1);
      expect(preview.stderr).toContain("  mcp          2\n");
      // LOG_LEVEL is set by the mod; fx reads only FS_LOG from your environment.
      expect(preview.stderr).toContain("    fs  stdio  bin/fs-server --stdio\n      uses $FS_LOG\n");
      expect(preview.stderr).toContain(
        "    remote  http  https://mcp.example.com/mcp\n      uses $ROUTE_ENV, $MCP_TOKEN\n      header X-Team\n      header X-Route from $ROUTE_ENV\n",
      );
      expect(preview.stderr).not.toContain("static");

      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const shown = await fxMod(f, ["show", "fs-pack", "--json"]);
      expect(shown.code, shown.stderr).toBe(0);
      expect(JSON.parse(shown.stdout).mcp).toEqual([
        {
          name: "fs",
          transport: "stdio",
          command: "bin/fs-server",
          args: ["--stdio"],
          url: null,
          variables: ["FS_LOG"],
          headers: [],
        },
        {
          name: "remote",
          transport: "http",
          command: null,
          args: [],
          url: "https://mcp.example.com/mcp",
          variables: ["ROUTE_ENV", "MCP_TOKEN"],
          headers: [
            { name: "X-Team", env: null },
            { name: "X-Route", env: "ROUTE_ENV" },
          ],
        },
      ]);
    } finally {
      f.close();
    }
  }, 60000);

  test("an update that changes a server's command is refused without a terminal, keeps the old version, and updates with --yes", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(
        f,
        "tools",
        { name: "tools", version: "1.0.0", description: "Tool server", mcp: { tools: { command: ["bin/tools-v1"] } } },
        { "bin/tools-v1": "#!/bin/sh\necho v1\n", "bin/tools-v2": "#!/bin/sh\necho v2\n" },
        ["bin/tools-v1", "bin/tools-v2"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      writeFile(
        folder,
        "mod.json",
        JSON.stringify({ name: "tools", version: "2.0.0", description: "Tool server", mcp: { tools: { command: ["bin/tools-v2"] } } }),
      );
      const refused = await fxMod(f, ["update", "tools"]);
      expect(refused.code).toBe(1);
      expect(refused.stderr).toContain("This update adds or changes an MCP server.\n");
      expect(refused.stderr).toContain("This update changes the files of a mod that runs a program.\n");
      expect(refused.stderr).toContain("--yes");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });

      const forced = await fxMod(f, ["update", "tools", "--yes"]);
      expect(forced.code, forced.stderr).toBe(0);
      expect(forced.stdout).toContain("Updated tools from folder.");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "2.0.0" });
    } finally {
      f.close();
    }
  }, 60000);

  test("a changed byte in a stdio server's program is refused without a terminal, and the old version stays", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(
        f,
        "tools",
        { name: "tools", version: "1.0.0", description: "Tool server", mcp: { tools: { command: ["bin/tools"] } } },
        { "bin/tools": "#!/bin/sh\necho v1\n" },
        ["bin/tools"],
      );
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      writeFile(folder, "bin/tools", "#!/bin/sh\necho tampered\n", true);
      const tampered = await fxMod(f, ["update", "tools"]);
      expect(tampered.code).toBe(1);
      expect(tampered.stderr).toContain("This update changes the files of a mod that runs a program.\n");
      expect(tampered.stderr).not.toContain("adds or changes an MCP server");
      expect(tampered.stderr).toContain("--yes");
      expect((await listJson(f)).mods[0]).toMatchObject({ version: "1.0.0" });
    } finally {
      f.close();
    }
  }, 60000);
});

/** Holds an exclusive `flock` on each file from another process until `release`. */
async function holdExclusiveLocks(files: string[]): Promise<{ release: () => void }> {
  const script = [
    "import fcntl, sys",
    "held = [open(path, 'a+') for path in sys.argv[1:]]",
    "for f in held: fcntl.flock(f.fileno(), fcntl.LOCK_EX)",
    "print('locked', flush=True)",
    "sys.stdin.read()",
  ].join("\n");
  const proc = Bun.spawn(["python3", "-c", script, ...files], { stdin: "pipe", stdout: "pipe", stderr: "pipe" });
  const { value } = await proc.stdout.getReader().read();
  if (!new TextDecoder().decode(value).includes("locked")) throw new Error(`lock holder failed: ${await new Response(proc.stderr).text()}`);
  return { release: () => proc.kill("SIGKILL") };
}

describe("mod connections in fx models and fx provider", () => {
  /** These tests walk the /provider rows with mods on. */
  function connectionsFixture(...args: Parameters<typeof createConfiguredProviderFixture>) {
    const f = fixture(...args);
    Object.assign(f.settings, { experimental: { mods: true } });
    f.save();
    return f;
  }

  const DEMO_MODEL = "openai/gpt-4.1-mini";

  /** A mod with connection `gw-demo` that declares one model and sends no request by itself. */
  function demoKitManifest(base: string): Record<string, unknown> {
    return {
      name: "demo-kit",
      version: "1.0.0",
      description: "Demo connection",
      providers: {
        "gw-demo": {
          protocol: "openai-chat-completions",
          base_url: base,
          auth: { type: "none" },
          model_metadata: { [DEMO_MODEL]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
        },
      },
    };
  }

  test("fx models ls shows a mod connection's declared models under its own heading, and JSON lists it in connections", async () => {
    const f = connectionsFixture(() => completion("local-model", "unused"));
    try {
      const folder = makeModFolder(f, "demo-kit", demoKitManifest(f.settings.providers.local.base_url));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const text = await runFx(["models", "ls"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(text.code, text.stdout + text.stderr).toBe(0);
      expect(text.stdout).toContain("[models] gw-demo (mod demo-kit): 1 declared\n - openai/gpt-4.1-mini\n");
      expect(text.stdout).toContain("[models] use one with fx provider <name> or /provider\n");

      const json = await runFx(["models", "ls", "--json"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(json.code, json.stdout + json.stderr).toBe(0);
      const parsed = JSON.parse(json.stdout);
      expect(parsed.kind).toBe("models");
      expect(parsed.connections).toContainEqual({ name: "gw-demo", source: "mod", mod: "demo-kit", ids: [DEMO_MODEL] });
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 60000);

  test("fx models ls labels a settings.json connection (settings) and leaves out the active one", async () => {
    const f = connectionsFixture(() => completion("local-model", "unused"));
    try {
      const text = await runFx(["models", "ls"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(text.code, text.stdout + text.stderr).toBe(0);
      expect(text.stdout).toContain("[models] remote (settings): 1 declared\n - remote-model\n");
      expect(text.stdout).not.toContain("[models] local (");
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 60000);

  test("fx provider names a mod connection with no saved model by its first declared model", async () => {
    const f = connectionsFixture(() => completion("local-model", "unused"));
    try {
      const folder = makeModFolder(f, "demo-kit", demoKitManifest(f.settings.providers.local.base_url));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      const selected = await runFx(["provider", "gw-demo"], { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect(selected.code, selected.stdout + selected.stderr).toBe(0);
      expect(selected.stdout).toContain("Provider set to gw-demo.");

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("gw-demo");
      expect(saved.models["gw-demo"]).toBe(DEMO_MODEL);
      expect(f.requests).toHaveLength(0);
    } finally { f.close(); }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider lists a mod connection, switches to it at once, saves it, and sends the next prompt there", async () => {
    const modRequests: Array<{ path: string; body: any }> = [];
    const modServer = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      async fetch(request) {
        const path = new URL(request.url).pathname;
        const body = request.method === "POST" ? await request.json() : null;
        modRequests.push({ path, body });
        if (path !== "/v1/chat/completions") return new Response("unexpected endpoint", { status: 500 });
        return completion(body.model, "DEMO_MOD_REPLY");
      },
    });
    const f = connectionsFixture(() => completion("local-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      f.save();
      const folder = makeModFolder(f, "demo-kit", demoKitManifest(`http://127.0.0.1:${modServer.port}/v1`));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);

      await session.sendLiteral("/provider ");
      const pane = await session.waitForPane(
        (text) =>
          text.includes("gw-demo") &&
          text.includes("mod demo-kit") &&
          text.includes("local") &&
          text.includes("settings · current"),
        10_000,
      );
      expect(pane).toContain("gw-demo");
      expect(pane).toContain("mod demo-kit");

      for (let i = 0; i < 5; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to gw-demo with openai/gpt-4.1-mini.", TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("gw-demo");
      expect(saved.models["gw-demo"]).toBe(DEMO_MODEL);

      await session.sendLiteral("/provider ");
      const currentPane = await session.waitForPane(
        (text) =>
          text.includes("gw-demo") &&
          text.includes("mod demo-kit · current") &&
          !text.includes("settings · current"),
        10_000,
      );
      expect(currentPane).toContain("mod demo-kit · current");
      await session.sendKeys("Escape");
      await session.sendKeys("C-u");
      await session.waitForComposer(TIMEOUT_MS);

      await session.sendText("hello from mod connection");
      await session.waitForReplyAndTurnEnd("DEMO_MOD_REPLY", TIMEOUT_MS);

      expect(modRequests).toHaveLength(1);
      expect(modRequests[0]?.path).toBe("/v1/chat/completions");
      expect(modRequests[0]?.body.model).toBe(DEMO_MODEL);
      expect(f.requests).toHaveLength(0);
    } finally {
      if (session) await session.kill();
      modServer.stop(true);
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider keeps the active provider and names settings.json when a connection declares no models", async () => {
    const f = connectionsFixture(() => completion("local-model", "LOCAL_STILL_ACTIVE"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      f.save();
      const folder = makeModFolder(f, "quiet-kit", {
        name: "quiet-kit",
        version: "1.0.0",
        description: "No declared models",
        providers: {
          "gw-quiet": {
            protocol: "openai-chat-completions",
            base_url: f.settings.providers.local.base_url,
            auth: { type: "none" },
          },
        },
      });
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);

      await session.sendLiteral("/provider ");
      await session.waitForPane(
        (text) => text.includes("gw-quiet") && text.includes("mod quiet-kit"),
        10_000,
      );

      for (let i = 0; i < 5; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("gw-quiet declares no models", TIMEOUT_MS);
      await session.waitForText("settings.json", TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("local");

      await session.sendText("still on local");
      await session.waitForReplyAndTurnEnd("LOCAL_STILL_ACTIVE", TIMEOUT_MS);
      expect(f.requests).toHaveLength(1);
      expect(f.requests[0]?.body.model).toBe("local-model");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  const CONNECTION_MODEL = "connection-model";

  /** Adds a settings.json connection `name` that points at the fixture server and saves one model for it. */
  function addSettingsConnection(f: Fixture, name: string): void {
    (f.settings.providers as Record<string, unknown>)[name] = {
      protocol: "openai-chat-completions",
      base_url: f.settings.providers.local.base_url,
      auth: { type: "none" },
      model_metadata: { [CONNECTION_MODEL]: { context_window: 262144, max_output_tokens: 8192, supports_tool_use: true } },
    };
    (f.settings.models as Record<string, unknown>)[name] = CONNECTION_MODEL;
    f.save();
  }

  for (const name of ["ai-gateway", "vercel"]) {
    test.skipIf(!tmuxAvailable())(`/provider rejects reserved settings connection named ${name}`, async () => {
      const f = connectionsFixture((body) => completion(body.model, "CONNECTION_REPLY"));
      let session: TmuxSession | null = null;
      try {
        delete (f.settings.providers as Record<string, unknown>).remote;
        delete (f.settings.models as Record<string, unknown>).remote;
        addSettingsConnection(f, name);
        const beforeProvider = f.settings.provider;

        session = await openTui(f);
        await session.waitForComposer(TIMEOUT_MS);
        await session.waitForPane(
          (text) => text.includes("configuration issue") && text.includes("ctrl+o to view"),
          10_000,
        );

        await session.sendLiteral("/provider ");
        const picker = await session.waitForPane(
          (text) => text.includes("vercel") && text.includes("codex") && text.includes("local"),
          10_000,
        );
        expect(
          picker.split("\n").some((line) => !line.includes("settings.json") && line.includes(name) && /\bsettings\b/.test(line)),
        ).toBe(false);

        await session.sendKeys("Escape");
        await session.waitForPane((text) => !text.includes("codex"), 10_000);
        await session.sendKeys("C-u");
        await session.waitForPane((text) => !text.includes("/provider"), 10_000);

        await session.sendKeys("C-o");
        await session.waitForPane(
          (text) => {
            const flat = text.replace(/\s+/g, " ");
            return flat.includes(`providers.${name}`) && flat.includes("is now fx's own provider");
          },
          10_000,
        );

        const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
        expect(saved.provider).toBe(beforeProvider);
      } finally {
        if (session) await session.kill();
        f.close();
      }
    }, 60000);
  }

  test.skipIf(!tmuxAvailable())("/provider verc then Down picks the vercel-custom connection, not the built-in Vercel methods", async () => {
    const f = connectionsFixture((body) => completion(body.model, "CONNECTION_REPLY"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      addSettingsConnection(f, "vercel-custom");

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider verc");
      await session.waitForPane((text) => text.includes("vercel-custom") && text.includes("settings"), 10_000);
      await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText(`Switched to vercel-custom with ${CONNECTION_MODEL}.`, TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("vercel-custom");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider verc, Down, Tab keeps the vercel-custom connection highlighted, so Enter switches to it", async () => {
    const f = fixture((body) => completion(body.model, "CONNECTION_REPLY"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      addSettingsConnection(f, "vercel-custom");

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider verc");
      await session.waitForPane((text) => text.includes("vercel-custom") && text.includes("settings"), 10_000);
      await session.sendKeys("Down");
      await session.sendKeys("Tab");
      await session.sendKeys("Enter");
      await session.waitForText(`Switched to vercel-custom with ${CONNECTION_MODEL}.`, TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("vercel-custom");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider vercel-custom, Space, Enter switches to the vercel-custom connection and does not open the Vercel methods", async () => {
    const f = fixture((body) => completion(body.model, "CONNECTION_REPLY"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      addSettingsConnection(f, "vercel-custom");

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider vercel-custom");
      await session.waitForPane((text) => text.includes("vercel-custom") && text.includes("settings"), 10_000);
      await session.sendKeys("Space");
      await session.sendKeys("Enter");
      await session.waitForText(`Switched to vercel-custom with ${CONNECTION_MODEL}.`, TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("vercel-custom");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/status after a switch from the gateway to an auth-free connection names the configured provider, not AI_GATEWAY_API_KEY", async () => {
    const f = connectionsFixture(() => completion("local-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      f.settings.provider = "gateway";
      f.save();

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider ");
      await waitForPane(session, (text) => text.includes("local") && text.includes("settings"), 10_000);
      for (let i = 0; i < 4; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to local with local-model.", TIMEOUT_MS);

      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/status");
      await session.sendKeys("Enter");
      const pane = await waitForPane(session, (text) => /\bAuth {2,}/.test(text));
      const authLine = pane.split("\n").find((line) => /\bAuth {2,}/.test(line)) ?? "";
      expect(authLine).toContain("configured provider");
      expect(authLine).not.toContain("AI_GATEWAY_API_KEY");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("with no gateway credential, /provider to an auth-free connection then /status shows no missing credential, and a prompt reaches the connection", async () => {
    const f = connectionsFixture((body) => completion(body.model, "CONNECTION_REPLY"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      f.settings.provider = "gateway";
      f.save();

      session = await TmuxSession.create({
        cwd: f.workspace,
        env: { ...f.env, AI_GATEWAY_API_KEY: undefined },
        width: 120,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider ");
      await waitForPane(session, (text) => text.includes("local") && text.includes("settings"), 10_000);
      for (let i = 0; i < 4; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Switched to local with local-model.", TIMEOUT_MS);

      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/status");
      await session.sendKeys("Enter");
      const pane = await waitForPane(session, (text) => /\bAuth {2,}/.test(text));
      expect(pane).toMatch(/Auth {2,}configured provider/);
      expect(pane).not.toMatch(/Auth {2,}missing/);
      expect(pane).not.toContain("configured provider credential is unavailable");
      await session.sendKeys("Escape");

      await session.waitForComposer(TIMEOUT_MS);
      await session.sendText("hello without a gateway key");
      await session.waitForReplyAndTurnEnd("CONNECTION_REPLY", TIMEOUT_MS);
      expect(f.requests.at(-1)?.body.model).toBe("local-model");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider to a connection whose bearer variable is unset shows the unavailable notice and changes neither the provider nor settings.json", async () => {
    const f = connectionsFixture(() => completion("local-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const before = JSON.parse(readFileSync(f.settingsPath, "utf8"));

      session = await TmuxSession.create({
        cwd: f.workspace,
        env: { ...f.env, FX_TEST_PROVIDER_TOKEN: undefined },
        width: 120,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider ");
      await waitForPane(session, (text) => text.includes("remote") && text.includes("settings"), 10_000);
      for (let i = 0; i < 5; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Configured provider authentication is unavailable.", TIMEOUT_MS);

      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("local");
      expect(saved.models).toEqual(before.models);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider to a mod connection whose bearer variable is unset names its mod in the notice and changes neither the provider nor settings.json", async () => {
    const f = fixture(() => completion(MODEL, "unused"));
    let session: TmuxSession | null = null;
    try {
      const manifest = glmManifest(f.settings.providers.local.base_url, null);
      (manifest.providers as Record<string, Record<string, unknown>>).glm.auth = { type: "bearer", env: "GLM_TOKEN" };
      const folder = makeModFolder(f, "glm", manifest);
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      const before = readFileSync(f.settingsPath, "utf8");

      session = await TmuxSession.create({
        cwd: f.workspace,
        env: { ...f.env, GLM_TOKEN: undefined },
        width: 200,
        height: 40,
      });
      await session.waitForComposer(TIMEOUT_MS);
      await session.sendLiteral("/provider glm");
      await waitForPane(session, (text) => text.includes("/provider glm"), 10_000);
      await session.sendKeys("Enter");
      await session.waitForText("Configured provider authentication is unavailable. Check the connection's auth in mod glm. Still using local.", TIMEOUT_MS);

      expect(readFileSync(f.settingsPath, "utf8")).toBe(before);
      expect(f.requests).toHaveLength(0);
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider to a connection whose base_url changed on disk after startup names the change and keeps the provider", async () => {
    const f = fixture(() => completion("local-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      delete (f.settings.providers as Record<string, unknown>).remote;
      delete (f.settings.models as Record<string, unknown>).remote;
      f.settings.provider = "gateway";
      f.save();

      session = await openTui(f);
      await session.waitForComposer(TIMEOUT_MS);
      f.settings.providers.local.base_url = `${f.settings.providers.local.base_url}/moved`;
      f.save();

      await session.sendLiteral("/provider ");
      const list = await waitForPane(session, (text) => text.includes("local") && text.includes("settings"), 10_000);
      // Count the rows above the connection, so a hidden or added built-in
      // provider moves no key.
      const rows = list.split("\n").map((line) => line.trim()).filter((line) => /^[a-z][\w-]*(\s+·.*)?$/.test(line));
      const localRow = rows.findIndex((line) => /^local\s+·\s+settings/.test(line));
      expect(localRow).toBeGreaterThan(0);
      for (let i = 0; i < localRow; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      const pane = await session.waitForText("custom connection changed", TIMEOUT_MS);
      expect(pane).toContain("after fx started");
      expect(pane).not.toContain("session was saved");
      expect(pane).not.toContain("temporarily unavailable");
      expect(pane).toContain("Still using Vercel AI Gateway.");
      expect(pane).toContain("changed in ~/.fx/settings.json or its mod");
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).provider).toBe("gateway");
    } finally {
      if (session) await session.kill();
      f.close();
    }
  }, 60000);

  test.skipIf(!tmuxAvailable())("/provider refuses a configured switch while a built-in provider preparation is pending, and changes nothing", async () => {
    let catalogArrived!: () => void;
    const catalogRequested = new Promise<void>((resolve) => { catalogArrived = resolve; });
    let releaseCatalog!: () => void;
    const catalogReleased = new Promise<void>((resolve) => { releaseCatalog = resolve; });
    // The gateway switch's preparation asks for the catalog; the fake holds that
    // answer until the test releases it, so the preparation stays pending.
    const gateway = startFakeGateway([], {
      models: async () => {
        catalogArrived();
        await catalogReleased;
        return [{ id: "openai/gpt-5-mini", type: "language" }];
      },
    });
    const f = connectionsFixture(() => completion("local-model", "unused"));
    let session: TmuxSession | null = null;
    try {
      const env = {
        ...f.env,
        AI_GATEWAY_API_KEY: "gateway-test-key",
        FX_GATEWAY_BASE_URL: gateway.baseUrl,
        FX_GATEWAY_CHAT_URL: gateway.chatUrl,
        FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      };
      session = await TmuxSession.create({ cwd: f.workspace, env, width: 120, height: 40 });
      await session.waitForComposer(TIMEOUT_MS);

      await session.sendLiteral("/provider vercel ");
      await waitForPane(session, (text) => text.includes("api-key"), 10_000);
      await session.sendLiteral("api-key ");
      await waitForPane(session, (text) => text.includes("env"), 10_000);
      await session.sendLiteral("env");
      await session.sendKeys("Enter");
      await catalogRequested;

      await session.sendLiteral("/provider ");
      await waitForPane(session, (text) => text.includes("remote") && text.includes("settings"), 10_000);
      for (let i = 0; i < 5; i += 1) await session.sendKeys("Down");
      await session.sendKeys("Enter");
      await session.waitForText("Provider preparation is still in progress. ctrl+c cancels.", TIMEOUT_MS);

      expect(await session.capturePane()).not.toContain("Switched to remote with remote-model.");
      const saved = JSON.parse(readFileSync(f.settingsPath, "utf8"));
      expect(saved.provider).toBe("local");
    } finally {
      releaseCatalog();
      if (session) await session.kill();
      gateway.stop();
      f.close();
    }
  }, 90000);
});

/** The pids whose parent is `pid`. */
function childPids(pid: number): number[] {
  // pgrep exits 1 for no child; any other failure throws.
  const out = answeredToolRun(spawnSync("pgrep", ["-P", String(pid)], { encoding: "utf8", timeout: 10_000 }), `pgrep -P ${pid}`).stdout ?? "";
  return out.split("\n").map(line => Number(line.trim())).filter(value => Number.isInteger(value) && value > 0);
}

async function waitForCondition(check: () => boolean, timeoutMs: number): Promise<boolean> {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (check()) return true;
    await Bun.sleep(25);
  }
  return check();
}

/** Every entry under `dir` without following links: kind, size, time, and link target. */
function treeSnapshot(dir: string): string[] {
  const out: string[] = [];
  const walk = (path: string) => {
    for (const name of readdirSync(path).sort()) {
      const full = join(path, name);
      const st = lstatSync(full);
      const link = st.isSymbolicLink() ? readlinkSync(full) : "";
      out.push(`${full} ${st.isDirectory() ? "dir" : st.isSymbolicLink() ? "link" : "file"} ${st.size} ${st.mtimeMs} ${link}`);
      if (st.isDirectory()) walk(full);
    }
  };
  walk(dir);
  return out;
}

/** `text` with `word` as a whole word replaced, so two runs that differ only in the word compare equal. */
function withWord(text: string, word: string): string {
  return text.replace(new RegExp(`\\b${word}\\b`, "g"), "WORD");
}

describe("with experimental.mods off", () => {
  test("fx mod and fx mods act like any unknown word, and help and completion leave them out", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const help = (args: string[]) => runFx(args, { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      expect((await help(["--help"])).stdout).toContain("mod|mods");

      setModsExperiment(f, false);
      const cases: Array<[string[], string[]]> = [
        [["mod", "list"], ["zzz", "list"]],
        [["mods", "ls", "--json"], ["zzzz", "ls", "--json"]],
        [["mod"], ["zzz"]],
        [["mods", "add", "--yes", "./pack"], ["zzzz", "add", "--yes", "./pack"]],
      ];
      for (const [hidden, unknown] of cases) {
        const got = await help(hidden);
        const want = await help(unknown);
        expect(got.code, got.stderr).toBe(want.code);
        expect(withWord(got.stdout, hidden[0])).toBe(withWord(want.stdout, unknown[0]));
        expect(withWord(got.stderr, hidden[0])).toBe(withWord(want.stderr, unknown[0]));
      }

      for (const args of [["--help"], ["help"]]) {
        const shown = await help(args);
        expect(shown.code, shown.stderr).toBe(0);
        expect(shown.stdout).toContain("mcp <command>");
        expect(shown.stdout).not.toMatch(/\bmods?\b/);
      }
      for (const shell of ["bash", "zsh", "fish"]) {
        const script = await help(["completion", shell]);
        expect(script.code, script.stderr).toBe(0);
        expect(script.stdout).toContain("mcp");
        expect(script.stdout).not.toMatch(/\bmods?\b/);
      }
      const keys = await help(["config", "schema"]);
      expect(keys.code, keys.stderr).toBe(0);
      expect(keys.stdout).not.toContain('"mods"');
      expect(keys.stdout).not.toContain('"google"');
    } finally { f.close(); }
  }, 90000);

  test("installed mods load nothing and stay untouched, and turning the setting back on restores them", async () => {
    const f = fixture(body => completion(body.model, "mod reply"));
    try {
      const pack = makeModFolder(
        f,
        "glm",
        { ...glmManifest(f.settings.providers.local.base_url, null), mcp: { modsrv: { command: [process.execPath, "bin/server.mjs"] } } },
        {
          "skills/pack-review/SKILL.md": skillMd("pack-review", "Review helper from the pack"),
          "themes/pack-accent.json": themeFile("#FF0000"),
          "bin/server.mjs": "process.exit(0);\n",
          ...profileFiles("helper", "PACK_HELPER_MARKER"),
        },
      );
      const twin = makeModFolder(f, "twin", { name: "twin", version: "1.0.0", description: "Twin" }, profileFiles("helper", "TWIN_HELPER_MARKER"));
      expect((await fxMod(f, ["add", "--yes", pack])).code).toBe(0);
      expect((await fxMod(f, ["add", "--yes", twin])).code).toBe(0);
      const run = (args: string[]) => runFx(args, { cwd: f.workspace, env: f.env, timeoutMs: 30000 });
      const localAsk = () => fxAsk(f, ["--provider", "local", "--model", "local-model", "hello"]);

      // With the setting on, each kind of mod content shows.
      expect((await askGlm(f, "while on")).code).toBe(0);
      let before = f.requests.length;
      expect((await localAsk()).code).toBe(0);
      expect(sentSince(f, before)).toContain("pack-review");
      expect((await run(["mcp", "list"])).stdout).toContain("modsrv");
      const modConnections = async () => (JSON.parse((await run(["models", "ls", "--json"])).stdout).connections ?? []).filter((c: any) => c.source === "mod");
      expect((await modConnections()).map((c: any) => c.mod)).toEqual(["glm"]);
      expect((await doctorJson(f, ["config"])).stdout).toContain("is defined by multiple mods");
      const themed = await run(["config", "set", "theme", "pack-accent"]);
      expect(themed.code, themed.stderr).toBe(0);
      expect((await run(["config", "unset", "theme"])).code).toBe(0);

      setModsExperiment(f, false);
      const store = treeSnapshot(modsDir(f));

      before = f.requests.length;
      const glm = await askGlm(f, "while off");
      expect(glm.code).not.toBe(0);
      expect(JSON.parse(glm.stdout).error).toBe("UnknownConfiguredProvider");
      expect(f.requests.length).toBe(before);

      expect((await localAsk()).code).toBe(0);
      const sent = sentSince(f, before);
      expect(sent).not.toContain("pack-review");
      expect(sent).not.toContain("PACK_HELPER_MARKER");

      const servers = await run(["mcp", "list"]);
      expect(servers.stdout + servers.stderr).not.toContain("modsrv");
      expect(await modConnections()).toEqual([]);
      // Every area, so no part of the report names a mod's content.
      const doctor = await doctorJson(f, ["--all"]);
      expect(doctor.stdout).not.toContain("multiple mods");
      for (const name of ["glm", "twin", "helper", "modsrv", "pack-accent", "pack-review"]) expect(doctor.stdout).not.toContain(name);
      const theme = await run(["config", "set", "theme", "pack-accent"]);
      expect(theme.code).not.toBe(0);
      expect(theme.stderr).toContain("invalid value for theme: pack-accent");

      expect(treeSnapshot(modsDir(f))).toEqual(store);
      expect(isModLink(f, "glm")).toBe(true);
      expect(isModLink(f, "twin")).toBe(true);

      setModsExperiment(f, true);
      expect((await askGlm(f, "on again")).code).toBe(0);
      expect((await listJson(f)).count).toBe(2);
    } finally { f.close(); }
  }, 120000);

  test("a project .fx.json can't turn mods on", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      const folder = makeModFolder(f, "glm", glmManifest(f.settings.providers.local.base_url, null));
      expect((await fxMod(f, ["add", "--yes", folder])).code).toBe(0);
      setModsExperiment(f, false);
      writeFileSync(join(f.workspace, ".fx.json"), JSON.stringify({ experimental: { mods: true } }));
      const before = f.requests.length;
      const listed = await fxMod(f, ["list"]);
      expect(listed.code).not.toBe(0);
      expect(listed.stderr).toContain('put the prompt in quotes: fx "mod list"');
      const glm = await askGlm(f, "project tries");
      expect(glm.code).not.toBe(0);
      expect(f.requests.length).toBe(before);
    } finally { f.close(); }
  }, 60000);

  test("fx config set and unset turn mods on and off without listing the key", async () => {
    const f = fixture(() => completion("glm-model", "unused"));
    try {
      setModsExperiment(f, false);
      const run = (args: string[]) => runFx(args, { cwd: f.workspace, env: f.env, timeoutMs: 20000 });
      const set = await run(["config", "set", "experimental.mods", "true"]);
      expect(set.code, set.stderr).toBe(0);
      expect(JSON.parse(readFileSync(f.settingsPath, "utf8")).experimental).toEqual({ mods: true });
      expect((await fxMod(f, ["list", "--json"])).code).toBe(0);
      expect((await run(["--help"])).stdout).toContain("mod|mods");

      const unset = await run(["config", "unset", "experimental.mods"]);
      expect(unset.code, unset.stderr).toBe(0);
      expect((await fxMod(f, ["list"])).code).not.toBe(0);

      const hint = await run(["config", "set", "experimental", "true"]);
      expect(hint.stderr).not.toContain("mods");
      for (const shell of ["bash", "zsh", "fish"]) {
        expect((await run(["completion", shell])).stdout).not.toContain("experimental.mods");
      }
      const oneRun = await run(["ask", "--config", "experimental.mods=true", "hi"]);
      expect(oneRun.code).toBe(2);
      expect(oneRun.stderr).toContain("never for one run");
    } finally { f.close(); }
  }, 60000);
});
