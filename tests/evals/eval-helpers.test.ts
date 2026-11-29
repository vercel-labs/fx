import { describe, expect, test } from "bun:test";
import { existsSync, readdirSync } from "node:fs";
import { tmpdir } from "node:os";
import {
  buildEvalArgs,
  buildEvalProcessEnv,
  FX_BIN,
  fxChildEnv,
  runEval,
  shouldLoadDotEnv,
} from "./eval-helpers";
import { liveVercelChildEnv } from "./live-vercel-runner";

function evalHomes(): Set<string> {
  return new Set(
    readdirSync(tmpdir()).filter((name) => name.startsWith("fx-eval-home-")),
  );
}

describe("eval helpers", () => {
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
      const gateway = Bun.serve({
        port: 0,
        idleTimeout: 0,
        fetch(req) {
          if (new URL(req.url).pathname === "/coding-agent/v1/models") {
            return Response.json({
              data: [{ id: "fake/model", type: "language", tags: ["tool-use"] }],
            });
          }
          if (req.method === "POST") modelRequests += 1;
          return new Promise<Response>(() => {});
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

      try {
        await expect(
          Promise.race([
            runEval("hello", { model: "fake/model", timeoutSec: 1 }),
            deadline,
          ]),
        ).rejects.toThrow("fx ask did not finish within 1s");
        expect(modelRequests).toBeGreaterThan(0);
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
      }
    },
    15_000,
  );

  test("does not load repository dotenv files in a hermetic run", () => {
    expect(shouldLoadDotEnv({ FX_E2E_DISABLE_DOTENV: "1" })).toBe(false);
    expect(shouldLoadDotEnv({})).toBe(true);
  });

  test("fxChildEnv strips an inherited FX_DEBUG_REVIEW_RECORD and FX_DEBUG_RECORD", () => {
    const env = fxChildEnv(
      {},
      { inherited: { FX_DEBUG_REVIEW_RECORD: "1", FX_DEBUG_RECORD: "1" } },
    );

    expect(env).not.toHaveProperty("FX_DEBUG_REVIEW_RECORD");
    expect(env).not.toHaveProperty("FX_DEBUG_RECORD");
  });

  test("live-vercel-runner child env strips ambient fx test switches while keeping VERCEL_TOKEN and FX_SOUND=0", () => {
    const previous = {
      FX_HOME: process.env.FX_HOME,
      FX_RECORD: process.env.FX_RECORD,
      FX_DEBUG_RECORD: process.env.FX_DEBUG_RECORD,
      FX_TEST_FAIL_ON_DURABLE_MUTATION: process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION,
      FX_TEST_VERCEL_API_URL: process.env.FX_TEST_VERCEL_API_URL,
    };
    process.env.FX_HOME = "/Users/example/profile";
    process.env.FX_RECORD = "/tmp/ambient.fxtape";
    process.env.FX_DEBUG_RECORD = "1";
    process.env.FX_TEST_FAIL_ON_DURABLE_MUTATION = "1";
    process.env.FX_TEST_VERCEL_API_URL = "http://127.0.0.1:9999";

    try {
      const childEnv = liveVercelChildEnv("vca_test_token");
      expect(childEnv).not.toHaveProperty("FX_HOME");
      expect(childEnv).not.toHaveProperty("FX_RECORD");
      expect(childEnv).not.toHaveProperty("FX_DEBUG_RECORD");
      expect(childEnv).not.toHaveProperty("FX_TEST_FAIL_ON_DURABLE_MUTATION");
      expect(childEnv).not.toHaveProperty("FX_TEST_VERCEL_API_URL");
      expect(childEnv.VERCEL_TOKEN).toBe("vca_test_token");
      expect(childEnv.FX_SOUND).toBe("0");

      const probeEnv = { ...childEnv, VERCEL_TOKEN: "vca_probe" };
      expect(probeEnv.VERCEL_TOKEN).toBe("vca_probe");
      expect(probeEnv.FX_SOUND).toBe("0");
      expect(probeEnv).not.toHaveProperty("FX_HOME");
    } finally {
      for (const [key, value] of Object.entries(previous)) {
        if (value === undefined) delete process.env[key];
        else process.env[key] = value;
      }
    }
  });
});
