import { describe, expect, test } from "bun:test";
import { mkdirSync, mkdtempSync, readdirSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { FAKE_GATEWAY_MODEL, fakeGatewayFinalText, fakeGatewaySerializedToolCall, fakeGatewaySse, startFakeGateway } from "../e2e/tmux-helpers";
import { FX_BIN, parseStreamToolCalls } from "./eval-helpers";
import {
  applyVariant,
  armKey,
  bodyOnlyVariant,
  callFailure,
  extractToolCalls,
  isRemoteCommand,
  modelInput,
  MONITOR_PROBES,
  numberIn,
  parseStreamUsage,
  rescoreResults,
  reusableRun,
  rootRequest,
  runOne,
  runToolCalls,
  startProxy,
  summarize,
  table,
  transformStream,
  usageOf,
  usageTotals,
  type RecordedRequest,
  type RunResult,
  type Task,
} from "./tool-schema-ab";

const user = (text: string) => ({ role: "user", content: [{ type: "text", text }] });

describe("tool schema A/B helpers", () => {
  test("a failed call is a rejection unless a shell command ran and exited nonzero", () => {
    const call = (name: string, error: boolean, resultText: string) =>
      ({ id: "c", name, input: {}, inputRaw: "{}", providerExecuted: false, resultType: error ? "error-json" : "json", resultText, error });
    expect(callFailure(call("shell", true, '{"state":"completed","exit_code":1}'))).toBe("exited");
    expect(callFailure(call("shell", true, '{"error":{"code":"invalid_shell_request","executed":false}}'))).toBe("rejected");
    expect(callFailure(call("subagent", true, '{"ok":false,"result":"message needs agent and message."}'))).toBe("rejected");
    expect(callFailure(call("shell", false, '{"state":"completed","exit_code":0}'))).toBe(null);
    // A command that started counts as run even when it timed out or lost its process.
    expect(callFailure(call("shell", true, '{"state":"stopped","timed_out":true,"duration_ms":120000}'))).toBe("exited");
    expect(callFailure(call("shell", true, '{"state":"lost","duration_ms":5}'))).toBe("exited");
    expect(callFailure(call("shell", true, "shell run cwd is invalid: FileNotFound"))).toBe("rejected");
  });

  test("a transform that throws fails the stream and reports why", async () => {
    const errors: string[] = [];
    const source = new Response('data: {"type":"text-delta"}\ndata: [DONE]\n').body!;
    const rewritten = source.pipeThrough(
      transformStream({ event: () => { throw new Error("bad part"); } }, "m", (message) => errors.push(message)),
    );
    await expect(new Response(rewritten).text()).rejects.toThrow("bad part");
    expect(errors).toEqual(["event() threw: Error: bad part"]);

    const passthrough = new Response("data: [DONE]\n").body!.pipeThrough(transformStream({ event: (part) => part }, "m"));
    expect(await new Response(passthrough).text()).toBe("data: [DONE]\n");
  });

  test("a stream split inside a line and inside a character is rewritten whole", async () => {
    const bytes = new TextEncoder().encode('data: {"delta":"café"}\ndata: {"delta":"ok"}\n');
    const cut = [9, bytes.indexOf(0xc3) + 1, bytes.length - 3];
    const source = new ReadableStream<Uint8Array>({
      start(controller) {
        let from = 0;
        for (const to of [...cut, bytes.length]) {
          controller.enqueue(bytes.slice(from, to));
          from = to;
        }
        controller.close();
      },
    });
    const upper = { event: (part: Record<string, unknown>) => ({ delta: String(part.delta).toUpperCase() }) };
    expect(await new Response(source.pipeThrough(transformStream(upper, "m"))).text()).toBe('data: {"delta":"CAFÉ"}\ndata: {"delta":"OK"}\n');
  });

  test("a variant replaces only the named function tools and text in system messages", () => {
    const body: Record<string, unknown> = {
      tools: [
        { type: "function", name: "read_file", description: "old", inputSchema: { type: "object" } },
        { type: "function", name: "shell", description: "keep" },
        { type: "provider", name: "read_file", id: "gateway.search" },
      ],
      prompt: [
        { role: "system", content: "guidance" },
        { role: "system", content: "rules, then guidance, then guidance" },
        { role: "system", content: "other rules" },
        user("guidance"),
      ],
    };
    applyVariant(body, {
      tools: { read_file: { description: "new" } },
      system: [{ from: "guidance", to: "short" }],
    });
    expect(body.tools).toEqual([
      { type: "function", name: "read_file", description: "new", inputSchema: { type: "object" } },
      { type: "function", name: "shell", description: "keep" },
      { type: "provider", name: "read_file", id: "gateway.search" },
    ]);
    expect(body.prompt).toEqual([
      { role: "system", content: "short" },
      { role: "system", content: "rules, then short, then guidance" },
      { role: "system", content: "other rules" },
      user("guidance"),
    ]);
  });

  test("stream usage comes from the last finish part in either token shape", () => {
    const stream = [
      'data: {"type":"text-delta","delta":"finish"}',
      'data: {"type":"finish","usage":{"inputTokens":10,"outputTokens":2}}',
      'data: {"type":"finish","usage":{"inputTokens":{"total":50,"cacheRead":40,"cacheWrite":5},"outputTokens":{"total":7}}}',
      "data: [DONE]",
    ].join("\n");
    expect(parseStreamUsage(stream)).toEqual({ input: 50, cacheRead: 40, cacheWrite: 5, output: 7 });
    expect(parseStreamUsage('data: {"type":"text-delta"}')).toBeNull();
  });

  test("a count the finish part leaves out is unknown, not a measured zero", () => {
    expect(parseStreamUsage('data: {"type":"finish","finishReason":{"unified":"stop"}}')).toBeNull();
    expect(parseStreamUsage('data: {"type":"finish","usage":{"inputTokens":{"total":200}}}')).toEqual({
      input: 200,
      cacheRead: null,
      cacheWrite: null,
      output: null,
    });
    expect(parseStreamUsage('data: {"type":"finish","usage":{"inputTokens":{"total":200,"cacheRead":0,"cacheWrite":0},"outputTokens":{"total":3}}}')).toEqual({
      input: 200,
      cacheRead: 0,
      cacheWrite: 0,
      output: 3,
    });
    expect(usageOf({ inputTokens: { total: 9 }, outputTokens: 2 })).toEqual({ input: 9, cacheRead: null, cacheWrite: null, output: 2 });
    expect(usageOf(undefined)).toBeNull();
  });

  test("a run's token total is unknown when an agent request did not report its part", () => {
    const request = (usage: RecordedRequest["usage"]): RecordedRequest => ({
      seq: 1,
      agent: true,
      toolsHash: null,
      toolsBytes: 0,
      toolProps: {},
      prompt: [],
      usage,
      providerSearch: false,
      status: 200,
    });
    const noUsage = parseStreamUsage('data: {"type":"finish","finishReason":{"unified":"stop"}}');
    expect(usageTotals([request(noUsage), request(noUsage)])).toEqual({
      inputTokens: null,
      cacheReadTokens: null,
      cacheWriteTokens: null,
      outputTokens: null,
      usageMissing: 2,
    });
    const full = { input: 50, cacheRead: 40, cacheWrite: 5, output: 7 };
    expect(usageTotals([request(full), request({ ...full, cacheRead: null })])).toEqual({
      inputTokens: 100,
      cacheReadTokens: null,
      cacheWriteTokens: 10,
      outputTokens: 14,
      usageMissing: 0,
    });
  });

  test("tool calls pair with their results and error outputs count as errors", () => {
    const calls = extractToolCalls([
      user("go"),
      {
        role: "assistant",
        content: [
          { type: "tool-call", toolCallId: "a", toolName: "shell", input: '{"action":"run","command":"ls"}' },
          { type: "tool-call", toolCallId: "b", toolName: "read_file", input: "{not json" },
        ],
      },
      {
        role: "tool",
        content: [
          { type: "tool-result", toolCallId: "a", output: { type: "text", value: "README.md" } },
          { type: "tool-result", toolCallId: "b", output: { type: "error-text", value: "bad input" } },
          { type: "tool-result", toolCallId: "unknown", output: { type: "text", value: "ignored" } },
        ],
      },
    ]);
    expect(calls.map((c) => [c.name, c.input, c.resultText, c.error])).toEqual([
      ["shell", { action: "run", command: "ls" }, "README.md", false],
      ["read_file", null, "bad input", true],
    ]);
  });

  test("the root request is the last agent request whose user turn is the task", () => {
    const request = (seq: number, agent: boolean, text: string): RecordedRequest => ({
      seq,
      agent,
      toolsHash: null,
      toolsBytes: 0,
      toolProps: {},
      prompt: [user(text)],
      usage: null,
      providerSearch: false,
      status: 200,
    });
    const requests = [request(1, true, "the task"), request(2, true, "a subagent task"), request(3, true, "the task"), request(4, false, "the task")];
    expect(rootRequest(requests, "the task")?.seq).toBe(3);
    expect(rootRequest(requests, "missing")).toBeNull();
  });

  test("a summary counts passes, errors, and missed target tools per group", () => {
    const run = (arm: string, pass: boolean, targetCalls: number, inputTokens: number) =>
      ({ arm, pass, targetCalls, targetErrors: 0, allErrors: pass ? 0 : 1, offSchemaFields: [], inputTokens, cacheReadTokens: inputTokens / 2, cacheWriteTokens: inputTokens / 4, outputTokens: 0, agentRequests: 2, toolsBytes: 100 }) as unknown as RunResult;
    const rows = summarize([run("A", true, 1, 100), run("A", false, 0, 300), run("B", true, 2, 50)], (r) => r.arm);
    expect(rows.A).toMatchObject({ runs: 2, pass: 1, allErrors: 1, missedTarget: 1, meanInputTokens: 200, meanCacheReadTokens: 100, meanCacheWriteTokens: 50, meanRequests: 2 });
    expect(rows.B).toMatchObject({ runs: 1, pass: 1, missedTarget: 0, meanInputTokens: 50 });
    const unknownRead = { ...run("C", true, 1, 300), cacheReadTokens: null } as RunResult;
    const withUnknown = summarize([run("C", true, 1, 100), unknownRead], (r) => r.arm);
    expect(withUnknown.C).toMatchObject({ meanInputTokens: 200, meanCacheReadTokens: null, meanCacheWriteTokens: 50 });
    expect(table(withUnknown)).toContain("| 200 | unknown | 50 |");
  });

  test("a number matches only as a whole number", () => {
    expect(numberIn("The answer is 42.", 42)).toBe(true);
    expect(numberIn("42", 42)).toBe(true);
    expect(numberIn("142 lines", 42)).toBe(false);
    expect(numberIn("42.5", 42)).toBe(false);
    expect(numberIn("1.42", 42)).toBe(false);
  });

  test("only commands that reach the network count as remote", () => {
    for (const command of ["gh pr list -R vercel/next.js", "curl -s https://api.github.com", "git fetch origin", "ls -la && git ls-remote origin", "cd x; wget https://example.com"]) {
      expect(isRemoteCommand(command)).toBe(true);
    }
    for (const command of ["ls -la && git log --oneline -5", "pwd; git status --short", "git log origin/main", "find . -name '*.md'", "grep -rn curl src"]) {
      expect(isRemoteCommand(command)).toBe(false);
    }
  });

  test("rescore keeps a run whose transform failed marked failed", () => {
    const task = { id: "t", tool: "read_file", check: () => ({ pass: true, reason: "ok" }) } as unknown as Task;
    const run = (transformErrors: string[]) =>
      ({ task: "t", pass: false, reason: "before", output: "", calls: [], stderrTail: "", transformErrors }) as unknown as RunResult;
    const results = [run(["request() failed: Error: boom"]), run([])];
    expect(rescoreResults(results, new Set(["t"]), [task])).toBe(1);
    expect(results[0]).toMatchObject({ pass: false, reason: "before" });
    expect(results[1]).toMatchObject({ pass: true, reason: "ok" });
  });

  test("the proxy answers 501 to a failed request transform and to every request after it", async () => {
    const proxy = startProxy({}, "key", { request: () => { throw new Error("boom"); } });
    const agentBody = JSON.stringify({ tools: [{ type: "function", name: "read_file", inputSchema: {} }], prompt: [] });
    const send = (body?: string) =>
      fetch(`${proxy.url}/v1/ai/language-model`, { method: body ? "POST" : "GET", headers: { authorization: "Bearer key" }, body });
    const first = await send(agentBody);
    expect(first.status).toBe(501);
    expect(await first.text()).toContain("request() failed: Error: boom");
    const later = await send();
    expect(later.status).toBe(501);
    expect(proxy.transformErrors).toEqual(["request() failed: Error: boom"]);
    await proxy.stop();
  });

  test("the proxy stop returns within its bound and aborts stalled upstream streams", async () => {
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
    const proxy = startProxy({}, "key", undefined, {
      upstream: `http://127.0.0.1:${upstream.port}`,
      stopTimeoutMs: 100,
    });
    let reader: ReadableStreamDefaultReader<Uint8Array> | undefined;
    try {
      const response = await fetch(`${proxy.url}/v4/ai/language-model`, {
        method: "POST",
        headers: { authorization: "Bearer key" },
        body: JSON.stringify({ tools: [], prompt: [] }),
      });
      reader = response.body!.getReader();
      const first = await reader.read();
      expect(first.done).toBe(false);

      const started = Date.now();
      let stopTimer: ReturnType<typeof setTimeout> | undefined;
      const stoppedWithinBound = await Promise.race([
        proxy.stop().then(() => true),
        new Promise<false>((resolve) => {
          stopTimer = setTimeout(() => resolve(false), 1_000);
        }),
      ]);
      if (stopTimer !== undefined) clearTimeout(stopTimer);
      const elapsed = Date.now() - started;
      expect(stoppedWithinBound).toBe(true);
      expect(elapsed).toBeGreaterThanOrEqual(80);
      expect(elapsed).toBeLessThan(1_000);

      let abortTimer: ReturnType<typeof setTimeout> | undefined;
      const abortedWithinBound = await Promise.race([
        aborted.then(() => true),
        new Promise<false>((resolve) => {
          abortTimer = setTimeout(() => resolve(false), 1_000);
        }),
      ]);
      if (abortTimer !== undefined) clearTimeout(abortTimer);
      expect(abortedWithinBound).toBe(true);
    } finally {
      try {
        streamController?.close();
      } catch {
        // Stream may already be closed when stop() aborts the upstream request.
      }
      await reader?.cancel().catch(() => {
        // Client reader may already be closed during cleanup.
      });
      await proxy.stop();
      upstream.stop(true);
    }
  });

  test("an arm key changes when the binary, the variant, or its transform changes", () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-arm-key-"));
    try {
      const bin = join(dir, "fx");
      writeFileSync(bin, "build one");
      writeFileSync(join(dir, "t.ts"), "export function request() {}\n");
      const arm = { bin, variant: {}, variantPath: "none" };
      const plain = armKey(arm);
      expect(armKey(arm)).toBe(plain);
      const withTransform = { bin, variant: { transform: "./t.ts" }, variantPath: join(dir, "v.json") };
      const transformed = armKey(withTransform);
      expect(transformed).not.toBe(plain);
      writeFileSync(join(dir, "t.ts"), "export function request() { return; }\n");
      expect(armKey(withTransform)).not.toBe(transformed);
      writeFileSync(bin, "build two");
      expect(armKey(arm)).not.toBe(plain);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("resume reuses only a run with the same arm key and names each run it drops", () => {
    const lines: string[] = [];
    const log = (line: string) => lines.push(line);
    const stored = (key?: string) => ({ task: "t", armKey: key }) as unknown as RunResult;
    const same = stored("abc");
    expect(reusableRun(same, "abc", "a.json", log)).toBe(same);
    expect(reusableRun(stored("old"), "abc", "b.json", log)).toBeNull();
    expect(reusableRun(stored(), "abc", "c.json", log)).toBeNull();
    expect(lines).toEqual([
      "resume: rerunning b.json; it ran with arm key old, not abc",
      "resume: rerunning c.json; it ran with arm key none, not abc",
    ]);
  });

  test("tokens and probe refuse a variant that names a transform", () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-body-variant-"));
    try {
      const path = join(dir, "v.json");
      writeFileSync(path, JSON.stringify({ transform: "./t.ts" }));
      expect(() => bodyOnlyVariant(path, "probe")).toThrow("probe runs no transform");
      expect(bodyOnlyVariant("none", "tokens")).toEqual({});
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("runOne removes its /tmp root, stops its proxy, and runs cleanup when setup or prompt throws", async () => {
    const prefix = "fx-schema-ab-setup-throw-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const arm = { name: "a", key: "k", bin: "/nonexistent", variant: {} };

    const failingSetup: Task = {
      id: "setup-throw-1",
      tool: "read_file",
      setup() {
        throw new Error("forced-schema-setup-throw");
      },
      prompt: () => "unused",
      check: () => ({ pass: false, reason: "unused" }),
    };
    await expect(runOne(arm, "fake/model", failingSetup, 1, "fake-key")).rejects.toThrow("forced-schema-setup-throw");

    let cleanedPorts: number[] = [];
    const failingPrompt: Task = {
      id: "setup-throw-2",
      tool: "read_file",
      setup() {},
      prompt() {
        throw new Error("forced-schema-prompt-throw");
      },
      check: () => ({ pass: false, reason: "unused" }),
      cleanup({ port }) {
        cleanedPorts.push(port);
      },
    };
    await expect(runOne(arm, "fake/model", failingPrompt, 1, "fake-key")).rejects.toThrow("forced-schema-prompt-throw");
    expect(cleanedPorts).toHaveLength(1);

    const leaked = readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name));
    expect(leaked).toEqual([]);
  });

  test("runOne calls task.cleanup once, removes /tmp root, and surfaces cleanup error on normal exit", async () => {
    const prefix = "fx-schema-ab-cleanup-normal-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const trueBin = Bun.which("true") ?? "/bin/true";
    let cleanupCalls = 0;
    const task: Task = {
      id: "cleanup-normal",
      tool: "read_file",
      setup() {},
      prompt: () => "unused",
      check: () => ({ pass: true, reason: "ok" }),
      cleanup() {
        cleanupCalls += 1;
        throw new Error(`forced-cleanup-normal-${cleanupCalls}`);
      },
    };

    await expect(
      runOne({ name: "a", key: "k", bin: trueBin, variant: {} }, "fake/model", task, 1, "fake-key"),
    ).rejects.toThrow("forced-cleanup-normal-1");
    expect(cleanupCalls).toBe(1);
    expect(readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name))).toEqual([]);
  });

  test("runOne calls task.cleanup once, removes /tmp root, and preserves original error when cleanup throws after prompt throw", async () => {
    const prefix = "fx-schema-ab-cleanup-after-err-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    let cleanupCalls = 0;
    const task: Task = {
      id: "cleanup-after-err",
      tool: "read_file",
      setup() {},
      prompt() {
        throw new Error("orig-prompt-err");
      },
      check: () => ({ pass: false, reason: "unused" }),
      cleanup() {
        cleanupCalls += 1;
        throw new Error("forced-cleanup-after-err");
      },
    };

    await expect(
      runOne({ name: "a", key: "k", bin: "/nonexistent", variant: {} }, "fake/model", task, 1, "fake-key"),
    ).rejects.toThrow("orig-prompt-err");
    expect(cleanupCalls).toBe(1);
    expect(readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name))).toEqual([]);
  });

  test("runOne calls proxy.stop once, runs task.cleanup, and removes /tmp root when proxy.stop throws", async () => {
    const prefix = "fx-schema-ab-proxy-throw-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const trueBin = Bun.which("true") ?? "/bin/true";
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
              throw new Error(`forced-proxy-stop-${stopCalls}`);
            };
          }
          const value = Reflect.get(target, prop, target);
          return typeof value === "function" ? value.bind(target) : value;
        },
      });
    }) as typeof Bun.serve;

    try {
      let normalCleanupCalls = 0;
      await expect(
        runOne(
          { name: "a", key: "k", bin: trueBin, variant: {} },
          "fake/model",
          {
            id: "proxy-throw-normal",
            tool: "read_file",
            setup() {},
            prompt: () => "unused",
            check: () => ({ pass: true, reason: "ok" }),
            cleanup() {
              normalCleanupCalls += 1;
            },
          },
          1,
          "fake-key",
        ),
      ).rejects.toThrow("forced-proxy-stop-1");
      expect(stopCalls).toBe(1);
      expect(normalCleanupCalls).toBe(1);

      stopCalls = 0;
      let errCleanupCalls = 0;
      await expect(
        runOne(
          { name: "a", key: "k", bin: "/nonexistent", variant: {} },
          "fake/model",
          {
            id: "proxy-throw-after-err",
            tool: "read_file",
            setup() {},
            prompt() {
              throw new Error("orig-prompt-err");
            },
            check: () => ({ pass: false, reason: "unused" }),
            cleanup() {
              errCleanupCalls += 1;
            },
          },
          1,
          "fake-key",
        ),
      ).rejects.toThrow("orig-prompt-err");
      expect(stopCalls).toBe(1);
      expect(errCleanupCalls).toBe(1);
    } finally {
      (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
    }

    expect(readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name))).toEqual([]);
  });

  test("runOne stops proxy, runs task.cleanup, and removes /tmp root when spawn fails with ENOENT", async () => {
    const prefix = "fx-schema-ab-spawn-enoent-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const origServe = Bun.serve;
    const ports: number[] = [];
    (Bun as unknown as { serve: typeof Bun.serve }).serve = ((...args: Parameters<typeof Bun.serve>) => {
      const server = origServe(...args);
      if (typeof server.port === "number") ports.push(server.port);
      return server;
    }) as typeof Bun.serve;

    let cleanupCalls = 0;
    try {
      await expect(
        runOne(
          { name: "a", key: "k", bin: "/nonexistent/fx-spawn-enoent-bin", variant: {} },
          "fake/model",
          {
            id: "spawn-enoent",
            tool: "read_file",
            setup() {},
            prompt: () => "unused",
            check: () => ({ pass: false, reason: "unused" }),
            cleanup() {
              cleanupCalls += 1;
            },
          },
          1,
          "fake-key",
        ),
      ).rejects.toThrow("ENOENT");
    } finally {
      (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
    }

    expect(cleanupCalls).toBe(1);
    expect(ports.length).toBeGreaterThanOrEqual(1);
    for (const port of ports) {
      let open = false;
      try {
        const socket = await Bun.connect({ hostname: "127.0.0.1", port, socket: { data() {} } });
        open = true;
        socket.end();
      } catch {}
      expect(open).toBe(false);
    }
    expect(readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name))).toEqual([]);
  });
});

describe("tool call counts of a run", () => {
  test("a response's tool calls keep the model's arguments, also when only input parts carried them", () => {
    const stream = [
      'data: {"type":"tool-input-start","id":"a","toolName":"read_file"}',
      'data: {"type":"tool-input-delta","id":"a","delta":"{\\"path\\":"}',
      'data: {"type":"tool-input-delta","id":"a","delta":"\\"x\\"}"}',
      'data: {"type":"tool-call","toolCallId":"a","toolName":"read_file","input":"{\\"path\\":\\"x\\"}"}',
      'data: {"type":"tool-input-start","id":"b","toolName":"shell"}',
      'data: {"type":"tool-input-delta","id":"b","delta":"{\\"command\\":\\"ls\\"}"}',
      'data: {"type":"tool-call","toolCallId":"c","toolName":"web_search","input":{"query":"q"},"providerExecuted":true}',
      "data: [DONE]",
    ].join("\n");
    expect(parseStreamToolCalls(stream)).toEqual([
      { id: "a", name: "read_file", inputRaw: '{"path":"x"}', providerExecuted: false },
      { id: "b", name: "shell", inputRaw: '{"command":"ls"}', providerExecuted: false },
      { id: "c", name: "web_search", inputRaw: '{"query":"q"}', providerExecuted: true },
    ]);
  });

  test("a final call fx never reported counts as unanswered, and off-schema fields come from the model's arguments", () => {
    const request = (prompt: Array<Record<string, unknown>>, responseCalls: RecordedRequest["responseCalls"]): RecordedRequest =>
      ({ seq: 1, agent: true, toolsHash: null, toolsBytes: 0, toolProps: {}, prompt, usage: null, providerSearch: false, status: 200, responseCalls });
    const first = request([user("task")], [{ id: "w", name: "shell", inputRaw: '{"request":{"command":"ls"}}', providerExecuted: false }]);
    const root = request(
      [
        user("task"),
        { role: "assistant", content: [{ type: "tool-call", toolCallId: "w", toolName: "shell", input: { action: "run", command: "ls" } }] },
        { role: "tool", content: [{ type: "tool-result", toolCallId: "w", output: { type: "text", value: "README.md" } }] },
      ],
      [
        { id: "k", name: "read_file", inputRaw: '{"path":"a"}', providerExecuted: false },
        { id: "cut", name: "read_file", inputRaw: '{"path":', providerExecuted: false },
      ],
    );
    // fx reports the cut-off call with null arguments; it ran nothing, so nothing was repaired.
    const calls = runToolCalls([first, root], "task", [{ name: "read_file", status: "error", callId: "cut", resultText: "Tool arguments ended before the JSON was complete" }]);
    expect(calls.map((c) => [c.id, c.error, c.resultType, c.repaired])).toEqual([
      ["w", false, "text", true],
      ["k", false, null, false],
      ["cut", true, "error-text", false],
    ]);
    expect(modelInput(calls[0])).toEqual({ request: { command: "ls" } });
    expect(calls[1].input).toEqual({ path: "a" });
  });

  // The deep review of #6623, BLOCKING 4 and 5: fx takes a call's tool and
  // arguments from its input parts when the tool-call part leaves them out,
  // and joins input parts under a provisional id to the call with the same
  // tool and arguments (`src/gateway/client.zig`).
  test("a call keeps its streamed tool and arguments when the tool-call part leaves them out, and a provisional input id counts once", () => {
    const stream = [
      'data: {"type":"tool-input-start","id":"sf","toolName":"read_file"}',
      'data: {"type":"tool-input-delta","id":"sf","delta":"{\\"path\\":\\"notes.txt\\",\\"line_count\\":\\"1\\"}"}',
      'data: {"type":"tool-input-end","id":"sf"}',
      'data: {"type":"tool-call","toolCallId":"sf"}',
      'data: {"type":"tool-input-start","id":"prov_1","toolName":"shell"}',
      'data: {"type":"tool-input-delta","id":"prov_1","delta":"{\\"command\\": \\"exit 3\\", \\"action\\": \\"run\\"}"}',
      'data: {"type":"tool-input-end","id":"prov_1"}',
      'data: {"type":"tool-call","toolCallId":"final_1","toolName":"shell","input":"{\\"action\\":\\"run\\",\\"command\\":\\"exit 3\\"}"}',
      "data: [DONE]",
    ].join("\n");
    expect(parseStreamToolCalls(stream)).toEqual([
      { id: "sf", name: "read_file", inputRaw: '{"path":"notes.txt","line_count":"1"}', providerExecuted: false },
      { id: "final_1", name: "shell", inputRaw: '{"action":"run","command":"exit 3"}', providerExecuted: false },
    ]);
  });

  // The deep review of #6736, BLOCKING 2: fx keeps a second call with an id
  // that an earlier call of the same response took, under a new id
  // (`src/gateway/client.zig` SseCallIds).
  test("a second call with the id of a call that ended in the same response counts as a call of its own", () => {
    const stream = [
      'data: {"type":"tool-call","toolCallId":"dup","toolName":"read_file","input":"{\\"path\\":\\"notes.txt\\"}"}',
      'data: {"type":"tool-call","toolCallId":"dup","toolName":"read_file","input":"{\\"path\\":\\"missing.txt\\"}"}',
      'data: {"type":"tool-input-start","id":"dup","toolName":"shell"}',
      'data: {"type":"tool-input-delta","id":"dup","delta":"{\\"command\\":\\"ls\\"}"}',
      'data: {"type":"tool-input-end","id":"dup"}',
      'data: {"type":"tool-call","toolCallId":"dup"}',
      "data: [DONE]",
    ].join("\n");
    expect(parseStreamToolCalls(stream)).toEqual([
      { id: "dup", name: "read_file", inputRaw: '{"path":"notes.txt"}', providerExecuted: false },
      { id: "dup", name: "read_file", inputRaw: '{"path":"missing.txt"}', providerExecuted: false },
      { id: "dup", name: "shell", inputRaw: '{"command":"ls"}', providerExecuted: false },
    ]);
  });

  const agentRequest = (prompt: Array<Record<string, unknown>>, responseCalls: RecordedRequest["responseCalls"] = []): RecordedRequest =>
    ({ seq: 1, agent: true, toolsHash: null, toolsBytes: 0, toolProps: {}, prompt, usage: null, providerSearch: false, status: 200, responseCalls });
  const streamedCall = (id: string, name: string, inputRaw: string) => ({ id, name, inputRaw, providerExecuted: false });
  const toolCall = (id: string, name: string, input: string) => ({ role: "assistant", content: [{ type: "tool-call", toolCallId: id, toolName: name, input }] });
  const toolResult = (id: string, type: string, value: string) => ({ role: "tool", content: [{ type: "tool-result", toolCallId: id, output: { type, value } }] });

  // The deep review of #6736, BLOCKING 1: fx gives a call whose id an earlier
  // call took a new `fx_call_<n>` id (`src/gateway/tool_call_ids.zig`
  // ReplyIds.assign), so the requests and fx's report name it by that id.
  test("a call fx gave a new id keeps its streamed arguments and its own outcome", () => {
    const read = '{"path":"notes.txt"}';
    const failing = '{"action":"run","command":"exit 3"}';
    const exited = '{"state":"completed","exit_code":3}';
    const shell = [streamedCall("same_id", "shell", failing)];
    const turn = [user("task"), toolCall("same_id", "read_file", read), toolResult("same_id", "text", "one")];
    const requests = [
      agentRequest([user("task")], [streamedCall("same_id", "read_file", read)]),
      agentRequest(turn, shell),
      agentRequest([...turn, toolCall("fx_call_1", "shell", failing), toolResult("fx_call_1", "error-text", exited)], shell),
      agentRequest(
        [...turn, toolCall("fx_call_1", "shell", failing), toolResult("fx_call_1", "error-text", exited), toolCall("fx_call_2", "shell", failing), toolResult("fx_call_2", "error-text", exited)],
        shell,
      ),
    ];
    const fx = [
      { name: "read_file", status: "success", callId: "same_id", resultText: "one" },
      ...[1, 2, 3].map((n) => ({ name: "shell", status: "error", callId: `fx_call_${n}`, resultText: exited, commandStarted: true })),
    ];
    const calls = runToolCalls(requests, "task", fx);
    expect(calls.map((c) => [c.id, c.name, c.modelInputRaw, c.error, callFailure(c)])).toEqual([
      ["same_id", "read_file", read, false, null],
      ["fx_call_1", "shell", failing, true, "exited"],
      ["fx_call_2", "shell", failing, true, "exited"],
      ["same_id", "shell", failing, true, "exited"],
    ]);
  });

  test("a call that ended the turn and never ran stays unanswered, even with the id of a call that ran", () => {
    const read = '{"path":"notes.txt"}';
    const requests = [
      agentRequest([user("task")], [streamedCall("same_id", "read_file", read)]),
      agentRequest([user("task"), toolCall("same_id", "read_file", read), toolResult("same_id", "text", "one")], [streamedCall("same_id", "shell", '{"command":"ls"}')]),
    ];
    const calls = runToolCalls(requests, "task", [{ name: "read_file", status: "success", callId: "same_id", resultText: "one" }]);
    expect(calls.map((c) => [c.id, c.name, c.resultType, c.resultText, c.error])).toEqual([
      ["same_id", "read_file", "text", "one", false],
      ["same_id", "shell", null, "", false],
    ]);
  });

  test("calls that ended the turn with one id take fx's outcomes in their order", () => {
    const requests = [
      agentRequest(
        [user("task")],
        [streamedCall("dup", "read_file", '{"path":"notes.txt"}'), streamedCall("dup", "read_file", '{"path":"missing.txt"}'), streamedCall("dup", "toolbox", '{"run":"mcp__tracker__create_ticket","arguments":{}}')],
      ),
    ];
    const fx = [
      { name: "read_file", status: "success", callId: "dup", resultText: "one" },
      { name: "read_file", status: "error", callId: "fx_call_1", resultText: "no such file" },
      { name: "mcp__tracker__create_ticket", status: "success", callId: "fx_call_2", resultText: "created" },
    ];
    const calls = runToolCalls(requests, "task", fx);
    expect(calls.map((c) => [c.inputRaw, c.resultText, c.error])).toEqual([
      ['{"path":"notes.txt"}', "one", false],
      ['{"path":"missing.txt"}', "no such file", true],
      ['{"run":"mcp__tracker__create_ticket","arguments":{}}', "created", false],
    ]);
  });

  // The deep review of #6623, BLOCKING 2.
  test("a call that sends an earlier id again still counts, with the outcome fx reported last", () => {
    const failing = '{"action":"run","command":"exit 3"}';
    const call = { role: "assistant", content: [{ type: "tool-call", toolCallId: "same_id", toolName: "shell", input: failing }] };
    const outcome = (n: number) => `{"state":"completed","exit_code":3,"try":${n}}`;
    const result = (n: number) => ({ role: "tool", content: [{ type: "tool-result", toolCallId: "same_id", output: { type: "error-text", value: outcome(n) } }] });
    const shell = [streamedCall("same_id", "shell", failing)];
    const requests = [
      agentRequest([user("task")], shell),
      agentRequest([user("task"), call, result(1)], shell),
      agentRequest([user("task"), call, result(1), call, result(2)], shell),
    ];
    const fx = [1, 2, 3].map((n) => ({ name: "shell", status: "error", callId: "same_id", arguments: JSON.parse(failing), resultText: outcome(n) }));
    const calls = runToolCalls(requests, "task", fx);
    expect(calls.map((c) => [c.id, c.error, callFailure(c), c.repaired])).toEqual(Array(3).fill(["same_id", true, "exited", false]));
    expect(calls.map((c) => JSON.parse(c.resultText).try)).toEqual([1, 2, 3]);
  });

  // The deep review of #6623, BLOCKING 3.
  test("a subagent call with the root call's id leaves the root call's streamed arguments alone", () => {
    const delegate = '{"agent":"reader","message":"read notes"}';
    const requests = [
      agentRequest([user("task")], [streamedCall("call_0", "subagent", delegate)]),
      agentRequest([user("read notes")], [streamedCall("call_0", "read_file", '{"path":"notes.txt"}')]),
      agentRequest([
        user("task"),
        { role: "assistant", content: [{ type: "tool-call", toolCallId: "call_0", toolName: "subagent", input: delegate }] },
        { role: "tool", content: [{ type: "tool-result", toolCallId: "call_0", output: { type: "text", value: "done" } }] },
      ]),
    ];
    const calls = runToolCalls(requests, "task", []);
    expect(calls.map((c) => [c.id, c.name, c.modelInputRaw, c.repaired])).toEqual([["call_0", "subagent", delegate, false]]);
    expect(modelInput(calls[0])).toEqual(JSON.parse(delegate));
  });

  // The deep review of #6623, BLOCKING 1: fx shows a call's arguments and
  // result masked and cut, a toolbox run as the tool it ran, and arguments it
  // could not read as null (`src/core/cli/ask_tool_call_json.zig`).
  test("a call that ended the turn keeps the model's arguments, and a shell command fx reports a result for counts as started", () => {
    const secret = JSON.stringify({ action: "run", command: "echo token=abc && exit 3" });
    const long = JSON.stringify({ path: "a.txt", content: "x".repeat(4500) });
    const box = JSON.stringify({ run: "mcp__tracker__create_ticket", arguments: { title: "Bug", priority: "high" } });
    const deep = `{"path":"a.txt","x":${'{"a":'.repeat(70)}1${"}".repeat(70)}}`;
    const streamed = [streamedCall("secret", "shell", secret), streamedCall("long", "write_file", long), streamedCall("box", "toolbox", box), streamedCall("deep", "read_file", deep)];
    const fx = [
      { name: "shell", status: "error", callId: "secret", arguments: { action: "run", command: "…[cut before a secret-named field; 24 more bytes]" }, resultText: "…[cut before a secret-named field; 80 more bytes]", commandStarted: true },
      { name: "write_file", status: "success", callId: "long", arguments: { path: "a.txt", content: `${"x".repeat(4096)}…[404 more bytes]` }, resultText: "wrote a.txt" },
      { name: "mcp__tracker__create_ticket", status: "success", callId: "box", arguments: { title: "Bug", priority: "high" }, resultText: "created" },
      { name: "read_file", status: "error", callId: "deep", arguments: null, resultText: "arguments nest too deep" },
    ];
    const calls = runToolCalls([agentRequest([user("task")], streamed)], "task", fx);
    expect(calls.map((c) => [c.id, c.name, c.inputRaw, c.modelInputRaw, c.repaired, callFailure(c)])).toEqual([
      ["secret", "shell", secret, secret, false, "exited"],
      ["long", "write_file", long, long, false, null],
      ["box", "toolbox", box, box, false, null],
      ["deep", "read_file", deep, deep, false, "rejected"],
    ]);
    expect(calls[2].input).toEqual(JSON.parse(box));
  });

  // A call whose turn ended right after it never reaches a later request, and
  // the requests show the arguments fx repaired, not the ones the model sent.
  test("runOne counts the call that ended the turn and marks the call fx repaired", async () => {
    const failing = '{"action":"run","command":"exit 3"}';
    const upstream = startFakeGateway([
      fakeGatewaySerializedToolCall("read", "read_file", '{"path":"notes.txt","line_count":"1"}'),
      fakeGatewaySerializedToolCall("fail-1", "shell", failing),
      fakeGatewaySerializedToolCall("fail-2", "shell", failing),
      // The third identical failure ends the turn (max_unchanged_shell_failure_steps).
      fakeGatewaySerializedToolCall("fail-3", "shell", failing),
    ]);
    const task: Task = {
      id: "count-last-call",
      tool: "shell",
      setup: (repo) => writeFileSync(join(repo, "notes.txt"), "one\ntwo\n"),
      prompt: () => "Read notes.txt, then run the failing command.",
      check: () => ({ pass: true, reason: "ok" }),
    };
    const savedKey = process.env.AI_GATEWAY_API_KEY;
    process.env.AI_GATEWAY_API_KEY = "fake-key";
    try {
      const arm = { name: "a", bin: FX_BIN, variant: {}, variantPath: "none" };
      const result = await runOne(arm, FAKE_GATEWAY_MODEL, task, 1, "fake-key", true, upstream.baseUrl);
      expect(result.calls.map((c) => [c.id, c.name, c.error])).toEqual([
        ["read", "read_file", false],
        ["fail-1", "shell", true],
        ["fail-2", "shell", true],
        ["fail-3", "shell", true],
      ]);
      expect([result.allErrors, result.exitedCalls, result.targetErrors, result.rejectedCalls]).toEqual([3, 3, 3, 0]);
      const [read, ...shells] = result.calls;
      expect(read.input).toEqual({ path: "notes.txt", line_count: 1 });
      expect(read.modelInputRaw).toBe('{"path":"notes.txt","line_count":"1"}');
      expect(read.repaired).toBe(true);
      expect(shells.map((c) => [c.modelInputRaw, c.repaired])).toEqual(Array(3).fill([failing, false]));
      expect(result.repairedCalls).toBe(1);
    } finally {
      if (savedKey === undefined) delete process.env.AI_GATEWAY_API_KEY;
      else process.env.AI_GATEWAY_API_KEY = savedKey;
      upstream.stop();
    }
  }, 120_000);

  // The deep review of #6623, BLOCKING 1, 2, and 4, through the real fx: a
  // call whose tool-call part leaves out its tool and arguments, then three
  // failing commands that name a secret word and send the same id each time.
  test("runOne counts a reused id's last call as an exited command, not a repair, and sees a repair of input-part arguments", async () => {
    const failing = '{"action":"run","command":"echo token=abc && exit 3"}';
    const upstream = startFakeGateway([
      fakeGatewaySse([
        { type: "tool-input-start", id: "sf", toolName: "read_file" },
        { type: "tool-input-delta", id: "sf", delta: '{"path":"notes.txt","line_count":"1"}' },
        { type: "tool-input-end", id: "sf" },
        { type: "tool-call", toolCallId: "sf" },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
    ]);
    const task: Task = {
      id: "count-reused-id",
      tool: "shell",
      setup: (repo) => writeFileSync(join(repo, "notes.txt"), "one\ntwo\n"),
      prompt: () => "Read notes.txt, then run the failing command.",
      check: () => ({ pass: true, reason: "ok" }),
    };
    const savedKey = process.env.AI_GATEWAY_API_KEY;
    process.env.AI_GATEWAY_API_KEY = "fake-key";
    try {
      const arm = { name: "a", bin: FX_BIN, variant: {}, variantPath: "none" };
      const result = await runOne(arm, FAKE_GATEWAY_MODEL, task, 1, "fake-key", true, upstream.baseUrl);
      expect(result.fxToolCalls.length).toBe(4);
      expect(result.calls.map((c) => [c.id, c.name, c.error, c.repaired])).toEqual([
        ["sf", "read_file", false, true],
        ["same_id", "shell", true, false],
        ["same_id", "shell", true, false],
        ["same_id", "shell", true, false],
      ]);
      expect(result.calls[0].modelInputRaw).toBe('{"path":"notes.txt","line_count":"1"}');
      expect([result.exitedCalls, result.rejectedCalls, result.repairedCalls]).toEqual([3, 0, 1]);
    } finally {
      if (savedKey === undefined) delete process.env.AI_GATEWAY_API_KEY;
      else process.env.AI_GATEWAY_API_KEY = savedKey;
      upstream.stop();
    }
  }, 120_000);

  /** runOne's result for a task that reads notes.txt, with fx's model calls answered by `responses` in order. */
  const runWithResponses = async (id: string, responses: Response[]): Promise<RunResult> => {
    const upstream = startFakeGateway(responses);
    const task: Task = {
      id,
      tool: "shell",
      setup: (repo) => writeFileSync(join(repo, "notes.txt"), "one\ntwo\n"),
      prompt: () => "Read notes.txt, then run the failing command.",
      check: () => ({ pass: true, reason: "ok" }),
    };
    const savedKey = process.env.AI_GATEWAY_API_KEY;
    process.env.AI_GATEWAY_API_KEY = "fake-key";
    try {
      const arm = { name: "a", bin: FX_BIN, variant: {}, variantPath: "none" };
      return await runOne(arm, FAKE_GATEWAY_MODEL, task, 1, "fake-key", true, upstream.baseUrl);
    } finally {
      if (savedKey === undefined) delete process.env.AI_GATEWAY_API_KEY;
      else process.env.AI_GATEWAY_API_KEY = savedKey;
      upstream.stop();
    }
  };

  // The deep review of #6736, BLOCKING 2, through the real fx.
  test("runOne gives each of two calls with one id in one response its own arguments", async () => {
    const result = await runWithResponses("count-duplicate-id", [
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "dup", toolName: "read_file", input: '{"path":"notes.txt"}' },
        { type: "tool-call", toolCallId: "dup", toolName: "read_file", input: '{"path":"missing.txt"}' },
        { type: "finish", finishReason: { unified: "tool-calls", raw: "tool-calls" } },
      ]),
      fakeGatewayFinalText("done"),
    ]);
    expect(result.calls.map((c) => [c.name, c.modelInputRaw, c.repaired])).toEqual([
      ["read_file", '{"path":"notes.txt"}', false],
      ["read_file", '{"path":"missing.txt"}', false],
    ]);
    expect(result.calls[0].id).toBe("dup");
    expect(result.calls[1].id).toStartWith("fx_call_");
    expect(result.repairedCalls).toBe(0);
  }, 120_000);

  // The deep review of #6736, BLOCKING 1, through the real fx.
  test("runOne counts each failing command whose reused id fx replaced", async () => {
    const failing = '{"action":"run","command":"exit 3"}';
    const result = await runWithResponses("count-renamed-id", [
      fakeGatewaySerializedToolCall("same_id", "read_file", '{"path":"notes.txt"}'),
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
      // The third identical failure ends the turn (max_unchanged_shell_failure_steps).
      fakeGatewaySerializedToolCall("same_id", "shell", failing),
    ]);
    expect(result.calls.map((c) => [c.name, c.modelInputRaw, c.error, callFailure(c)])).toEqual([
      ["read_file", '{"path":"notes.txt"}', false, null],
      ...Array(3).fill(["shell", failing, true, "exited"]),
    ]);
    expect([result.allErrors, result.exitedCalls, result.targetErrors]).toEqual([3, 3, 3]);
  }, 120_000);

  // The deep review of #6736, BLOCKING 1: fx runs no call of a response that
  // ends for a reason it does not know, and ends the turn.
  test("runOne leaves a call that ended the turn unanswered when fx never ran it, even with the id of a call that ran", async () => {
    const result = await runWithResponses("count-unrun-final-call", [
      fakeGatewaySerializedToolCall("same_id", "read_file", '{"path":"notes.txt"}'),
      fakeGatewaySse([
        { type: "tool-call", toolCallId: "same_id", toolName: "shell", input: '{"action":"run","command":"exit 3"}' },
        { type: "finish", finishReason: { unified: "other", raw: "other" } },
      ]),
    ]);
    expect(result.fxToolCalls).toEqual([{ name: "read_file", status: "success" }]);
    expect(result.calls.map((c) => [c.id, c.name, c.resultType, c.error])).toEqual([
      ["same_id", "read_file", "text", false],
      ["same_id", "shell", null, false],
    ]);
    expect(result.calls[1].resultText).toBe("");
    expect(result.allErrors).toBe(0);
  }, 120_000);

  // The deep review of #6623, FOLLOW-UP 2.
  test("a summary adds up repaired calls, with none for a run stored before they were counted, and the table shows them", () => {
    const run = (arm: string, repairedCalls?: number) =>
      ({ arm, pass: true, targetCalls: 1, targetErrors: 0, allErrors: 0, rejectedCalls: 0, exitedCalls: 0, repairedCalls, offSchemaFields: [], inputTokens: 10, cacheReadTokens: 0, cacheWriteTokens: 0, outputTokens: 1, agentRequests: 1, toolsBytes: 100 }) as unknown as RunResult;
    const rows = summarize([run("A", 2), run("A", 1), run("B")], (r) => r.arm);
    expect([rows.A.repairedCalls, rows.B.repairedCalls]).toEqual([3, 0]);
    const [header, rule, rowA] = table(rows).split("\n");
    const cells = (line: string) => line.split("|").slice(1, -1).map((cell) => cell.trim());
    expect(cells(rule).length).toBe(cells(header).length);
    expect(cells(rowA).length).toBe(cells(header).length);
    expect(cells(rowA)[cells(header).indexOf("repaired")]).toBe("3");
  });
});

describe("killPort", () => {
  // The deep review of #5042, FOLLOW-UP 1: the lsof that a task's cleanup
  // ran through `sh -c` had no deadline, and a failed lsof read as no
  // process. Each case runs killPort in its own Bun with a fake lsof first
  // on PATH, since a child that Bun starts without an env does not see a
  // change to process.env.
  test("ends what lsof names, reads lsof's exit 1 as nothing, and fails on a run that says nothing", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-kill-port-"));
    const target = Bun.spawn(["sleep", "30"]);
    const bodies: Record<string, string> = {
      found: `echo ${target.pid}`,
      nothing: "exit 1",
      "exit-2": "exit 2",
      killed: "kill -9 $$",
      sleeps: "exec sleep 5",
      "exits-1-on-term": "sleep 5 & trap 'kill $!; exit 1' TERM; wait $!",
    };
    const script = join(dir, "run.ts");
    writeFileSync(script, [
      `import { killPort } from ${JSON.stringify(join(import.meta.dir, "tool-schema-ab.ts"))};`,
      "try { killPort(4242, 300); console.log(\"returned\"); } catch (error) { console.log(`threw: ${(error as Error).message}`); }",
    ].join("\n"));
    try {
      const runs = Object.entries(bodies).map(async ([name, body]) => {
        const bin = join(dir, name);
        mkdirSync(bin);
        writeFileSync(join(bin, "lsof"), `#!/bin/sh\n${body}\n`, { mode: 0o755 });
        const child = Bun.spawn([process.execPath, script], { env: { PATH: `${bin}:${process.env.PATH ?? "/usr/bin:/bin"}` }, stdout: "pipe", stderr: "pipe" });
        const [out] = await Promise.all([new Response(child.stdout).text(), child.exited]);
        return [name, out.trim()] as const;
      });
      expect(Object.fromEntries(await Promise.all(runs))).toEqual({
        found: "returned",
        nothing: "returned",
        "exit-2": "threw: lsof -ti tcp:4242 failed: exit status 2",
        killed: "threw: lsof -ti tcp:4242 did not answer: ended by SIGKILL",
        sleeps: "threw: lsof -ti tcp:4242 did not answer: ETIMEDOUT",
        "exits-1-on-term": "threw: lsof -ti tcp:4242 did not answer: ETIMEDOUT",
      });
      await target.exited;
      expect(target.signalCode).toBe("SIGTERM");
    } finally {
      target.kill("SIGKILL");
      rmSync(dir, { recursive: true, force: true });
    }
  }, 30_000);
});

describe("monitor probes", () => {
  const probe = (id: string) => MONITOR_PROBES.find((candidate) => candidate.id === id)!;
  test("an adopt probe passes only for a valid monitor start", () => {
    const check = probe("adopt-ci").check;
    expect(check([{ name: "monitor", input: { action: "start", command: "gh pr checks 2431 --watch", label: "ci" } }]).pass).toBe(true);
    expect(check([{ name: "monitor", input: { action: "start", command: "gh pr checks 2431 --watch", label: "ci", until: "merged" } }]).pass).toBe(true);
    expect(check([{ name: "shell", input: { action: "run", command: "gh pr checks 2431 --watch" } }]).pass).toBe(false);
    expect(check([{ name: "monitor", input: { action: "start" } }]).pass).toBe(false);
    expect(check([{ name: "monitor", input: { action: "start", command: "  " } }]).pass).toBe(false);
    expect(check([{ name: "monitor", input: { action: "start", command: "tail -f x", interval: 10 } }]).pass).toBe(false);
    expect(check([{ name: "monitor", input: { action: "list" } }]).pass).toBe(false);
    expect(check([]).pass).toBe(false);
  });
  test("an until probe passes only for a valid monitor start with a non-empty until", () => {
    const check = probe("until-merge").check;
    expect(check([{ name: "monitor", input: { action: "start", command: "gh pr checks 2431 --watch", until: "MERGED" } }]).pass).toBe(true);
    expect(check([{ name: "monitor", input: { action: "start", command: "gh pr checks 2431 --watch" } }]).pass).toBe(false);
    expect(check([{ name: "monitor", input: { action: "start", command: "gh pr checks 2431 --watch", until: "  " } }]).pass).toBe(false);
  });
  test("a route probe fails for any monitor call and passes for the shell tool", () => {
    const check = probe("route-build").check;
    expect(check([{ name: "shell", input: { action: "run", command: "zig build" } }]).pass).toBe(true);
    expect(check([]).pass).toBe(true);
    expect(check([{ name: "monitor", input: { action: "start", command: "zig build" } }]).pass).toBe(false);
  });
  test("every probe has an id once", () => {
    const ids = MONITOR_PROBES.map((candidate) => candidate.id);
    expect(new Set(ids).size).toBe(ids.length);
    expect(ids.filter((id) => id.startsWith("adopt-")).length).toBe(6);
    expect(ids.filter((id) => id.startsWith("route-")).length).toBe(8);
    expect(ids.filter((id) => id.startsWith("until-")).length).toBe(3);
  });
});
