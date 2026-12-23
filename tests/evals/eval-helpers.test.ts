import { describe, expect, test } from "bun:test";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, rmSync, statSync } from "node:fs";
import { tmpdir } from "node:os";
import { basename, join } from "node:path";
import { createConfiguredProviderFixture } from "../e2e/fixtures/chat-completions";
import { endPending, untilStopped } from "../e2e/fixtures/held-replies";
import { runPaths } from "../e2e/mcp-rules-paths";
import { startRemoteSetupFixture } from "../e2e/remote-setup-fixture";
import { Profile } from "../e2e/shell-sessions";
import {
  buildEvalArgs,
  buildEvalProcessEnv,
  cleanupEvalHome,
  cleanupIsolatedTestHome,
  closedSubagentNames,
  createEvalHome,
  createIsolatedTestHome,
  CREDENTIAL_ENV_KEYS,
  DEFAULT_UNSET_ENV_KEYS,
  FX_BIN,
  fxChildEnv,
  fxEnvChanges,
  fxPaneEnvArgs,
  isFxChildEnv,
  makeSkillFixtureRoot,
  openSubagents,
  PANE_OWN_ENV_KEYS,
  runEval,
  runTeardown,
  runTeardownSync,
  shouldLoadDotEnv,
} from "./eval-helpers";

const MAX_MACOS_OWNER_SOCKET_PATH = 103;
const DESIGN_CANVAS_FIXTURE = join(import.meta.dirname, "fixtures/design-canvas-mcp.mjs");

function evalHomes(): Set<string> {
  return new Set(
    readdirSync("/tmp").filter((name) => name.startsWith("fx-eval-home-")),
  );
}

describe("eval helpers", () => {
  test("fxChildEnv marks its output, a spread keeps the mark, and its names stay as they were", () => {
    const inherited = { PATH: "/usr/bin", HOME: "/Users/example", FX_TEST_RUNNER_CANARY: "1" };
    const built = fxChildEnv({ FX_MODEL: "test/model" }, { inherited });
    expect(isFxChildEnv(built)).toBe(true);
    expect(isFxChildEnv({ ...built, NO_COLOR: "1" })).toBe(true);
    expect(isFxChildEnv(Object.assign({}, built))).toBe(true);
    expect(isFxChildEnv({ PATH: "/usr/bin" })).toBe(false);
    expect(isFxChildEnv({ ...inherited })).toBe(false);
    // The mark is a symbol key: no name, entry, or JSON field.
    expect(Object.keys(built).sort()).toEqual(["FX_MODEL", "FX_SOUND", "HOME", "PATH"]);
    expect(Object.entries(built).every(([key]) => typeof key === "string")).toBe(true);
    expect(JSON.parse(JSON.stringify(built))).toEqual({ PATH: "/usr/bin", HOME: "/Users/example", FX_SOUND: "0", FX_MODEL: "test/model" });
    // A copy through its entries or structuredClone keeps no mark.
    expect(isFxChildEnv(Object.fromEntries(Object.entries(built)))).toBe(false);
    expect(isFxChildEnv(structuredClone(built))).toBe(false);
  });

  test("fxChildEnv mutes sound unless the caller sets FX_SOUND", () => {
    const loud = { FX_SOUND: "max", PATH: "/bin" };
    expect(fxChildEnv({}, { inherited: loud }).FX_SOUND).toBe("0");
    expect(fxChildEnv({ FX_SOUND: "1" }, { inherited: loud }).FX_SOUND).toBe("1");
    expect(fxChildEnv({ FX_SOUND: undefined }, { inherited: loud }).FX_SOUND).toBeUndefined();
    expect(fxChildEnv({}, { inherited: {} }).FX_SOUND).toBe("0");
  });

  test("fxEnvChanges removes the listed names, mutes sound, and lets the caller set or remove any name", () => {
    const plain = fxEnvChanges();
    expect(plain.set).toEqual({ FX_SOUND: "0" });
    expect(new Set(plain.unset)).toEqual(new Set(DEFAULT_UNSET_ENV_KEYS));

    const own = fxEnvChanges({
      FX_SOUND: "1",
      AI_GATEWAY_API_KEY: "test-key",
      SSH_CONNECTION: "203.0.113.7 52144 198.51.100.9 22",
      EXTRA: "x",
      FX_HOME: undefined,
    });
    expect(own.set).toEqual({
      FX_SOUND: "1",
      AI_GATEWAY_API_KEY: "test-key",
      SSH_CONNECTION: "203.0.113.7 52144 198.51.100.9 22",
      EXTRA: "x",
    });
    expect(own.unset).not.toContain("AI_GATEWAY_API_KEY");
    expect(own.unset).not.toContain("SSH_CONNECTION");
    expect(own.unset).toContain("SSH_CLIENT");
    expect(own.unset).toContain("SSH_TTY");
    expect(own.unset).toContain("FX_HOME");

    const silent = fxEnvChanges({ FX_SOUND: undefined });
    expect(silent.set).toEqual({});
    expect(silent.unset).toContain("FX_SOUND");

    const kept = fxEnvChanges({}, { keepCredentials: true });
    for (const key of CREDENTIAL_ENV_KEYS) expect(kept.unset).not.toContain(key);
    expect(kept.unset).toContain("FX_TEST_GATEWAY_CHAT_URL");
  });

  test("fxPaneEnvArgs gives a pane's command the same changes, each quoted for the shell", () => {
    const note = `it's "quoted" $HOME; echo gone`;
    const args = fxPaneEnvArgs({ NOTE: note, FX_SOUND: undefined });
    expect(args).toContain(`'NOTE=it'\\''s "quoted" $HOME; echo gone'`);
    // A pane keeps the TMUX and TMUX_PANE that its own server sets.
    expect(args.filter((arg) => arg === "-u")).toHaveLength(DEFAULT_UNSET_ENV_KEYS.length - PANE_OWN_ENV_KEYS.length + 1);
    for (const key of PANE_OWN_ENV_KEYS) expect(args).not.toContain(`'${key}'`);
    expect(fxPaneEnvArgs()).toContain("'FX_SOUND=0'");

    // The words, read by a shell, give the pane exactly those changes.
    const show = 'printf "%s|%s|%s|%s" "${FX_SOUND-unset}" "${FX_HOME-unset}" "$NOTE" "$KEEP"';
    const result = Bun.spawnSync(["/bin/sh", "-c", `exec env ${args.join(" ")} /bin/sh -c '${show}'`], {
      env: { FX_SOUND: "max", FX_HOME: "/tmp/stale-home", KEEP: "kept", PATH: process.env.PATH ?? "" },
    });
    expect(result.stdout.toString()).toBe(`unset|unset|${note}|kept`);
  });

  test("fxChildEnv, fxEnvChanges, and fxPaneEnvArgs refuse an own env that is a copy of process.env", () => {
    const refused = (name: string) => `${name} env is a copy of process.env: it carries FX_TEST_RUNNER_CANARY.`;
    expect(() => fxChildEnv({ ...process.env })).toThrow(refused("fxChildEnv"));
    expect(() => fxChildEnv({ ...process.env, HOME: "/tmp/fx-home" }, { keepCredentials: true })).toThrow(refused("fxChildEnv"));
    expect(() => fxEnvChanges({ ...process.env })).toThrow(refused("fxEnvChanges"));
    expect(() => fxPaneEnvArgs({ ...process.env })).toThrow(refused("fxPaneEnvArgs"));
    expect(() => fxPaneEnvArgs(Object.assign({}, process.env))).toThrow(refused("fxPaneEnvArgs"));

    // fxChildEnv checks against the environment it copies, and takes the
    // test's own names, even ones the shell holds with the same value.
    const inherited = { PATH: "/usr/bin", FX_MODEL: "runner/model", FX_TEST_RUNNER_CANARY: "1" };
    expect(() => fxChildEnv({ ...inherited }, { inherited })).toThrow(refused("fxChildEnv"));
    expect(fxChildEnv({ FX_MODEL: "runner/model" }, { inherited }).FX_MODEL).toBe("runner/model");
    expect(fxChildEnv({ FX_TEST_RUNNER_CANARY: undefined }, { inherited }).FX_TEST_RUNNER_CANARY).toBeUndefined();
    expect(fxPaneEnvArgs({ FX_MODEL: "runner/model" })).toContain("'FX_MODEL=runner/model'");
  });

  test("fxChildEnv, fxEnvChanges, and fxPaneEnvArgs refuse fxChildEnv output as an own env", () => {
    const refused = (name: string) => `${name} env is fxChildEnv(...) output, a copy of the whole shell environment.`;
    // A marked env holds the whole shell, credentials kept: as `own`, each
    // name would reach fx, or a pane's command line, as if the test set it.
    const kept = fxChildEnv({}, {
      keepCredentials: true,
      inherited: { PATH: "/usr/bin", VERCEL_TOKEN: "vercel-token-sentinel", EXTRA_SHELL_VAR: "v", FX_TEST_RUNNER_CANARY: "1" },
    });
    const inherited = { PATH: "/usr/bin", FX_TEST_RUNNER_CANARY: "1" };
    expect(() => fxChildEnv(kept, { inherited })).toThrow(refused("fxChildEnv"));
    expect(() => fxChildEnv({ ...kept, HOME: "/tmp/fx-home" }, { inherited })).toThrow(refused("fxChildEnv"));
    expect(() => fxEnvChanges(kept)).toThrow(refused("fxEnvChanges"));
    expect(() => fxPaneEnvArgs(kept)).toThrow(refused("fxPaneEnvArgs"));
    expect(() => fxPaneEnvArgs(Object.assign({}, kept))).toThrow(refused("fxPaneEnvArgs"));
    expect(fxChildEnv({ HOME: "/tmp/fx-home" }, { inherited })).not.toHaveProperty("VERCEL_TOKEN");
  });

  test("Object.assign copies one fxChildEnv output onto another, and the mark stays", () => {
    const inherited = { PATH: "/usr/bin", FX_TEST_RUNNER_CANARY: "1" };
    const first = fxChildEnv({ FIRST: "1" }, { inherited });
    const second = fxChildEnv({ SECOND: "2" }, { inherited });
    expect(() => Object.assign(first, second)).not.toThrow();
    expect(first.SECOND).toBe("2");
    expect(isFxChildEnv(first)).toBe(true);
    expect(isFxChildEnv({ ...first })).toBe(true);
  });

  test("passes the selected eval model to fx through FX_MODEL", () => {
    const previous = process.env.FX_MODEL;
    process.env.FX_MODEL = "ambient/model";

    try {
      const env = buildEvalProcessEnv("/tmp/fx-eval-home-test", "selected/model");

      expect(env.FX_MODEL).toBe("selected/model");
      expect(env.HOME).toBe("/tmp/fx-eval-home-test");
      expect(env.NO_COLOR).toBe("1");
    } finally {
      if (previous === undefined) {
        delete process.env.FX_MODEL;
      } else {
        process.env.FX_MODEL = previous;
      }
    }
  });

  test("strips inherited FX_TEST_* switches while keeping credentials and explicit overrides", () => {
    const previous = {
      FX_HOME: process.env.FX_HOME,
      FX_TEST_RECOVERY_RETRY_BUDGET_MS: process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS,
      FX_TEST_MCP_IDLE_MS: process.env.FX_TEST_MCP_IDLE_MS,
      AI_GATEWAY_API_KEY: process.env.AI_GATEWAY_API_KEY,
    };
    process.env.FX_HOME = "/Users/example/profile";
    process.env.FX_TEST_RECOVERY_RETRY_BUDGET_MS = "100";
    process.env.FX_TEST_MCP_IDLE_MS = "50";
    process.env.AI_GATEWAY_API_KEY = "eval-key-sentinel";

    try {
      const env = buildEvalProcessEnv("/tmp/fx-eval-home-test", "selected/model");
      expect(env).not.toHaveProperty("FX_HOME");
      expect(env).not.toHaveProperty("FX_TEST_RECOVERY_RETRY_BUDGET_MS");
      expect(env).not.toHaveProperty("FX_TEST_MCP_IDLE_MS");
      expect(env.AI_GATEWAY_API_KEY).toBe("eval-key-sentinel");

      const explicit = buildEvalProcessEnv("/tmp/fx-eval-home-test", "selected/model", {
        FX_TEST_RECOVERY_RETRY_BUDGET_MS: "1500",
      });
      expect(explicit.FX_TEST_RECOVERY_RETRY_BUDGET_MS).toBe("1500");
    } finally {
      for (const [key, value] of Object.entries(previous)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
    }
  });

  test("fxChildEnv strips an inherited FX_DEBUG_REVIEW_RECORD and FX_DEBUG_RECORD", () => {
    const env = fxChildEnv(
      {},
      { inherited: { FX_DEBUG_REVIEW_RECORD: "1", FX_DEBUG_RECORD: "1" } },
    );

    expect(env).not.toHaveProperty("FX_DEBUG_REVIEW_RECORD");
    expect(env).not.toHaveProperty("FX_DEBUG_RECORD");
  });

  test("passes the eval budget to fx --timeout in seconds", () => {
    const args = buildEvalArgs("hello", 150);
    const flag = args.indexOf("--timeout");

    expect(flag).toBeGreaterThan(-1);
    expect(args[flag + 1]).toBe("150");
    expect(args.at(-1)).toBe("hello");
  });

  test.skipIf(!existsSync(FX_BIN))(
    "stops fx when the eval budget runs out and removes its home",
    async () => {
      let modelRequests = 0;
      // Model requests are never answered; the stop below also ends the
      // replies the gateway still holds.
      const pending = new Set<() => void>();
      const gateway = Bun.serve({
        port: 0,
        idleTimeout: 0,
        fetch(req) {
          const { pathname } = new URL(req.url);
          if (pathname === "/coding-agent/v1/models") {
            return Response.json({
              data: [{ id: "fake/model", type: "language", tags: ["tool-use"] }],
            });
          }
          if (pathname === "/coding-agent/v1/credits") {
            return Response.json({ balance: "5.00", token_pass: null });
          }
          if (req.method === "POST") {
            modelRequests += 1;
            return untilStopped(pending, new Promise<Response>(() => {}), "test ended");
          }
          return new Response("not found", { status: 404 });
        },
      });
      const overrides: Record<string, string> = {
        AI_GATEWAY_API_KEY: "fake-key",
        FX_AUTO_UPGRADE: "0",
        FX_SOUND: "0",
        FX_GATEWAY_BASE_URL: `http://127.0.0.1:${gateway.port}`,
        FX_GATEWAY_CHAT_URL: `http://127.0.0.1:${gateway.port}/v4/ai/language-model`,
      };
      const previous = Object.fromEntries(
        Object.keys(overrides).map((key) => [key, process.env[key]]),
      );
      Object.assign(process.env, overrides);
      const homesBefore = evalHomes();
      // Bun's 15s test timeout did not end this test when runEval never
      // stopped fx, so the test keeps its own deadline.
      let deadlineTimer: ReturnType<typeof setTimeout> | undefined;
      const deadline = new Promise<never>((_, reject) => {
        deadlineTimer = setTimeout(
          () => reject(new Error("runEval did not stop fx within 10s")),
          10_000,
        );
      });

      let setupHome: string | undefined;
      let requestsAtSetup: number | undefined;
      let settingsAtSetup = false;
      const homeSetup = async (home: string) => {
        setupHome = home;
        requestsAtSetup = modelRequests;
        settingsAtSetup = existsSync(join(home, ".fx", "settings.json"));
      };

      try {
        await expect(
          Promise.race([
            runEval("hello", { model: "fake/model", timeoutSec: 1, homeSetup }),
            deadline,
          ]),
        ).rejects.toThrow("fx ask did not finish within 1s");
        expect(modelRequests).toBeGreaterThan(0);
        // homeSetup gets the eval's own home, after its settings exist and
        // before fx sends anything.
        expect(basename(setupHome ?? "")).toStartWith("fx-eval-home-");
        expect(settingsAtSetup).toBe(true);
        expect(requestsAtSetup).toBe(0);
        expect(existsSync(setupHome!)).toBe(false);
        expect([...evalHomes()].filter((name) => !homesBefore.has(name))).toEqual([]);
      } finally {
        clearTimeout(deadlineTimer);
        for (const [key, value] of Object.entries(previous)) {
          if (value === undefined) {
            delete process.env[key];
          } else {
            process.env[key] = value;
          }
        }
        gateway.stop(true);
        endPending(pending);
      }
    },
    15_000,
  );

  test("a homeSetup that throws fails the eval before setup or fx runs, and removes its home", async () => {
    const homesBefore = evalHomes();
    const cwd = mkdtempSync(join(tmpdir(), "fx-eval-helpers-home-setup-"));
    let setupRan = false;
    try {
      await expect(
        runEval("hello", {
          cwd,
          model: "fake/model",
          homeSetup: async () => {
            throw new Error("home setup failed");
          },
          setup: async () => {
            setupRan = true;
          },
        }),
      ).rejects.toThrow("home setup failed");
      expect(setupRan).toBe(false);
      expect([...evalHomes()].filter((name) => !homesBefore.has(name))).toEqual([]);
    } finally {
      rmSync(cwd, { recursive: true, force: true });
    }
  });

  test("the design canvas fixture answers get_selection and create_frame each with its own reply, and logs both calls", async () => {
    const dir = mkdtempSync(join(tmpdir(), "fx-eval-helpers-design-canvas-"));
    const callLog = join(dir, "calls.jsonl");
    const server = Bun.spawn([process.execPath, DESIGN_CANVAS_FIXTURE], {
      env: { PATH: process.env.PATH ?? "", DESIGN_CANVAS_CALL_LOG: callLog },
      stdin: "pipe",
      stdout: "pipe",
      stderr: "pipe",
    });
    try {
      const requests = [
        { jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: "2025-03-26", capabilities: {}, clientInfo: { name: "test", version: "0" } } },
        { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "get_selection", arguments: {} } },
        { jsonrpc: "2.0", id: 3, method: "tools/call", params: { name: "create_frame", arguments: { name: "Hero" } } },
      ];
      server.stdin.write(requests.map((request) => `${JSON.stringify(request)}\n`).join(""));
      await server.stdin.end();

      const stdout = await new Response(server.stdout).text();
      expect(await server.exited).toBe(0);
      const replies = new Map<number, any>();
      for (const line of stdout.split("\n").filter(Boolean)) {
        const reply = JSON.parse(line);
        replies.set(reply.id, reply.result);
      }
      expect(replies.get(1)?.serverInfo?.name).toBe("design-canvas");
      expect(replies.get(2)).toEqual({ content: [{ type: "text", text: "No nodes are selected on the canvas." }] });
      expect(replies.get(3)).toEqual({ content: [{ type: "text", text: 'Created frame "Hero" with id node_1 on the canvas.' }] });

      const logged = readFileSync(callLog, "utf8").split("\n").filter(Boolean).map((line) => JSON.parse(line));
      expect(logged).toEqual([
        { tool: "get_selection", arguments: {} },
        { tool: "create_frame", arguments: { name: "Hero" } },
      ]);
    } finally {
      server.kill();
      await server.exited;
      rmSync(dir, { recursive: true, force: true });
    }
  });

  test("does not load repository dotenv files in a hermetic run", () => {
    expect(shouldLoadDotEnv({ FX_E2E_DISABLE_DOTENV: "1" })).toBe(false);
    expect(shouldLoadDotEnv({})).toBe(true);
  });

  test("createIsolatedTestHome and createEvalHome stay under /tmp within macOS's 103-byte owner socket limit", () => {
    const previousTmpdir = process.env.TMPDIR;
    const longTmp = mkdtempSync("/tmp/fx-eval-helpers-long-tmpdir-0123456789abcdef-");
    process.env.TMPDIR = longTmp;
    let isolatedHome: string | undefined;
    let evalHome: string | undefined;
    try {
      const homesBefore = evalHomes();
      isolatedHome = createIsolatedTestHome();
      evalHome = createEvalHome();

      expect(isolatedHome.startsWith("/tmp/0-")).toBe(true);
      expect(basename(isolatedHome)).toMatch(/^[0-9-]+$/);
      expect(evalHome.startsWith("/tmp/fx-eval-home-")).toBe(true);
      expect(evalHomes().has(basename(evalHome))).toBe(true);
      expect(homesBefore.has(basename(evalHome))).toBe(false);

      for (const home of [isolatedHome, evalHome]) {
        const macSocketPath = join("/private/tmp", basename(home), ".fx", "run", "mcp-owner-0123456789.sock");
        expect(macSocketPath.length).toBeLessThanOrEqual(MAX_MACOS_OWNER_SOCKET_PATH);
      }
    } finally {
      if (isolatedHome) cleanupIsolatedTestHome(isolatedHome);
      if (evalHome) cleanupEvalHome(evalHome);
      if (previousTmpdir === undefined) delete process.env.TMPDIR;
      else process.env.TMPDIR = previousTmpdir;
      rmSync(longTmp, { recursive: true, force: true });
    }
  });

  test("runPaths removes its /tmp root and stops started servers on a setup throw", async () => {
    const prefix = "fx-mcp-rules-setup-throw-check-";
    const before = new Set(readdirSync("/tmp").filter((name) => name.startsWith(prefix)));
    const origServe = Bun.serve;
    const ports: number[] = [];
    (Bun as unknown as { serve: typeof Bun.serve }).serve = ((...args: Parameters<typeof Bun.serve>) => {
      const server = origServe(...args);
      if (typeof server.port === "number") ports.push(server.port);
      return server;
    }) as typeof Bun.serve;

    try {
      await expect(
        runPaths({
          mode: "full-access",
          rules: {},
          label: "setup-throw-check",
          extraServers: ["locked"],
          parentFirst: ["bogus:step"],
        }),
      ).rejects.toThrow("no built-in step bogus:step");
    } finally {
      (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
    }

    expect(ports.length).toBeGreaterThanOrEqual(2);
    for (const port of ports) {
      let open = false;
      try {
        const socket = await Bun.connect({ hostname: "127.0.0.1", port, socket: { data() {} } });
        open = true;
        socket.end();
      } catch {}
      expect(open).toBe(false);
    }
    const leaked = readdirSync("/tmp").filter((name) => name.startsWith(prefix) && !before.has(name));
    expect(leaked).toEqual([]);
  });

  test("runTeardown and runTeardownSync run every step and never hide an earlier error", async () => {
    const order: string[] = [];
    await expect(
      runTeardown([
        ["first", () => { order.push("first"); throw new Error("teardown-1"); }],
        ["second", () => { order.push("second"); throw new Error("teardown-2"); }],
        ["third", () => { order.push("third"); }],
      ]),
    ).rejects.toThrow("teardown-1");
    expect(order).toEqual(["first", "second", "third"]);

    const syncOrder: string[] = [];
    runTeardownSync(
      [
        ["first", () => { syncOrder.push("first"); throw new Error("suppressed-sync-err"); }],
        ["second", () => { syncOrder.push("second"); }],
      ],
      true,
    );
    expect(syncOrder).toEqual(["first", "second"]);
  });

  test("fixture helpers remove temp roots and stop servers on a setup throw", async () => {
    const origServe = Bun.serve;

    const homeTag = `0-${process.pid}-`;

    // 1. createConfiguredProviderFixture: throw in Bun.serve cleans /tmp/0-<pid>-*
    {
      const before = new Set(readdirSync("/tmp").filter((n) => n.startsWith(homeTag)));
      (Bun as unknown as { serve: typeof Bun.serve }).serve = (() => {
        throw new Error("forced-chat-completions-serve-fail");
      }) as unknown as typeof Bun.serve;
      try {
        expect(() => createConfiguredProviderFixture()).toThrow("forced-chat-completions-serve-fail");
      } finally {
        (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
      }
      expect(readdirSync("/tmp").filter((n) => n.startsWith(homeTag) && !before.has(n))).toEqual([]);
    }

    // 2. Profile constructor (shell-sessions.ts): throw in mkdirSync cleans /tmp/0-<pid>-*
    {
      const before = new Set(readdirSync("/tmp").filter((n) => n.startsWith(homeTag)));
      expect(() => new Profile("bad/nested/label")).toThrow("ENOENT");
      expect(readdirSync("/tmp").filter((n) => n.startsWith(homeTag) && !before.has(n))).toEqual([]);
    }

    // 3. startRemoteSetupFixture: throw after startFakeVercelApi closes server port and removes dir
    {
      const before = new Set(readdirSync(tmpdir()).filter((n) => n.startsWith("fx-remote-setup-")));
      const ports: number[] = [];
      (Bun as unknown as { serve: typeof Bun.serve }).serve = ((...args: Parameters<typeof Bun.serve>) => {
        const server = origServe(...args);
        if (typeof server.port === "number") ports.push(server.port);
        return server;
      }) as typeof Bun.serve;
      try {
        expect(() => startRemoteSetupFixture({ teams: [] })).toThrow();
      } finally {
        (Bun as unknown as { serve: typeof Bun.serve }).serve = origServe;
      }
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
      expect(readdirSync(tmpdir()).filter((n) => n.startsWith("fx-remote-setup-") && !before.has(n))).toEqual([]);
    }
  });

  test("makeSkillFixtureRoot uses 0o700 digit-only /tmp dirs within macOS socket limits and rejects lettered prefixes", () => {
    const previousTmpdir = process.env.TMPDIR;
    const previousUmask = process.umask(0o002);
    const longTmp = mkdtempSync("/tmp/fx-eval-helpers-long-tmpdir-0123456789abcdef-");
    process.env.TMPDIR = longTmp;
    const created: string[] = [];
    try {
      const first = makeSkillFixtureRoot();
      created.push(first);
      const seq = Number(basename(first).split("-").at(-1));
      const blocker = join("/tmp", `0-${process.pid}-${seq + 1}`);
      mkdirSync(blocker, { mode: 0o700 });
      created.push(blocker);
      const fallback = makeSkillFixtureRoot();
      created.push(fallback);
      const second = makeSkillFixtureRoot("1-");
      created.push(second);
      const home = createIsolatedTestHome();
      created.push(home);

      expect(first).not.toBe(fallback);
      expect(first).not.toBe(second);
      expect(basename(first)).toMatch(/^0-[0-9]+-[0-9]+$/);
      expect(basename(fallback)).toMatch(/^0-[0-9]+-[0-9]{13,}-[0-9]+-1$/);
      expect(basename(second)).toMatch(/^1-[0-9-]+$/);
      expect(basename(home)).toMatch(/^0-[0-9-]+$/);

      for (const dir of [first, fallback, second, home]) {
        expect(existsSync(dir)).toBe(true);
        expect(dir.startsWith("/tmp/") || dir.startsWith("/private/tmp/")).toBe(true);
        expect(statSync(dir).mode & 0o777).toBe(0o700);
        const macSocketPath = join("/private/tmp", basename(dir), "home", ".fx", "run", "mcp-owner-0123456789.sock");
        expect(macSocketPath.length).toBeLessThan(104);
        expect(macSocketPath.length).toBeLessThanOrEqual(MAX_MACOS_OWNER_SOCKET_PATH);
      }

      expect(() => makeSkillFixtureRoot("fx-skills-menu-many-")).toThrow(/digits and hyphens/);
      expect(() => makeSkillFixtureRoot("fx-rename-menu-")).toThrow(/digits and hyphens/);
    } finally {
      process.umask(previousUmask);
      if (previousTmpdir === undefined) delete process.env.TMPDIR;
      else process.env.TMPDIR = previousTmpdir;
      for (const dir of created) rmSync(dir, { recursive: true, force: true });
      rmSync(longTmp, { recursive: true, force: true });
    }
  });
});

describe("subagent close accounting helpers", () => {
  test("counts agent or agents on close, and nothing from a call fx refuses", () => {
    expect(closedSubagentNames({ action: "close", agent: "alpha" })).toEqual(["alpha"]);
    expect(closedSubagentNames({ action: "close", agents: ["alpha", "beta"] })).toEqual(["alpha", "beta"]);
    expect(closedSubagentNames({ action: "close", agents: ["alpha", "parent"] })).toEqual([]);
    expect(closedSubagentNames({ action: "close", agents: ["alpha", ""] })).toEqual([]);
    expect(closedSubagentNames({ action: "close", agents: ["alpha", 7 as unknown as string] })).toEqual([]);
    expect(closedSubagentNames({ action: "close", agent: "alpha", agents: ["beta"] })).toEqual([]);
    expect(closedSubagentNames({ action: "message", agent: "alpha" })).toEqual([]);

    expect(
      openSubagents([
        { action: "message", agent: "alpha" },
        { action: "message", agent: "beta" },
        { action: "close", agents: ["alpha", "beta"] },
      ]),
    ).toEqual([]);

    expect(
      openSubagents([
        { action: "message", agent: "alpha" },
        { action: "message", agent: "beta" },
        { action: "close", agents: ["alpha", "beta", "parent"] },
      ]),
    ).toEqual(["alpha", "beta"]);

    expect(
      openSubagents([
        { action: "message", agent: "alpha" },
        { action: "message", agent: "beta" },
        { action: "close", agents: ["alpha", "beta"] },
        { action: "message", agent: "alpha" },
      ]),
    ).toEqual(["alpha"]);
  });
});
