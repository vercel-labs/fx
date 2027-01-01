import { describe, expect, test } from "bun:test";
import { existsSync, mkdtempSync, readdirSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import type { RecordedRequest } from "./prompt-cache-ab";
import {
  MARKERS,
  TASKS,
  candidateFailures,
  loadToolboxAbConfigFromEnv,
  mainAgentRequests,
  missingEvidence,
  runTask,
  runToolboxAbComparison,
  sideTotals,
  summarizeConversation,
  taskEnvs,
  writeTaskFixture,
  type ConversationSummary,
} from "./toolbox-ab";
import { buildTmuxLaunchCommand } from "../e2e/tmux-helpers";

const tools = (...names: string[]) => names.map((name) => ({ name, description: `${name} tool` }));
let seq = 0;
const request = (toolNames: string[], usage: RecordedRequest["usage"]): RecordedRequest => ({
  seq: ++seq,
  path: "/v4/ai/language-model",
  body: { prompt: [{ role: "user", content: "x" }], tools: tools(...toolNames) },
  usage,
});
const usage = (noCache: number, cacheRead: number, cacheWrite = 0) => ({ total: noCache + cacheRead + cacheWrite, noCache, cacheRead, cacheWrite });

describe("toolbox A/B helpers", () => {
  test("the main agent's requests are the ones that send tools, but the reviewer's, wherever read_file is placed", () => {
    const main = request(["read_file", "toolbox"], usage(10, 0));
    // A tool placement can move read_file behind toolbox.
    const placed = request(["shell", "toolbox"], usage(10, 0));
    // The safety reviewer offers one of its two tools per request, never both.
    const deciding = request(["permission_decision"], usage(5, 0));
    const reading = request(["read_prior_result"], usage(5, 0));
    const title = { seq: ++seq, path: "/v4/ai/language-model", body: { prompt: [], tools: [] }, usage: null };
    const untooled = { seq: ++seq, path: "/v4/ai/language-model", body: { prompt: [] }, usage: null };
    // The proxy records a GET, such as the model catalog, with no body.
    const catalog = { seq: ++seq, path: "/v1/models", body: null, usage: null };
    expect(mainAgentRequests([main, placed, deciding, reading, title, untooled, catalog])).toEqual([main, placed]);
  });

  test("a recorded body whose tools are not a list of tool objects is skipped or kept, never a crash", () => {
    const notList = { seq: ++seq, path: "/v4/ai/language-model", body: { prompt: [], tools: "shell" }, usage: null };
    const nullTool = { seq: ++seq, path: "/v4/ai/language-model", body: { prompt: [], tools: [null, { name: "shell" }] }, usage: null };
    expect(mainAgentRequests([notList, nullTool])).toEqual([nullTool]);
  });

  test("a conversation is no evidence without a main-agent request or its usage, and the candidate's also fails on a wrong answer, an unclean exit, or a changed tool list", () => {
    const right = `It returned ${MARKERS.mcp}.`;
    const summarize = (requests: RecordedRequest[], answer = right, exitedCleanly = true) =>
      summarizeConversation(requests, { task: "mcp", side: "candidate", model: "m", answer, exitedCleanly });
    const good = summarize([request(["toolbox"], usage(10, 0)), request(["toolbox"], usage(2, 8))]);
    expect(missingEvidence(good)).toEqual([]);
    expect(candidateFailures(good)).toEqual([]);

    // Only the reviewer's request: the task never reached the main agent.
    const none = summarize([request(["permission_decision"], usage(5, 0))]);
    expect(missingEvidence(none)).toEqual(["no main-agent request reached the proxy"]);
    expect(candidateFailures(none)).toEqual(["no main-agent request reached the proxy"]);

    const noUsage = summarize([request(["toolbox"], null), request(["toolbox"], usage(2, 8))]);
    expect(missingEvidence(noUsage)).toEqual(["1 main-agent request reported no usage"]);
    const noUsageTwice = summarize([request(["toolbox"], null), request(["toolbox"], null)]);
    expect(missingEvidence(noUsageTwice)).toEqual(["2 main-agent requests reported no usage"]);
    // The reviewer's read round is not a main-agent request, so its tools are no second tool list.
    const reviewed = summarize([request(["toolbox"], usage(10, 0)), request(["read_prior_result"], usage(5, 0)), request(["toolbox"], usage(2, 8))]);
    expect(candidateFailures(reviewed)).toEqual([]);
    const totalOnly = summarize([request(["toolbox"], usage(10, 0)), request(["toolbox"], { total: 10, noCache: null, cacheRead: null, cacheWrite: null })]);
    expect(missingEvidence(totalOnly)).toEqual(["a later main-agent request did not report its input or cache reads"]);

    expect(candidateFailures(summarize([request(["toolbox"], usage(10, 0))], "PINEAPPLE"))).toEqual(["the answer is wrong"]);
    expect(candidateFailures(summarize([request(["toolbox"], usage(10, 0))], right, false))).toEqual(["fx did not exit cleanly"]);
    const changed = summarize([request(["toolbox"], usage(10, 0)), request(["toolbox", "mcp_fixture_echo"], usage(2, 8))]);
    expect(missingEvidence(changed)).toEqual([]);
    expect(candidateFailures(changed)).toEqual(["the main agent sent 2 tool lists"]);
  });

  test("a conversation counts its tool lists and the later requests' cached input", () => {
    const requests = [
      request(["read_file", "mcp_select_tool"], usage(1000, 0, 500)),
      request(["read_file", "mcp_select_tool", "mcp_fixture_echo"], usage(300, 1200)),
      request(["read_file", "mcp_select_tool", "mcp_fixture_echo"], usage(100, 1500, 50)),
    ];
    const summary = summarizeConversation(requests, { task: "mcp", side: "baseline", model: "m", answer: `It returned ${MARKERS.mcp}.`, exitedCleanly: true });
    expect(summary.requests).toBe(3);
    expect(summary.toolLists).toBe(2);
    expect(summary.toolBytes).toBe(JSON.stringify(tools("read_file", "mcp_select_tool")).length);
    expect(summary.laterInput).toBe(300 + 1200 + 100 + 1500 + 50);
    expect(summary.laterCacheRead).toBe(2700);
    expect(summary.answerRight).toBe(true);
    expect(summary.usageMissing).toBe(0);
  });

  test("a later request that did not report its input leaves the later totals unknown", () => {
    const info = { task: "mcp", side: "baseline", model: "m", answer: MARKERS.mcp, exitedCleanly: true } as const;
    const first = request(["read_file"], usage(1000, 0, 500));
    const noUsage = summarizeConversation([first, request(["read_file"], null)], info);
    expect(noUsage).toMatchObject({ laterInput: null, laterCacheRead: null, usageMissing: 1 });
    const totalOnly = { total: 900, noCache: null, cacheRead: null, cacheWrite: null };
    expect(summarizeConversation([first, request(["read_file"], totalOnly)], info)).toMatchObject({ laterInput: 900, laterCacheRead: null, usageMissing: 0 });
    const totals = sideTotals([noUsage, summarizeConversation([first, request(["read_file"], usage(10, 90))], info)], "baseline");
    expect(totals).toMatchObject({ laterInput: null, laterCacheRead: null, laterUncached: null });
  });

  test("each task is right only with its marker", () => {
    const check = (name: string, answer: string) => TASKS.find((t) => t.name === name)!.check(answer);
    expect(check("skill", MARKERS.skill)).toBe(true);
    expect(check("file", "docs/plan.md")).toBe(false);
    expect(check("many", MARKERS.many)).toBe(false);
    expect(check("many", `tool_42 returned ${MARKERS.many}`)).toBe(true);
    expect(check("added", `SEVEN ... ${MARKERS.mcp}`)).toBe(true);
    expect(check("added", "SEVEN")).toBe(false);
  });

  test("a side's totals add its conversations and give the fx ask tasks' tool bytes", () => {
    const row = (task: ConversationSummary["task"], side: string, toolLists: number, toolBytes: number, requests: number): ConversationSummary => ({
      task, side, model: "m", answerRight: true, exitedCleanly: true, requests, toolLists, toolBytes, laterInput: 100, laterCacheRead: 60, usageMissing: 0,
    });
    const summaries = [
      row("skill", "candidate", 1, 700, 2),
      row("many", "candidate", 1, 650, 4),
      row("added", "candidate", 1, 990, 3),
      row("mcp", "baseline", 2, 900, 3),
    ];
    expect(sideTotals(summaries, "candidate")).toEqual({
      side: "candidate",
      conversations: 3,
      answersRight: 3,
      toolsChanged: 0,
      laterInput: 300,
      laterCacheRead: 180,
      laterUncached: 120,
      requests: 9,
      manyRequests: 4,
      toolBytes: { min: 650, max: 700 },
    });
    expect(sideTotals(summaries, "baseline").toolsChanged).toBe(1);
  });

  test("the fixture has the skill, both markdown files, and the MCP servers it asks for", () => {
    const root = mkdtempSync(join(tmpdir(), "fx-toolbox-ab-test-"));
    try {
      const { home, workspace } = writeTaskFixture(root, { mcp: true, manyUrl: "http://127.0.0.1:1/s/0/mcp" });
      expect(readFileSync(join(home, ".fx", "skills", "live-review", "SKILL.md"), "utf8")).toContain(MARKERS.skill);
      expect(readFileSync(join(workspace, "docs", "plan.md"), "utf8")).toContain(MARKERS.file);
      const servers = JSON.parse(readFileSync(join(home, ".fx", "mcp.json"), "utf8")).mcp;
      expect(Object.keys(servers)).toEqual(["fixture", "s0000"]);
      expect(servers.fixture.environment.FX_MCP_RESULT_TEXT).toBe(MARKERS.mcp);
      const bare = writeTaskFixture(join(root, "bare"), { mcp: false });
      expect(existsSync(join(bare.home, ".fx", "mcp.json"))).toBe(false);
    } finally {
      rmSync(root, { recursive: true, force: true });
    }
  });

  test("the config names two absolute binaries, the models, and known tasks", () => {
    expect(() => loadToolboxAbConfigFromEnv({})).toThrow("FX_TOOLBOX_AB_MODELS");
    expect(() => loadToolboxAbConfigFromEnv({ FX_TOOLBOX_AB_MODELS: "a/b", FX_TOOLBOX_AB_BASELINE_BIN: "fx" })).toThrow("absolute");
    expect(() =>
      loadToolboxAbConfigFromEnv({
        FX_TOOLBOX_AB_MODELS: "a/b",
        FX_TOOLBOX_AB_TASKS: "nope",
        FX_TOOLBOX_AB_BASELINE_BIN: process.execPath,
        FX_TOOLBOX_AB_CANDIDATE_BIN: process.execPath,
      }),
    ).toThrow("unknown task nope");
    const config = loadToolboxAbConfigFromEnv({
      FX_TOOLBOX_AB_MODELS: "a/b, c/d",
      FX_TOOLBOX_AB_TASKS: "skill,many",
      FX_TOOLBOX_AB_BASELINE_BIN: process.execPath,
      FX_TOOLBOX_AB_CANDIDATE_BIN: process.execPath,
      FX_TOOLBOX_AB_OUTPUT_DIR: "/tmp/out",
    });
    expect(config.models).toEqual(["a/b", "c/d"]);
    expect(config.tasks.map((t) => t.name)).toEqual(["skill", "many"]);
    expect(config.timeoutMs).toBe(400000);
  });

  test("a credential that the task sets itself wins over the shell's, for the TUI task as for fx ask", () => {
    const shell = { PATH: "/usr/bin", AI_GATEWAY_API_KEY: "shell-key", VERCEL_OIDC_TOKEN: "shell-oidc", FX_TEST_RUNNER_CANARY: "1" };
    const env = taskEnvs({ HOME: "/tmp/example", AI_GATEWAY_API_KEY: "own-key" }, shell);
    expect(env.tui.AI_GATEWAY_API_KEY).toBe("own-key");
    expect(env.ask.AI_GATEWAY_API_KEY).toBe("own-key");
    // A credential the task does not set still comes from the shell.
    expect(env.tui.VERCEL_OIDC_TOKEN).toBe("shell-oidc");
    expect(env.ask.VERCEL_OIDC_TOKEN).toBe("shell-oidc");
    expect(env.tui.FX_PERMISSION_MODE).toBe("auto");
  });

  test("the TUI task's launch script holds only the task's own names, and fx ask's env is fxChildEnv's", () => {
    const shell = {
      PATH: "/usr/bin",
      OTHER_SHELL_SECRET: "leak-sentinel-value",
      AI_GATEWAY_API_KEY: "shell-gateway-key",
      FX_TEST_RUNNER_CANARY: "1",
    };
    const own = { HOME: "/tmp/example", NO_COLOR: "1", FX_MODEL: "fake/model" };
    const env = taskEnvs(own, shell);
    const built = buildTmuxLaunchCommand({
      cmd: "/bin/true",
      cwd: "/tmp/example",
      env: env.tui,
      exitStatusPath: "/tmp/example.exit",
      launchScriptPath: "/tmp/example.launch.sh",
      inheritedEnv: shell,
    });
    // The launch script stays in the temp folder if the test process dies.
    expect(built.launchScript).not.toContain("OTHER_SHELL_SECRET");
    expect(built.launchScript).not.toContain("leak-sentinel-value");
    expect(built.launchScript).not.toContain("PATH=/usr/bin");
    expect(built.launchScript).toContain("FX_PERMISSION_MODE=auto");
    expect(built.launchScript).toContain("FX_MODEL=fake/model");
    // A live model needs the shell's key, which goes to tmux, never to the script.
    expect(built.launchScript).not.toContain("shell-gateway-key");
    expect(built.sessionEnvArgs).toEqual(["-e", "AI_GATEWAY_API_KEY=shell-gateway-key"]);
    // fx ask starts through node's spawn, so it gets the whole environment.
    expect(env.ask).toMatchObject({
      PATH: "/usr/bin",
      OTHER_SHELL_SECRET: "leak-sentinel-value",
      AI_GATEWAY_API_KEY: "shell-gateway-key",
      HOME: "/tmp/example",
      FX_MODEL: "fake/model",
    });
    expect(env.ask.FX_PERMISSION_MODE).toBeUndefined();
  });

  test("runTask removes its /tmp root and stops any started proxy when setup throws", async () => {
    const prefix = "fx-toolbox-ab-many-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const manyTask = TASKS.find((t) => t.name === "many")!;

    await expect(
      runTask(manyTask, {
        binary: "/nonexistent",
        side: "test",
        model: "fake/model",
        timeoutMs: 1_000,
        get manyUrl(): string {
          throw new Error("forced-toolbox-setup-throw");
        },
      }),
    ).rejects.toThrow("forced-toolbox-setup-throw");

    await expect(
      runTask(manyTask, {
        binary: "/nonexistent",
        side: "test",
        manyUrl: "http://127.0.0.1:1/s/0/mcp",
        timeoutMs: 1_000,
        get model(): string {
          throw new Error("forced-toolbox-post-proxy-throw");
        },
      }),
    ).rejects.toThrow("forced-toolbox-post-proxy-throw");

    const leaked = readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name));
    expect(leaked).toEqual([]);
  });

  test("runTask removes its /tmp root and preserves original error when proxy.stop throws", async () => {
    const prefix = "fx-toolbox-ab-many-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const manyTask = TASKS.find((t) => t.name === "many")!;
    const origServe = Bun.serve;
    let stopCalls = 0;
    (Bun as unknown as { serve: typeof Bun.serve }).serve = ((...args: Parameters<typeof Bun.serve>) => {
      const server = origServe(...args);
      return new Proxy(server, {
        get(target, prop) {
          if (prop === "stop") {
            return (...stopArgs: Parameters<typeof server.stop>) => {
              stopCalls += 1;
              target.stop(...stopArgs);
              throw new Error(`forced-toolbox-proxy-stop-${stopCalls}`);
            };
          }
          const value = Reflect.get(target, prop, target);
          return typeof value === "function" ? value.bind(target) : value;
        },
      });
    }) as typeof Bun.serve;

    try {
      await expect(
        runTask(manyTask, {
          binary: "/nonexistent",
          side: "test",
          manyUrl: "http://127.0.0.1:1/s/0/mcp",
          timeoutMs: 1_000,
          get model(): string {
            throw new Error("orig-toolbox-err");
          },
        }),
      ).rejects.toThrow("orig-toolbox-err");
    } finally {
      (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
    }

    expect(stopCalls).toBe(1);
    expect(readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name))).toEqual([]);
  });
});

// Live: FX_TOOLBOX_AB_BASELINE_BIN and FX_TOOLBOX_AB_CANDIDATE_BIN name two fx
// builds, FX_TOOLBOX_AB_MODELS a comma-separated list of models. The added
// task needs tmux. Billed calls.
const live =
  !!process.env.FX_TOOLBOX_AB_BASELINE_BIN && !!process.env.FX_TOOLBOX_AB_CANDIDATE_BIN && !!process.env.FX_TOOLBOX_AB_MODELS;

describe.skipIf(!live)("toolbox A/B (live models)", () => {
  test(
    "the candidate's conversations answer right and never change their tools, and both sides' conversations are evidence",
    async () => {
      const { summaries } = await runToolboxAbComparison();
      expect(summaries.length).toBeGreaterThan(0);
      const failures = summaries.flatMap((summary) =>
        (summary.side === "candidate" ? candidateFailures(summary) : missingEvidence(summary)).map(
          (why) => `${summary.model} ${summary.task} ${summary.side}: ${why}`,
        ),
      );
      expect(failures).toEqual([]);
    },
    24 * 60 * 60 * 1000,
  );
});
