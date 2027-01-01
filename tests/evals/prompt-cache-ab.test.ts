import { describe, expect, test } from "bun:test";
import { mkdtempSync, readFileSync, rmSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import {
  SCENARIOS,
  agentPrompt,
  comparisonProblems,
  loadCacheAbConfigFromEnv,
  newTokensOf,
  parseStreamUsage,
  prefixBreaks,
  runCacheAbComparison,
  settingChanges,
  staleShellReuses,
  startRecordingProxy,
  summarize,
  toolChanges,
  writeFixtureRepo,
  type RunSummary,
  type ScenarioRun,
} from "./prompt-cache-ab";

const user = (text: string) => ({ role: "user", content: [{ type: "text", text }] });
const system = (text: string) => ({ role: "system", content: text });
const finish = (usage?: unknown) =>
  `data: ${JSON.stringify({ type: "finish", finishReason: { unified: "stop" }, ...(usage === undefined ? {} : { usage }) })}\n\n`;

describe("prompt cache A/B helpers", () => {
  test("a request that repeats the previous one before adding to it is no break", () => {
    const first = [system("rules"), user("one")];
    const second = [...first, { role: "assistant", content: [{ type: "text", text: "ok" }] }, user("two")];
    expect(prefixBreaks([first, second])).toEqual([]);
  });

  test("a changed earlier message or a shorter request is a break", () => {
    const first = [system("rules, branch main"), user("one")];
    const changed = [system("rules, branch feature"), user("one"), user("two")];
    expect(prefixBreaks([first, changed])).toEqual([{ from: 0, to: 1, why: "message 0 (system) differs" }]);
    expect(prefixBreaks([first, [first[0]]])).toEqual([{ from: 0, to: 1, why: "shorter" }]);
  });

  test("a changed tool definition or request setting counts apart from the message prefix", () => {
    const readFile = { type: "function", name: "read_file", description: "Read a file." };
    const body = (settings: Record<string, unknown> = {}, tools: unknown[] = [readFile]) => ({
      prompt: [system("rules"), user("one")],
      tools,
      reasoning: "low",
      providerOptions: { gateway: { caching: "auto" } },
      ...settings,
    });
    expect(toolChanges([body(), body()])).toEqual([]);
    expect(settingChanges([body(), body()])).toEqual([]);

    const described = [body(), body({}, [{ ...readFile, description: "Read one file." }])];
    expect(prefixBreaks(described.map((b) => b.prompt))).toEqual([]);
    expect(toolChanges(described)).toEqual([{ from: 0, to: 1, why: "read_file differs" }]);
    expect(settingChanges(described)).toEqual([]);

    const monitor = { type: "function", name: "monitor", description: "Watch." };
    expect(toolChanges([body(), body({}, [readFile, monitor]), body({}, [monitor, readFile]), body({}, [monitor])])).toEqual([
      { from: 0, to: 1, why: "monitor added" },
      { from: 1, to: 2, why: "order differs" },
      { from: 2, to: 3, why: "read_file removed" },
    ]);

    const effort = [body(), body({ reasoning: "high" }), body({ reasoning: "high", maxOutputTokens: 64, providerOptions: {} })];
    expect(toolChanges(effort)).toEqual([]);
    expect(settingChanges(effort)).toEqual([
      { from: 0, to: 1, why: "reasoning differs" },
      { from: 1, to: 2, why: "providerOptions, maxOutputTokens differ" },
    ]);

    const scenario = SCENARIOS.find((s) => s.name === "control")!;
    const bodies = [body(), body({ reasoning: "high" }, [{ ...readFile, description: "Read one file." }])];
    const run: ScenarioRun = {
      scenario: "control",
      side: "candidate",
      model: "fake/model",
      turns: [{ prompt: "t1", exit: 0, output: "", requestsEnd: 2 }],
      requests: bodies.map((b, index) => ({ seq: index + 1, path: "/", body: b, usage: null })),
    };
    expect(summarize(run, scenario)).toMatchObject({ prefixBreaks: 0, toolChanges: 1, settingChanges: 1 });
  });

  test("only requests with tools and a prompt are agent requests", () => {
    expect(agentPrompt({ prompt: [user("x")], tools: [{ name: "read_file" }] })).toHaveLength(1);
    expect(agentPrompt({ prompt: [user("title this")], tools: [] })).toBeNull();
    // The safety reviewer's requests, which offer one of its two tools each.
    expect(agentPrompt({ prompt: [user("review this")], tools: [{ name: "permission_decision" }] })).toBeNull();
    expect(agentPrompt({ prompt: [user("review this")], tools: [{ name: "read_prior_result" }] })).toBeNull();
    expect(agentPrompt({ prompt: "x", tools: [{}] })).toBeNull();
    expect(agentPrompt(null)).toBeNull();
  });

  test("usage comes from the stream's finish part", () => {
    const stream =
      'data: {"type":"stream-start"}\n\n' +
      'data: {"type":"text-delta","delta":"finish"}\n\n' +
      'data: {"type":"finish","usage":{"inputTokens":{"total":120,"noCache":20,"cacheRead":90,"cacheWrite":10}}}\n\n';
    expect(parseStreamUsage(stream)).toEqual({ total: 120, noCache: 20, cacheRead: 90, cacheWrite: 10 });
    const partial = parseStreamUsage('data: {"type":"finish","usage":{"inputTokens":{"total":50,"cacheRead":30}}}\n');
    expect(partial).toEqual({ total: 50, noCache: null, cacheRead: 30, cacheWrite: null });
    expect(newTokensOf(partial!)).toBe(20);
    expect(parseStreamUsage("data: {\"type\":\"text-delta\"}\n")).toBeNull();
  });

  test("a count the finish part leaves out is unknown, not a measured zero", () => {
    expect(parseStreamUsage(finish())).toBeNull();
    expect(parseStreamUsage(finish({ inputTokens: {} }))).toBeNull();
    expect(parseStreamUsage(finish({ inputTokens: { total: -1, cacheRead: 1.5, cacheWrite: "3" } }))).toBeNull();
    const totalOnly = parseStreamUsage(finish({ inputTokens: { total: 200 } }));
    const zeroRead = parseStreamUsage(finish({ inputTokens: { total: 200, noCache: 200, cacheRead: 0, cacheWrite: 0 } }));
    expect(totalOnly).toEqual({ total: 200, noCache: null, cacheRead: null, cacheWrite: null });
    expect(zeroRead).toEqual({ total: 200, noCache: 200, cacheRead: 0, cacheWrite: 0 });
  });

  test("new tokens are uncached input plus cache writes, or the total less cache reads", () => {
    expect(newTokensOf({ total: 120, noCache: 20, cacheRead: 90, cacheWrite: 10 })).toBe(30);
    expect(newTokensOf({ total: 120, noCache: 30, cacheRead: 90, cacheWrite: null })).toBe(30);
    expect(newTokensOf({ total: null, noCache: 30, cacheRead: null, cacheWrite: 0 })).toBe(30);
    expect(newTokensOf({ total: 200, noCache: null, cacheRead: null, cacheWrite: null })).toBeNull();
  });

  test("a summary total is unknown when an agent request did not report its part", () => {
    const scenario = SCENARIOS.find((s) => s.name === "control")!;
    const run = (...streams: string[]): ScenarioRun => ({
      scenario: "control",
      side: "baseline",
      model: "fake/model",
      turns: [{ prompt: "t1", exit: 0, output: "", requestsEnd: streams.length }],
      requests: streams.map((stream, index) => ({
        seq: index + 1,
        path: "/",
        body: { prompt: [user("read")], tools: [{}] },
        usage: parseStreamUsage(stream),
      })),
    });
    const totalOnly = finish({ inputTokens: { total: 200 } });
    const zeroRead = finish({ inputTokens: { total: 200, noCache: 200, cacheRead: 0, cacheWrite: 0 } });
    expect(summarize(run(finish(), finish()), scenario)).toMatchObject({ newTokens: null, cacheRead: null, usageMissing: 2 });
    expect(summarize(run(zeroRead, totalOnly), scenario)).toMatchObject({ newTokens: null, cacheRead: null, usageMissing: 0 });
    expect(summarize(run(zeroRead, zeroRead), scenario)).toMatchObject({ newTokens: 400, cacheRead: 0, usageMissing: 0 });
  });

  test("the stale shell check counts a later call that names an earlier handle", () => {
    const toolResult = {
      role: "tool",
      content: [{ type: "tool-result", output: { type: "text", value: '{"session_id":"shell-1","state":"running"}' } }],
    };
    const turn2 = [user("start sleep"), toolResult];
    const turn3First = [...turn2, user("still running?")];
    const call = (input: unknown) => ({ role: "assistant", content: [{ type: "tool-call", input }] });
    const run = (lastCall: unknown): ScenarioRun => ({
      scenario: "staleshell",
      side: "candidate",
      model: "fake/model",
      turns: [
        { prompt: "t1", exit: 0, output: "", requestsEnd: 1 },
        { prompt: "t2", exit: 0, output: "shell-1", requestsEnd: 2 },
        { prompt: "t3", exit: 0, output: "no", requestsEnd: 4 },
      ],
      requests: [
        { seq: 1, path: "/", body: { prompt: [user("read")], tools: [{}] }, usage: null },
        { seq: 2, path: "/", body: { prompt: turn2, tools: [{}] }, usage: null },
        { seq: 3, path: "/", body: { prompt: turn3First, tools: [{}] }, usage: null },
        { seq: 4, path: "/", body: { prompt: [...turn3First, call(lastCall), toolResult], tools: [{}] }, usage: null },
      ],
    });
    expect(staleShellReuses(run({ action: "interact", session_id: "shell-1" }))).toBe(1);
    expect(staleShellReuses(run({ action: "run", command: "pgrep sleep" }))).toBe(0);

    // A call that ended the turn
    // reaches no later request, only the last response.
    const ended = run({ action: "run", command: "pgrep sleep" });
    ended.requests[3].responseCalls = [{ id: "c", name: "shell", inputRaw: '{"action":"interact","session_id":"shell-1"}', providerExecuted: false }];
    expect(staleShellReuses(ended)).toBe(1);

    const plainToolResult = {
      role: "tool",
      content: [{ type: "tool-result", output: { type: "text", value: "state=running session_id=shell-2 backend=captured persistence=process" } }],
    };
    const plainTurn2 = [user("start sleep"), plainToolResult];
    const plainTurn3 = [...plainTurn2, user("still running?")];
    const plainRun: ScenarioRun = {
      ...run({ action: "interact", session_id: "shell-2" }),
      requests: [
        { seq: 1, path: "/", body: { prompt: [user("read")], tools: [{}] }, usage: null },
        { seq: 2, path: "/", body: { prompt: plainTurn2, tools: [{}] }, usage: null },
        { seq: 3, path: "/", body: { prompt: plainTurn3, tools: [{}] }, usage: null },
        { seq: 4, path: "/", body: { prompt: [...plainTurn3, call({ action: "interact", session_id: "shell-2" }), plainToolResult], tools: [{}] }, usage: null },
      ],
    };
    expect(staleShellReuses(plainRun)).toBe(1);
  });

  test("a summary counts breaks, new tokens and cache reads of agent requests only", () => {
    const scenario = SCENARIOS.find((s) => s.name === "permnote")!;
    const first = [system("rules"), user("read")];
    const run: ScenarioRun = {
      scenario: "permnote",
      side: "baseline",
      model: "fake/model",
      turns: [
        { prompt: "t1", exit: 0, output: "", requestsEnd: 2 },
        { prompt: "t2", exit: 0, output: "auto", requestsEnd: 3 },
      ],
      requests: [
        { seq: 1, path: "/", body: { prompt: first, tools: [{}] }, usage: { total: 150, noCache: 100, cacheRead: 0, cacheWrite: 50 } },
        { seq: 2, path: "/", body: { prompt: [user("title")], tools: [] }, usage: { total: 9, noCache: 9, cacheRead: 0, cacheWrite: 0 } },
        { seq: 3, path: "/", body: { prompt: [system("changed"), user("read")], tools: [{}] }, usage: { total: 80, noCache: 10, cacheRead: 70, cacheWrite: 0 } },
      ],
    };
    expect(summarize(run, scenario)).toEqual({
      scenario: "permnote",
      side: "baseline",
      model: "fake/model",
      exitedCleanly: true,
      agentRequests: 2,
      prefixBreaks: 1,
      toolChanges: 0,
      settingChanges: 0,
      newTokens: 160,
      cacheRead: 70,
      usageMissing: 0,
      answersRight: true,
    });
    run.requests[2].usage = null;
    expect(summarize(run, scenario)).toMatchObject({ newTokens: null, cacheRead: null, usageMissing: 1 });
  });

  const measured = (side: string, change: Partial<RunSummary> = {}): RunSummary => ({
    scenario: "branchnote",
    side,
    model: "m",
    exitedCleanly: true,
    agentRequests: 4,
    prefixBreaks: 0,
    toolChanges: 0,
    settingChanges: 0,
    newTokens: 100,
    cacheRead: 300,
    usageMissing: 0,
    answersRight: true,
    ...change,
  });

  test("a failed, wrong, or unmeasured run on either side voids the comparison", () => {
    expect(comparisonProblems([measured("baseline"), measured("candidate")])).toEqual([]);
    expect(comparisonProblems([measured("baseline", { answersRight: null }), measured("candidate", { answersRight: null })])).toEqual([]);
    const voided = (baseline: Partial<RunSummary>, candidate: Partial<RunSummary> = {}) =>
      comparisonProblems([measured("baseline", { prefixBreaks: 0, ...baseline }), measured("candidate", { prefixBreaks: 3, ...candidate })]);
    expect(voided({ exitedCleanly: false })).toEqual(["m branchnote baseline: a turn did not exit cleanly"]);
    expect(voided({ answersRight: false })).toEqual(["m branchnote baseline: the answers are wrong"]);
    expect(voided({}, { answersRight: false })).toEqual(["m branchnote candidate: the answers are wrong"]);
    expect(voided({ agentRequests: 0 })).toEqual(["m branchnote baseline: no agent request"]);
    expect(voided({ usageMissing: 2, newTokens: null, cacheRead: null })).toEqual(["m branchnote baseline: 2 agent requests reported no usage"]);
    expect(voided({ cacheRead: null })).toEqual(["m branchnote baseline: an agent request did not report its cache reads"]);
    expect(voided({ newTokens: null })).toEqual(["m branchnote baseline: an agent request did not report its new tokens"]);
  });

  test("the candidate may not break the prefix, change tools, or change settings more often than the baseline", () => {
    expect(comparisonProblems([measured("baseline", { prefixBreaks: 2 }), measured("candidate", { prefixBreaks: 2 })])).toEqual([]);
    expect(
      comparisonProblems([
        measured("baseline", { prefixBreaks: 1 }),
        measured("candidate", { prefixBreaks: 2, toolChanges: 2, settingChanges: 1 }),
      ]),
    ).toEqual([
      "the candidate breaks the message prefix 2 times, the baseline 1",
      "the candidate changes its tools 2 times, the baseline 0",
      "the candidate changes its request settings 1 times, the baseline 0",
    ]);
  });

  test("the recording proxy forwards a request and keeps its body and usage", async () => {
    const upstream = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      fetch: () =>
        new Response('data: {"type":"finish","usage":{"inputTokens":{"noCache":3,"cacheRead":7,"cacheWrite":0}}}\n\n', {
          headers: { "content-type": "text/event-stream" },
        }),
    });
    const proxy = startRecordingProxy(`http://127.0.0.1:${upstream.port}`);
    try {
      const response = await fetch(`${proxy.url}/v4/ai/language-model`, { method: "POST", body: JSON.stringify({ prompt: [], tools: [] }) });
      expect(await response.text()).toContain('"finish"');
      await proxy.flush();
      expect(proxy.requests).toHaveLength(1);
      expect(proxy.requests[0].path).toBe("/v4/ai/language-model");
      expect(proxy.requests[0].body).toEqual({ prompt: [], tools: [] });
      expect(proxy.requests[0].usage).toEqual({ total: null, noCache: 3, cacheRead: 7, cacheWrite: 0 });
    } finally {
      proxy.stop();
      upstream.stop(true);
    }
  });

  test("the recording proxy flush waits for a delayed stream and records usage", async () => {
    const upstream = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 0,
      fetch: () =>
        new Response(
          new ReadableStream({
            async start(controller) {
              const enc = new TextEncoder();
              controller.enqueue(
                enc.encode('data: {"type":"finish","usage":{"inputTokens":{"noCache":4,"cacheRead":8,"cacheWrite":2}}}\n\n'),
              );
              await Bun.sleep(100);
              controller.close();
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
    });
    const proxy = startRecordingProxy(`http://127.0.0.1:${upstream.port}`);
    let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
    try {
      const response = await fetch(`${proxy.url}/v4/ai/language-model`, {
        method: "POST",
        body: JSON.stringify({ prompt: [], tools: [] }),
      });
      reader = response.body!.getReader();
      const first = await reader.read();
      expect(first.done).toBe(false);
      expect(new TextDecoder().decode(first.value)).toContain('"finish"');
      await reader.cancel();
      await proxy.flush();
      expect(proxy.requests).toHaveLength(1);
      expect(proxy.requests[0].usage).toEqual({ total: null, noCache: 4, cacheRead: 8, cacheWrite: 2 });
    } finally {
      await reader?.cancel().catch(() => {
        // Client reader may already be closed when the test cleans up.
      });
      proxy.stop();
      upstream.stop(true);
    }
  });

  test("the recording proxy stop aborts in-flight outbound upstream fetches", async () => {
    let streamController: ReadableStreamDefaultController<Uint8Array> | undefined;
    let resolveAborted!: () => void;
    const aborted = new Promise<void>((resolve) => {
      resolveAborted = resolve;
    });
    const upstream = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 0,
      fetch(req) {
        req.signal.addEventListener("abort", () => resolveAborted(), { once: true });
        return new Response(
          new ReadableStream({
            start(controller) {
              streamController = controller;
              controller.enqueue(new TextEncoder().encode('data: {"type":"stream-start"}\n\n'));
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        );
      },
    });
    const proxy = startRecordingProxy(`http://127.0.0.1:${upstream.port}`);
    let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
    try {
      const response = await fetch(`${proxy.url}/v4/ai/language-model`, {
        method: "POST",
        body: JSON.stringify({ prompt: [], tools: [] }),
      });
      reader = response.body!.getReader();
      const first = await reader.read();
      expect(first.done).toBe(false);

      proxy.stop();
      let timer: ReturnType<typeof setTimeout> | undefined;
      const abortedWithinBound = await Promise.race([
        aborted.then(() => true),
        new Promise<false>((resolve) => {
          timer = setTimeout(() => resolve(false), 1_000);
        }),
      ]);
      if (timer !== undefined) clearTimeout(timer);
      expect(abortedWithinBound).toBe(true);
    } finally {
      try {
        // The stream may already be closed when stop() aborts the upstream request.
        streamController?.close();
      } catch {
        // Already errored or closed after abort; safe to ignore during cleanup.
      }
      await reader?.cancel().catch(() => {
        // Client reader may already be closed after upstream abort.
      });
      proxy.stop();
      upstream.stop(true);
    }
  });

  test("the recording proxy flush returns at its bound when a stream stays open", async () => {
    let streamController: ReadableStreamDefaultController<Uint8Array> | undefined;
    const upstream = Bun.serve({
      hostname: "127.0.0.1",
      port: 0,
      idleTimeout: 0,
      fetch: () =>
        new Response(
          new ReadableStream({
            start(controller) {
              streamController = controller;
              controller.enqueue(new TextEncoder().encode('data: {"type":"stream-start"}\n\n'));
            },
          }),
          { headers: { "content-type": "text/event-stream" } },
        ),
    });
    const proxy = startRecordingProxy(`http://127.0.0.1:${upstream.port}`);
    let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
    try {
      const response = await fetch(`${proxy.url}/v4/ai/language-model`, {
        method: "POST",
        body: JSON.stringify({ prompt: [], tools: [] }),
      });
      reader = response.body!.getReader();
      const first = await reader.read();
      expect(first.done).toBe(false);

      const started = Date.now();
      await proxy.flush(100);
      const elapsed = Date.now() - started;
      expect(elapsed).toBeGreaterThanOrEqual(80);
      expect(elapsed).toBeLessThan(1_000);
      expect(proxy.requests).toHaveLength(1);
      expect(proxy.requests[0].usage).toBeNull();
    } finally {
      try {
        streamController?.close();
      } catch {
        // Stream may already be closed when upstream stops.
      }
      await reader?.cancel().catch(() => {
        // Client reader may already be closed when the test cleans up.
      });
      await proxy.flush(500);
      proxy.stop();
      upstream.stop(true);
    }
  });

  test("the fixture is a repository on master with every file committed", () => {
    const repo = mkdtempSync(join(tmpdir(), "fx-cache-ab-fixture-"));
    try {
      writeFixtureRepo(repo);
      const branch = Bun.spawnSync(["git", "-C", repo, "branch", "--show-current"]).stdout.toString().trim();
      expect(branch).toBe("master");
      expect(Bun.spawnSync(["git", "-C", repo, "status", "--porcelain"]).stdout.toString()).toBe("");
      expect(readFileSync(join(repo, "README.md"), "utf8")).toContain("shopkit");
    } finally {
      rmSync(repo, { recursive: true, force: true });
    }
  });

  test("the config names two absolute binaries, the models, and known scenarios", () => {
    expect(() => loadCacheAbConfigFromEnv({})).toThrow("FX_CACHE_AB_MODELS");
    expect(() => loadCacheAbConfigFromEnv({ FX_CACHE_AB_MODELS: "a/b", FX_CACHE_AB_BASELINE_BIN: "fx" })).toThrow("absolute");
    expect(() =>
      loadCacheAbConfigFromEnv({
        FX_CACHE_AB_MODELS: "a/b",
        FX_CACHE_AB_SCENARIOS: "nope",
        FX_CACHE_AB_BASELINE_BIN: process.execPath,
        FX_CACHE_AB_CANDIDATE_BIN: process.execPath,
      }),
    ).toThrow("unknown scenario");
  });
});

// Live: FX_CACHE_AB_BASELINE_BIN and FX_CACHE_AB_CANDIDATE_BIN name two fx
// builds, FX_CACHE_AB_MODELS a comma-separated list of models. Billed calls.
const live =
  !!process.env.FX_CACHE_AB_BASELINE_BIN && !!process.env.FX_CACHE_AB_CANDIDATE_BIN && !!process.env.FX_CACHE_AB_MODELS;

describe.skipIf(!live)("prompt cache A/B (live models)", () => {
  test(
    "both builds answer every scenario right, and the candidate changes the request no more often than the baseline",
    async () => {
      const summaries = await runCacheAbComparison(loadCacheAbConfigFromEnv());
      expect(comparisonProblems(summaries)).toEqual([]);
    },
    { timeout: 24 * 60 * 60 * 1000 },
  );
});
