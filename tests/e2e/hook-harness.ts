// The shared kit of the hooks tests: an isolated home and project, hook files in
// the format of the user README, scripts that record how they ran, and one
// `fx ask` turn against a fake model. Tests act and look only from the outside.
import { expect } from "bun:test";
import { execFileSync } from "node:child_process";
import { chmodSync, existsSync, mkdirSync, readFileSync, realpathSync, writeFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { brokenRules, parseSteps, type CheckOptions } from "../tla/drivers/hooks/steps";
import { cleanupIsolatedTestHome, createIsolatedTestHome, runFx } from "../evals/eval-helpers";
import { FAKE_GATEWAY_MODEL, startFakeGateway, type FakeGatewayOptions, type FakeGatewayResponse } from "./tmux-helpers";

export const HOOK_TIMEOUT = 60_000;

export type HookEntry = {
  id: string;
  command: string;
  args?: string[];
  tool?: string | string[];
  timeout?: number;
  if_broken?: "block" | "continue";
};
export type HookEvent = "PreToolUse" | "PostToolUse" | "UserPromptSubmit" | "Stop" | "SessionStart" | "Notification";
export type HookFile = { hooks: Partial<Record<HookEvent, HookEntry[]>> };

/// One start of a hook script: its times, its stdin, and its working folder.
export type HookRun = { id: string; start: number; end: number | null; stdin: string; cwd: string; pid: number };

export class HookWorld {
  readonly top = realpathSync(createIsolatedTestHome());
  readonly home = join(this.top, "home");
  readonly workspace = join(this.top, "workspace");
  readonly ownFile = join(this.home, ".fx", "hooks.json");
  readonly projectFile = join(this.workspace, ".fx", "hooks.json");
  readonly trustFile = join(this.home, ".fx", "hooks-trust.json");
  /// The model's tool call creates this file, so it exists only when the tool ran.
  readonly toolRan = join(this.workspace, "tool-ran");
  private readonly records = join(this.top, "records");
  private readonly traces: string[] = [];
  /// How the steps of this world are checked at the end. A test that stops fx
  /// while a hook runs sets `killed`. The end of a turn is checked only by the
  /// sequence tests, because other tests can close fx in the middle of a turn.
  readonly traceCheck: CheckOptions = { cutTrace: true };

  constructor(settings: Record<string, unknown> = { experimental: { hooks: true } }) {
    mkdirSync(join(this.home, ".fx"), { recursive: true, mode: 0o700 });
    mkdirSync(join(this.workspace, ".fx"), { recursive: true });
    mkdirSync(this.records, { recursive: true });
    writeFileSync(join(this.home, ".fx", "settings.json"), JSON.stringify(settings));
  }

  /// The trace of the newest fx process. Each process gets its own, because its runs count from 1.
  get trace(): string {
    return this.traces.at(-1) ?? join(this.top, "trace-1.log");
  }

  /// Checks the steps of every hook run in this world, stops hook processes that
  /// are left, and removes the folder. Fails the test when a step is wrong.
  cleanup(): void {
    const problems = this.stepProblems();
    this.stopLeftHooks();
    cleanupIsolatedTestHome(this.top);
    expect(problems, "the steps of the hook runs are not the designed steps (docs: hooks sequences)").toEqual([]);
  }

  private stepProblems(): string[] {
    const written = this.traces.filter((path) => existsSync(path));
    const all = written.map((path) => parseSteps(readFileSync(path, "utf8")));
    const hooksRan = existsSync(this.records) && Array.from(new Bun.Glob("*.start").scanSync(this.records)).length > 0;
    if (hooksRan && written.length > 0 && all.every((steps) => steps.length === 0)) return ["a hook ran, but no trace has a hook_step line"];
    return all.flatMap((steps, index) => brokenRules(steps, this.traceCheck).map((problem) => `fx ${index + 1}: ${problem}`));
  }

  private stopLeftHooks(): void {
    if (!existsSync(this.records)) return;
    for (const name of new Bun.Glob("*.start").scanSync(this.records)) {
      const pid = Number(name.split(".").at(-2));
      if (existsSync(join(this.records, `${name.slice(0, -".start".length)}.end`)) || !(pid > 1)) continue;
      try {
        const command = execFileSync("ps", ["-o", "command=", "-p", String(pid)], { encoding: "utf8", timeout: 5_000 });
        if (command.includes(this.top)) process.kill(pid, "SIGKILL");
      } catch {
        // The process is gone.
      }
    }
  }

  /// Writes an executable hook script that records its start, stdin, folder, and end, and runs `body` between
  /// them. `body` can read the input from the file "$INPUT". Returns the script's path.
  script(id: string, body = "", folder = join(this.home, ".fx")): string {
    const path = join(folder, `${id}.sh`);
    const base = join(this.records, id);
    mkdirSync(dirname(path), { recursive: true });
    const now = `perl -MTime::HiRes=time -e 'printf "%.0f", time * 1000'`;
    writeFileSync(path, [
      "#!/bin/sh",
      `RUN='${base}'.$$`,
      `${now} > "$RUN.start"`,
      `INPUT="$RUN.stdin"`,
      `cat > "$INPUT"`,
      `pwd > "$RUN.cwd"`,
      `finish() { code=$?; ${now} > "$RUN.end"; exit $code; }`,
      "trap finish EXIT",
      body,
      "",
    ].join("\n"));
    chmodSync(path, 0o755);
    return path;
  }

  /// A script that prints one JSON answer.
  answers(id: string, answer: object, folder?: string): string {
    const file = join(this.records, `${id}.answer`);
    writeFileSync(file, JSON.stringify(answer));
    return this.script(id, `cat '${file}'`, folder);
  }

  runsOf(id: string): HookRun[] {
    const found = Array.from(new Bun.Glob(`${id}.*.start`).scanSync(this.records));
    const read = (path: string) => (existsSync(path) ? readFileSync(path, "utf8") : "");
    return found.map((name) => {
      const base = join(this.records, name.slice(0, -".start".length));
      const end = read(`${base}.end`);
      return {
        id, start: Number(read(`${base}.start`)), end: end ? Number(end) : null, stdin: read(`${base}.stdin`),
        cwd: read(`${base}.cwd`).trimEnd(), pid: Number(name.split(".").at(-2)),
      };
    }).sort((a, b) => a.start - b.start);
  }

  writeOwn(file: HookFile | string): void {
    writeFileSync(this.ownFile, typeof file === "string" ? file : JSON.stringify(file, null, 2));
  }

  writeProject(file: HookFile | string): void {
    writeFileSync(this.projectFile, typeof file === "string" ? file : JSON.stringify(file, null, 2));
  }

  /// Runs `fx` as a person in the project folder.
  fx(args: string[], env: Record<string, string | undefined> = {}, stdin?: string) {
    return runFx(args, {
      cwd: this.workspace,
      env: { HOME: this.home, AI_AGENT: undefined, FX_AUTO_UPGRADE: "0", FX_SOUND: "0", ...env },
      stdin,
      timeoutMs: HOOK_TIMEOUT,
    });
  }

  /// Trusts every hook that is in the files now, as a person does.
  async trust(): Promise<void> {
    const result = await this.fx(["hook", "trust"]);
    expect(result.code, `fx hook trust failed: ${result.stderr}`).toBe(0);
  }

  /// The environment of one fx process against this fake model, with its own trace.
  gatewayEnv(gateway: ReturnType<typeof startFakeGateway>): Record<string, string | undefined> {
    this.traces.push(join(this.top, `trace-${this.traces.length + 1}.log`));
    return {
      HOME: this.home,
      AI_GATEWAY_API_KEY: "fake-hooks-key",
      VERCEL_OIDC_TOKEN: undefined,
      AI_AGENT: undefined,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_MODELS_URL: `${gateway.baseUrl}/coding-agent/v1/models`,
      FX_TEST_GATEWAY_CREDITS_URL: undefined,
      FX_MODEL: FAKE_GATEWAY_MODEL,
      FX_AUTO_UPGRADE: "0",
      FX_SOUND: "0",
      FX_TRACE_LOG: this.trace,
    };
  }

  /// One `fx ask --json` turn. Full access by default, so only a hook can stop a tool.
  async ask(
    prompt: string,
    responses: FakeGatewayResponse[],
    options: { flags?: string[]; env?: Record<string, string | undefined>; gateway?: FakeGatewayOptions } = {},
  ): Promise<AskTurn> {
    const times: number[] = [];
    const stamped = responses.map((response) => (body: string) => {
      times.push(Date.now());
      return typeof response === "function" ? response(body) : response;
    });
    const gateway = startFakeGateway(stamped, options.gateway);
    const began = Date.now();
    try {
      const result = await runFx(["ask", "--json", ...(options.flags ?? ["--yolo"]), prompt], {
        cwd: this.workspace,
        env: { ...this.gatewayEnv(gateway), ...options.env },
        timeoutMs: HOOK_TIMEOUT,
      });
      const json = parseJson(result.stdout);
      return {
        code: result.code, stdout: result.stdout, stderr: result.stderr, json,
        messages: (json?.notices ?? []).map((notice) => notice.text),
        bodies: gateway.requests.map((request) => request.body), times, took: Date.now() - began,
        headers: gateway.requests.map((request) => JSON.stringify([...request.headers])),
      };
    } finally {
      gateway.stop();
    }
  }
}

export type AskTurn = {
  code: number | null;
  stdout: string;
  stderr: string;
  json: { error?: string; final_output?: string; session_id?: string; notices?: Array<{ topic: string; tone: string; text: string }>; tool_calls?: Array<{ name: string; status: string }> } | null;
  /// The text of each message that fx shows the person.
  messages: string[];
  bodies: string[];
  /// The headers of each request, as text.
  headers: string[];
  /// When the fake model got each request.
  times: number[];
  took: number;
};

function parseJson(stdout: string): AskTurn["json"] {
  try {
    return JSON.parse(stdout.trim());
  } catch {
    return null;
  }
}

/// Fails with a clear reason when fx never started a hook, so a missing feature does not look like another bug.
export function expectHookRan(world: HookWorld, id: string, times = 1): HookRun[] {
  const runs = world.runsOf(id);
  expect(runs.length, `fx started the hook "${id}" ${runs.length} times, not ${times}`).toBe(times);
  return runs;
}
